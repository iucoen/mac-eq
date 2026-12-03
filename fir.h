#pragma once
#include <stdbool.h>
#include "fft-convolute.h"

struct fir_stream;
size_t fir_partition_frames(double playbackRate);
// Source is a stereo pair of coefficients per frame. Mono loaders duplicate each tap.
struct fir_stream *fir_create(const float64x2_t *source, size_t count,
                              double sourceRate, double playbackRate);
size_t fir_warmup_frames(const struct fir_stream *stream);
void fir_destroy(struct fir_stream *stream);
void fir_process(struct fir_stream *stream, const float *input, float *output,
                 size_t frames, bool enabled, double bypassMultiplier);

enum { FIRPlotPoints=641 };
struct fir_plot {
    size_t source_taps, prepared_taps;
    double source_rate, rate, bypass_db, peak_ms[2], frequency[FIRPlotPoints];
    float64x2_t gain_db[FIRPlotPoints], delay_ms[FIRPlotPoints];
};
const struct fir_plot *fir_plot_data(const struct fir_stream *stream);
