#include "fir.h"
#include "lowpass-data.h"
#include <stdint.h>
#include <string.h>
#include <math.h>
typedef float64x2_t R;
#include <stdlib.h>

enum { Guard=64 };
struct fir_stream {
    size_t hop, partitions, head, offset;
    fft_plan *plan;
    fft_bin *kernels, *history;
    fft_bin *sum;
    R *block, *ready, *tail;
    R *dryHistory;
    size_t dryLength, dryIndex, peak[2];
    struct fir_plot plot;
    double wet, bypassGain, currentDryGain;
    bool started;
};

size_t fir_warmup_frames(const struct fir_stream *s) { return s->hop+s->plot.prepared_taps-1; }

const struct fir_plot *fir_plot_data(const struct fir_stream *s) { return &s->plot; }

// Group delay in samples = Re{FFT(n*h[n]) / FFT(h[n])}. No phase unwrap.
static bool analyze(struct fir_stream *s,const R *taps,size_t length,double rate) {
    size_t n=2;
    while (n<length || n<fmin(rate,524288)) n*=2;
    R *input=calloc(n,sizeof(R));
    fft_bin *bins=malloc((n/2+1)*sizeof(fft_bin));
    fft_plan *plan=fft_plan_create(n);
    bool ok=input && bins && plan;
    if (ok) {
        memcpy(input,taps,length*sizeof(R));
        fft_forward_real(plan,input,bins);
        // Average stereo gain in dB over log frequency, giving each octave equal weight.
        double high = fmin(10000, rate/2);
        double low = high > 100 ? 100 : high/2;
        double spacing = rate/n;
        double dbSum = 0, weightSum = 0;
        bool silent = true;
        for (size_t k = 0; k <= n/2; ++k) {
            double left = fmax(low, (k-0.5)*spacing);
            double right = fmin(high, (k+0.5)*spacing);
            if (left >= high) break;
            if (right <= left) continue;
            double weight = log(right/left);
            R power = bins[k].real*bins[k].real + bins[k].imag*bins[k].imag;
            double stereoPower = (power[0]+power[1])*0.5;
            if (stereoPower > 0) silent = false;
            dbSum += weight * 10*log10(fmax(stereoPower,1e-24));
            weightSum += weight;
        }
        s->plot.bypass_db = dbSum/weightSum;
        s->bypassGain = silent ? 0 : pow(10,s->plot.bypass_db/20);
        fft_bin h[FIRPlotPoints];
        size_t indexes[FIRPlotPoints];
        s->plot.rate=rate;
        double limit=fmin(20000,rate/2);
        for(int i=0;i<FIRPlotPoints;i++) {
            double f=20*pow(limit/20,(double)i/(FIRPlotPoints-1));
            size_t k=(size_t)fmin(n/2,round(f*n/rate));
            indexes[i]=k;
            s->plot.frequency[i]=k*rate/n;
            h[i]=bins[k];
        }
        for(size_t j=0;j<length;j++) input[j]=taps[j]*(double)j;
        memset(input+length,0,(n-length)*sizeof(R));
        fft_forward_real(plan,input,bins);
        for(int i=0;i<FIRPlotPoints;i++) for(int ch=0;ch<2;ch++) {
            double re=h[i].real[ch],im=h[i].imag[ch], power=re*re+im*im;
            fft_bin d=bins[indexes[i]];
            s->plot.gain_db[i][ch]=10*log10(fmax(power,1e-24));
            s->plot.delay_ms[i][ch]=power>1e-24 ?
                (re*d.real[ch]+im*d.imag[ch])/power*1000/rate : NAN;
        }
    }
    free(input); free(bins); fft_plan_destroy(plan);
    return ok;
}

void fir_destroy(struct fir_stream *s) {
    if (!s) return;
    free(s->sum); free(s->block); free(s->ready); free(s->tail);
    free(s->dryHistory); fft_plan_destroy(s->plan); free(s->history); free(s->kernels); free(s);
}

static bool smooth(size_t n) {
    const int factors[]={2,3,5,7};
    for (unsigned i=0;i<4;i++) while (n%factors[i]==0) n/=factors[i];
    return n==1;
}

