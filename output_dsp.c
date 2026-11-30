#include "output_dsp.h"
#include <stdatomic.h>
#include <math.h>
#include <string.h>

// Each side owns one slot. Atomic exchange transfers the third slot.
static struct {
    struct EqualizerPreset preset;
    bool enabled;
} slots[3];
static unsigned writer = 0, reader = 1;
enum { DIRTY = 4 };
static atomic_uint middle = 2;

void parametric_eq_publish(const struct EqualizerPreset *preset, bool enabled)
{
    slots[writer].preset = *preset;
    slots[writer].enabled = enabled;
    writer = atomic_exchange_explicit(&middle, writer | DIRTY, memory_order_acq_rel) & 3;
}

typedef struct {
    struct BiQuadIIRFilter stages[MAX_EQ_FILTERS];
    int count;
} Cascade;

static Cascade current, previous;
static struct EqualizerFilterParameter activeBands[MAX_EQ_FILTERS];
static double preampGain, preampTarget, preampStep;
static unsigned preampRamp;
static unsigned fade, fade_length;
static double rate;
static _Atomic double targetVolume=0.01;
static double volume, lastTarget, volumeStep, volumeRate;
static unsigned volumeRamp;

void output_dsp_set_volume(double linear_gain)
{
    if (isfinite(linear_gain)) atomic_store(&targetVolume,fmin(1,fmax(0,linear_gain)));
}

void parametric_eq_reset(void) { rate = 0; }

void output_dsp_reset(void) { rate = 0; volumeRate = 0; }

static v2d apply_biquad_cascade(Cascade *c, v2d x)
{
    return BiQuadCascade(c->stages, c->count, x);
}

void parametric_eq_process(const float *input, float *output, size_t frames, double sample_rate)
{
    // Finish the short crossfade before picking up another edit.
    int changed = (!fade || rate != sample_rate) && (atomic_load(&middle) & DIRTY);
    if (changed) reader = atomic_exchange_explicit(&middle, reader, memory_order_acq_rel) & 3;
    if (changed || rate != sample_rate) {
        struct EqualizerPreset p = slots[reader].preset;
        unsigned rampFrames=(unsigned)fmax(1,sample_rate*.005);
        size_t bandBytes=p.num_filters*sizeof(*activeBands);
        if (rate!=sample_rate || current.count!=p.num_filters ||
            memcmp(activeBands,p.filters,bandBytes)!=0) {
            previous = current;
            EqualizerLoadFilters(&p, (unsigned)sample_rate, current.stages);
            current.count = p.num_filters;
            memcpy(activeBands,p.filters,bandBytes);
            fade_length = rampFrames;
            fade = rate == sample_rate ? fade_length : 0;
        }
        double target=pow(10,p.preamp/20.0);
        if (rate!=sample_rate) {
            preampGain=preampTarget=target;
            preampRamp=0;
        } else if (target!=preampTarget) {
            preampTarget=target;
            preampRamp=rampFrames;
            preampStep=(target-preampGain)/preampRamp;
        }
        rate = sample_rate;
    }
    for (size_t i = 0; i < frames; i++) {
        v2d x = {input[2*i], input[2*i+1]};
        v2d y = apply_biquad_cascade(&current, x);
        if (fade) {
            double t = (double)fade-- / fade_length;
            v2d old=apply_biquad_cascade(&previous,x);
            y += (old - y) * t;
        }
        if (preampRamp) {
            preampGain+=preampStep;
            if (!--preampRamp) preampGain=preampTarget;
        }
        y = (slots[reader].enabled ? y : x) * preampGain;
        output[2*i] = y[0];
        output[2*i+1] = y[1];
    }
}

void output_volume_apply(float *stereo, size_t frames, double sample_rate)
{
    double target=atomic_load(&targetVolume);
    if (volumeRate!=sample_rate) {
        volumeRate=sample_rate;
        volume=lastTarget=target;
        volumeRamp=0;
    } else if (target!=lastTarget) {
        lastTarget=target;
        volumeRamp=(unsigned)fmax(1,sample_rate*.005);
        volumeStep=(target-volume)/volumeRamp;
    }
    for (size_t i=0;i<frames;i++) {
        if (volumeRamp) {
            volume+=volumeStep;
            if (!--volumeRamp) volume=lastTarget;
        }
        stereo[2*i] *= volume;
        stereo[2*i+1] *= volume;
    }
}
