#include "fir.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

// Irregular callbacks must reproduce a direct FIR, including its tail.
static void compareDirect(void) {
    enum { Taps=1301, Signal=2033, Frames=Signal+Taps+512 };
    float64x2_t h[Taps];
    float x[2*Frames]={0}, y[2*Frames];
    for (int i=0;i<Taps;i++) h[i]=(float64x2_t){sin(.13*i)/Taps,cos(.19*i)/Taps};
    for (int i=0;i<2*Signal;i++) x[i]=(float)(sin(.03*i)*cos(.017*i));
    struct fir_stream *s=fir_create(h,Taps,44100,44100); assert(s);
    for(int i=0;i<Frames;) {
        int n=1+i%731; if(n>Frames-i)n=Frames-i;
        // Changing the bypass level during wet playback must leave the FIR output intact.
        fir_process(s,x+2*i,y+2*i,n,true,i%2 ? 0.25 : 2); i+=n;
    }
    for(int i=0;i<Frames;i++) for(int ch=0;ch<2;ch++) {
        double expected=0;
        for(int j=0;j<Taps;j++) {
            int k=i-512-j;
            if(k>=0 && k<Signal) expected+=x[2*k+ch]*h[j][ch];
        }
        assert(fabs(y[2*i+ch]-expected)<1e-7);
    }
    fir_destroy(s);
}

static void compareOneShot(void) {
    enum { Taps=16003, Signal=17011, Length=Signal+Taps-1, FFT=65536, Hop=512 };
    _Static_assert(FFT >= Length, "Pad the one-shot FFT to prevent circular wraparound");
    float64x2_t *h=calloc(Taps,sizeof(*h));
    assert(h);
    for (int i=0;i<Taps;i++)
        h[i]=(float64x2_t){sin(.13*i)/Taps,cos(.19*i)/Taps};
    h[0]+=(float64x2_t){.5,.25};
    h[Taps-1]+=(float64x2_t){-.25,.5};

    struct fft_convolute *plan=fft_convolute_create(FFT,FFT,FFT,h,Taps,1);
    struct fir_stream *stream=fir_create(h,Taps,48000,48000);
    assert(plan && stream);
    float64x2_t *reference=fft_convolute_alloc_buf(plan);
    void *scratch=fft_convolute_alloc_buf(plan);
    float *samples=calloc(2*(Length+Hop),sizeof(*samples));
    assert(reference && scratch && samples);
    for (int i=0;i<FFT;i++) {
        if (i<Signal) {
            samples[2*i]=(float)sin(.031*i+.4);
            samples[2*i+1]=(float)cos(.047*i);
            reference[i]=(float64x2_t){samples[2*i],samples[2*i+1]};
        } else reference[i]=(float64x2_t){0,0};
    }
    fft_convolute_apply(plan,reference,scratch);

    // Feed identical input, then silence until the final tap has emerged.
    const int callbacks[]={127,512,937};
    double worst=0;
    for (int start=0,block=0;start<Length+Hop;block++) {
        int count=callbacks[block%3];
        if (count>Length+Hop-start) count=Length+Hop-start;
        float *chunk=samples+2*start;
        fir_process(stream,chunk,chunk,count,true,1);
        for (int j=0;j<count;j++) for (int ch=0;ch<2;ch++) {
            int frame=start+j-Hop;
            double expected=frame<0 ? 0 : reference[frame][ch];
            double error=fabs(chunk[2*j+ch]-expected);
            assert(error<1e-7);
            worst=fmax(worst,error);
        }
        start+=count;
    }
    printf("Partitioned vs one-shot: %d stereo frames, max absolute error %.3g\n",Length,worst);
    free(samples);
    free(scratch);
    free(reference);
    fft_convolute_destroy(plan);
    fir_destroy(stream);
    free(h);
}

static void checkResampled(double src,double dst) {
    // A delayed two-lane impulse has known DC gain and passband phase.
    float64x2_t taps[33]={0}; taps[32]=(float64x2_t){.5,-.25};
    struct fir_stream *s=fir_create(taps,33,src,dst); assert(s);
    float xy[32768]={1,1};
    fir_process(s,xy,xy,16384,true,1);
    double dc[2]={0},real=0,imag=0,omega=2*M_PI*500/dst;
    for(int i=0;i<16384;i++) {
        dc[0]+=xy[2*i];dc[1]+=xy[2*i+1];
        real+=xy[2*i]*cos(i*omega);imag+=xy[2*i]*sin(i*omega);
    }
    assert(fabs(dc[0]-.5)<1e-5 && fabs(dc[1]+.25)<1e-5);
    assert(fabs(hypot(real,imag)-.5)<.005);
    fir_destroy(s);
}
static void checkUpsamplingTransition(double src, double dst, double cutoff) {
    float64x2_t impulse = {1, 1};
    struct fir_stream *s = fir_create(&impulse, 1, src, dst);
    assert(s);
    float output[2 * 4096] = {1, 1};
    fir_process(s, output, output, 4096, true,1);
    double frequencies[] = {19000, cutoff, src / 2};
    double expected[] = {1, 0.5, 0};
    for (size_t k = 0; k < 3; ++k) {
        double real = 0, imag = 0;
        for (size_t i = 0; i < 4096; ++i) {
            double phase = 2 * M_PI * frequencies[k] * i / dst;
            real += output[2*i] * cos(phase);
            imag += output[2*i] * sin(phase);
        }
        assert(fabs(hypot(real, imag) - expected[k]) < 0.001);
    }
    fir_destroy(s);
}

