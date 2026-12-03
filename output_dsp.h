#pragma once
#include <stddef.h>
#include <stdbool.h>

// Stereo Float32, interleaved L,R. Buffers may alias and are valid for this call.
// frames can vary. Write 2 * frames floats. Keep history across calls.
// Audio thread: avoid allocation, locks, logging and file I/O.
void parametric_eq_process(const float *input, float *output, size_t frames, double sample_rate);

#include <stdio.h>
#include "eq.h"
// One publisher (UI thread), one audio callback. Latest complete preset wins.
void parametric_eq_reset(void);
void parametric_eq_publish(const struct EqualizerPreset *preset, bool enabled);
// Call only after the previous audio callback has stopped.
void output_dsp_reset(void);

void output_dsp_set_volume(double linear_gain);

// Apply the shared master volume in place after either EQ path.
void output_volume_apply(float *stereo, size_t frames, double sample_rate);