// At unusual device rates with a non-FFT-friendly ratio, evaluate a windowed
// sinc off the audio thread. Include both wings and preserve FIR transfer gain.
static R *sincResample(const R *src,size_t length,double ratio,size_t *count) {
    double cutoff=fmin(1,ratio), radius=Guard/cutoff;
    *count=(size_t)ceil((length+2*radius)*ratio);
    R *out=calloc(*count,sizeof(*out));
    if (!out) return NULL;
    for (size_t j=0;j<*count;j++) {
        double x=j/ratio-radius;
        int first=(int)fmax(0,ceil(x-radius)),last=(int)fmin(length-1,floor(x+radius));
        for (int i=first;i<=last;i++) {
            double t=(x-i)*cutoff, w=.5+.5*cos(M_PI*(x-i)/radius);
            double sinc=fabs(t)<1e-12 ? 1 : sin(M_PI*t)/(M_PI*t);
            out[j]+=src[i]*(w*sinc*cutoff/ratio);
        }
    }
    return out;
}

static R *resample(const R *src,size_t length,double from,double to,size_t *count) {
    unsigned a=(unsigned)from,b=(unsigned)to;
    while (b) { unsigned r=a%b; a=b; b=r; }
    size_t n=(size_t)from/a,m=(size_t)to/a;
    if (to!=(unsigned)to || !smooth(n) || !smooth(m))
        return sincResample(src,length,to/from,count);
    // Equal transform durations give identical frequency-bin spacing.
    // Surround a finite IR with zeros so interpolation has room for pre-ringing.
    size_t padded = length + 2*Guard;
    size_t retained = (padded*m + n-1)/n;
    if (to > from) {
        // Keep the exact rate ratio and choose the nearest supported even pair.
        size_t scale = (padded + n-1)/n;
        if (scale % 2) ++scale;
        while (!smooth(scale)) scale += 2;
        n *= scale;
        m *= scale;
    } else {
        while (n < padded || n%2 || m%2) { n*=2; m*=2; }
    }
    if (n>8388608 || m>8388608) return sincResample(src,length,to/from,count);
    R identity={1,1};
    struct fft_convolute *plan=fft_convolute_create(n,m,n,&identity,1,from/to);
    if (!plan) return NULL;
    R *buf=fft_convolute_alloc_buf(plan);
    void *scratch=fft_convolute_alloc_buf(plan);
    if (buf && scratch) {
        memset(buf,0,n*sizeof(*buf));
        memcpy(buf+Guard,src,length*sizeof(*src));
        fft_convolute_apply(plan,buf,scratch);
        // Upsampling's low-pass tail and both interpolation guards are already
        // in retained. Extra transform space need not become playback partitions.
        *count = to > from ? retained : m;
    } else { free(buf); buf=NULL; }
    free(scratch); fft_convolute_destroy(plan);
    return buf;
}

// Taper the source spectrum before interpolation. Keep the complete linear
// convolution, including the symmetric filter's delay and trailing wing.
static R *upsample(const R *src, size_t length, double from, double to, size_t *count) {
    const double *kernel = from == 44100 ? PCM44100_LOWPASS_FILTER : PCM48000_LOWPASS_FILTER;
    size_t taps = from == 44100 ? PCM44100_LOWPASS_FILTER_SIZE : PCM48000_LOWPASS_FILTER_SIZE;
    size_t filteredLength = length + taps - 1;
    if ((filteredLength + 2.0 * Guard) * (to / from) > 4194304) return NULL;

    R *filtered = calloc(filteredLength, sizeof(*filtered));
    if (!filtered) return NULL;
    for (size_t j = 0; j < taps; ++j)
        for (size_t i = 0; i < length; ++i)
            filtered[i + j] += src[i] * kernel[j];

    R *converted = resample(filtered, filteredLength, from, to, count);
    free(filtered);
    return converted;
}

size_t fir_partition_frames(double playbackRate) {
    size_t hop=512;
    for (double threshold=88200; playbackRate>=threshold; threshold*=2) hop*=2;
    return hop;
}