static void checkPeakBypass(void) {
    // Negative left peak and a right peak in the next partition.
    float64x2_t h[603]={0};
    h[17][0]=-.75; h[600][1]=.5;
    struct fir_stream *s=fir_create(h,603,48000,48000); assert(s);
    const struct fir_plot *plot=fir_plot_data(s);
    assert(plot->source_taps==603 && plot->prepared_taps==603);
    for(int i=0;i<FIRPlotPoints;i++) {
        assert(fabs(plot->delay_ms[i][0]-17./48)<1e-8);
        assert(fabs(plot->delay_ms[i][1]-600./48)<1e-8);
        assert(fabs(plot->gain_db[i][0]-20*log10(.75))<1e-8);
        assert(fabs(plot->gain_db[i][1]-20*log10(.5))<1e-8);
    }
    double gain = sqrt((.75*.75 + .5*.5)/2);
    assert(fabs(plot->bypass_db - 20*log10(gain)) < 1e-8);
    float xy[2*4096]={0};
    xy[0]=xy[1]=xy[4096]=xy[4097]=1;
    fir_process(s,xy,xy,1024,true,1);
    fir_process(s,xy+2048,xy+2048,3072,false,0.5);
    for(int i=0;i<4096;i++) for(int ch=0;ch<2;ch++){
        int delay=512+(ch?600:17);
        // The first right impulse emerges during the wet/dry crossfade.
        if(i==delay && ch==1) { assert(xy[2*i+ch]>=gain*.5 && xy[2*i+ch]<=gain); continue; }
        double expected=i==delay ? -.75 : (i==2048+delay ? gain*.5 : 0);
        assert(fabs(xy[2*i+ch]-expected)<1e-6);
    }
    fir_destroy(s);
}

static void checkReferenceBand(void) {
    // Add a unity-DC Hann low-pass to a delayed impulse: +6 dB at DC.
    enum { length = 2049 };
    float64x2_t taps[length];
    for (int i=0; i<length; ++i) {
        double tap = (1-cos(2*M_PI*i/(length-1)))/(length-1);
        taps[i] = (float64x2_t){tap,tap};
    }
    taps[length/2] += (float64x2_t){1,1};
    struct fir_stream *s = fir_create(taps,length,48000,48000);
    assert(s);
    assert(fabs(fir_plot_data(s)->bypass_db) < 0.001);
    fir_destroy(s);

    // A first difference has power 4*sin(pi*f/rate)^2. Independently
    // average that response at uniformly spaced log-frequency midpoints.
    float64x2_t difference[2] = {{1,1},{-1,-1}};
    s = fir_create(difference,2,48000,48000);
    assert(s);
    double dbSum = 0;
    for (int i=0; i<8192; ++i) {
        double f = 100 * pow(100, (i+0.5)/8192);
        double gain = 2*sin(M_PI*f/48000);
        dbSum += 20*log10(gain);
    }
    assert(fabs(fir_plot_data(s)->bypass_db - dbSum/8192) < 0.001);
    fir_destroy(s);
}

static void checkPlaybackHop(double rate, size_t hop) {
    float64x2_t tap={1,1};
    struct fir_stream *s=fir_create(&tap,1,48000,rate);
    assert(s);
    const struct fir_plot *p=fir_plot_data(s);
    assert(fir_warmup_frames(s)==p->prepared_taps-1+hop);
    size_t expected=hop+(size_t)llround(p->peak_ms[0]*rate/1000);
    float samples[2*173]={1,1};
    for (size_t frame=0;frame<=expected+173;frame+=173) {
        fir_process(s,samples,samples,173,false,1);
        for (size_t j=0;j<173;j++) {
            double want=frame+j==expected ? fmin(1,pow(10,p->bypass_db/20)) : 0;
            assert(fabs(samples[2*j]-want)<1e-6 && fabs(samples[2*j+1]-want)<1e-6);
            samples[2*j]=samples[2*j+1]=0;
        }
    }
    fir_destroy(s);
}

int main(void) {
    float64x2_t boosted={2,2};
    struct fir_stream *capped=fir_create(&boosted,1,48000,48000);
    assert(capped);
    float impulse[2*513]={1,1};
    fir_process(capped,impulse,impulse,513,false,2);
    assert(impulse[1024]==1 && impulse[1025]==1);
    fir_destroy(capped);
    checkPlaybackHop(48000,512); checkPlaybackHop(88200,1024);
    checkPlaybackHop(176400,2048); checkPlaybackHop(192000,2048);
    checkPlaybackHop(384000,4096);
    checkReferenceBand();
    checkUpsamplingTransition(44100, 88200, 21025);
    checkUpsamplingTransition(48000, 96000, 22000);
    checkUpsamplingTransition(44100, 47999, 21025);
    float64x2_t *longIR=calloc(16384,sizeof(*longIR));
    assert(longIR);
    longIR[0]=(float64x2_t){1,1};
    struct fir_stream *up=fir_create(longIR,16384,48000,96000);
    assert(up);
    const struct fir_plot *plot=fir_plot_data(up);
    assert(plot->source_taps==16384 && plot->prepared_taps==33218);
    assert(plot->source_rate==48000 && plot->rate==96000);
    fir_destroy(up);
    free(longIR);
    checkPeakBypass();
    compareDirect();
    compareOneShot();
    checkResampled(44100,48000); checkResampled(48000,44100);
    checkResampled(44100,96000); checkResampled(48000,8000); checkResampled(44100,47999);
    puts("Streaming FIR, stereo separation, resampling gain: PASS");
}
