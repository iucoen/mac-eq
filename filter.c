#include "filter.h"
#include <stdatomic.h>
#include <math.h>
#include <string.h>

// Each side owns one slot. Atomic exchange transfers the third slot.
static struct EqualizerPreset slots[3];
static unsigned writer = 0, reader = 1;
enum { DIRTY = 4 };
static atomic_uint middle = 2;

void filter_publish(const struct EqualizerPreset *preset)
{
    slots[writer] = *preset;
    writer = atomic_exchange_explicit(&middle, writer | DIRTY, memory_order_acq_rel) & 3;
}

typedef struct {
    struct BiQuadIIRFilter stages[MAX_EQ_FILTERS];
    int count;
    double gain;
} Cascade;

static Cascade current, previous;
static unsigned fade, fade_length;
static double rate;
static _Atomic double targetVolume=0.01;
static double volume, lastTarget, volumeStep;
static unsigned volumeRamp;

void filter_set_volume(double linear_gain)
{
    if (isfinite(linear_gain)) atomic_store(&targetVolume,fmin(1,fmax(0,linear_gain)));
}

void filter_reset(void) { rate = 0; }

static v2d process(Cascade *c, v2d x)
{
    return BiQuadCascade(c->stages, c->count, x * c->gain);
}

void filter(const float *input, float *output, size_t frames, double sample_rate)
{
    // Finish the short crossfade before picking up another edit.
    int changed = (!fade || rate != sample_rate) && (atomic_load(&middle) & DIRTY);
    if (changed) reader = atomic_exchange_explicit(&middle, reader, memory_order_acq_rel) & 3;
    double target=atomic_load(&targetVolume);
    if (rate!=sample_rate) {
        volume=lastTarget=target;
        volumeRamp=0;
    } else if (target!=lastTarget) {
        lastTarget=target;
        volumeRamp=(unsigned)fmax(1,sample_rate*.005);
        volumeStep=(target-volume)/volumeRamp;
    }
    if (changed || rate != sample_rate) {
        struct EqualizerPreset p = slots[reader];
        previous = current;
        EqualizerLoadFilters(&p, (unsigned)sample_rate, current.stages);
        current.count = p.num_filters;
        current.gain = pow(10, p.preamp / 20.0);
        fade_length = (unsigned)fmax(1, sample_rate * .005);
        fade = rate == sample_rate ? fade_length : 0;
        rate = sample_rate;
    }
    for (size_t i = 0; i < frames; i++) {
        v2d x = {input[2*i], input[2*i+1]};
        v2d y = process(&current, x);
        if (fade) {
            double t = (double)fade-- / fade_length;
            y += (process(&previous, x) - y) * t;
        }
        if (volumeRamp) {
            volume+=volumeStep;
            if (!--volumeRamp) volume=lastTarget;
        }
        y *= volume;
        output[2*i] = y[0];
        output[2*i+1] = y[1];
    }
}