struct fir_stream *fir_create(const R *src,size_t length,double from,double to) {
    if (!src || !length || !(from==to || from==44100 || from==48000) ||
        !isfinite(to) || to<1 || to>UINT32_MAX || length>INT32_MAX ||
        (length+2.0*Guard)*fmax(1,to/from)>4194304) return NULL;
    size_t sourceLength=length;
    R *converted=NULL;
    if (to!=from) {
        converted = to > from ? upsample(src,length,from,to,&length)
                              : resample(src,length,from,to,&length);
        if (!converted) return NULL;
        src=converted;
    }
    struct fir_stream *s=calloc(1,sizeof(*s));
    if (!s) { free(converted); return NULL; }
    for(int ch=0;ch<2;ch++) {
        for(size_t i=1;i<length;i++)
            if (fabs(src[i][ch])>fabs(src[s->peak[ch]][ch])) s->peak[ch]=i;
        s->plot.peak_ms[ch]=s->peak[ch]*1000.0/to;
    }
    s->plot.source_taps=sourceLength;
    s->plot.prepared_taps=length;
    s->plot.source_rate=from;
    size_t hop=fir_partition_frames(to);
    s->hop=hop;
    size_t n=2*hop, bins=hop+1;
    s->dryLength=hop+(s->peak[0]>s->peak[1] ? s->peak[0] : s->peak[1])+1;
    s->dryHistory=calloc(s->dryLength,sizeof(R));
    if (!s->dryHistory || !analyze(s,src,length,to)) {
        fir_destroy(s); free(converted); return NULL;
    }
    s->partitions=(length+hop-1)/hop;
    s->plan=fft_plan_create(n);
    s->kernels=calloc(s->partitions*bins,sizeof(fft_bin));
    s->history=calloc(s->partitions*bins,sizeof(fft_bin));
    s->block=calloc(n,sizeof(R));
    s->sum=calloc(bins,sizeof(fft_bin));
    s->ready=calloc(hop,sizeof(R));
    s->tail=calloc(hop,sizeof(R));
    if (!s->block || !s->sum || !s->ready || !s->tail || !s->plan || !s->kernels || !s->history) {
        fir_destroy(s); free(converted); return NULL;
    }
    for (size_t p=0;p<s->partitions;p++) {
        memset(s->block,0,n*sizeof(R));
        for (size_t j=0;j<hop && p*hop+j<length;j++) s->block[j]=src[p*hop+j]/(double)n;
        fft_forward_real(s->plan,s->block,s->kernels+p*bins);
    }
    free(converted); s->wet=1;
    return s;
}

static void finishBlock(struct fir_stream *s) {
    size_t hop=s->hop, bins=hop+1;
    memset(s->block+hop,0,hop*sizeof(R));
    fft_forward_real(s->plan,s->block,s->history+s->head*bins);
    memset(s->sum,0,bins*sizeof(*s->sum));
    size_t h=s->head;
    for (size_t p=0;p<s->partitions;p++) {
        fft_bin *x=s->history+h*bins,*kernel=s->kernels+p*bins;
        for (size_t k=0;k<bins;k++) {
            fft_bin product=fft_bin_product(x[k],kernel[k]);
            s->sum[k].real+=product.real;
            s->sum[k].imag+=product.imag;
        }
        h=h ? h-1 : s->partitions-1;
    }
    fft_inverse_real(s->plan,s->sum,s->block);
    for (size_t i=0;i<hop;i++) {
        s->ready[i]=s->block[i]+s->tail[i];
        s->tail[i]=s->block[hop+i];
    }
    s->head=(s->head+1)%s->partitions;
}

void fir_process(struct fir_stream *s,const float *input,float *output,size_t frames,bool enabled,double bypassMultiplier) {
    if (!frames) return;
    size_t hop=s->hop;
    double wetStep=1.0/hop;
    double target=fmin(1,s->bypassGain*bypassMultiplier);
    if (!s->started) s->currentDryGain=target;
    size_t ramp=frames<hop ? frames : hop;
    double step=(target-s->currentDryGain)/ramp;
    if (!s->started) { s->wet=enabled ? 1 : 0; s->started=true; }
    for (size_t i=0;i<frames;i++) {
        R x={input[2*i],input[2*i+1]};
        s->block[s->offset]=x;
        s->wet=enabled ? fmin(1,s->wet+wetStep) : fmax(0,s->wet-wetStep);
        // The bypass tap follows each channel’s peak and uses a shared stereo gain.
        s->dryHistory[s->dryIndex]=x;
        if (i+1==ramp) s->currentDryGain=target;
        else if (i<ramp) s->currentDryGain+=step;
        R dry;
        for(int ch=0;ch<2;ch++) {
            size_t delay=hop+s->peak[ch];
            size_t index=s->dryIndex>=delay ? s->dryIndex-delay : s->dryLength-delay+s->dryIndex;
            dry[ch]=s->dryHistory[index][ch]*s->currentDryGain;
        }
        if (++s->dryIndex==s->dryLength) s->dryIndex=0;
        R y=dry+(s->ready[s->offset]-dry)*s->wet;
        output[2*i]=y[0]; output[2*i+1]=y[1];
        if (++s->offset==hop) { finishBlock(s); s->offset=0; }
    }
}
