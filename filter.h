#pragma once
#include <stddef.h>

// Stereo Float32, interleaved L,R. Buffers are distinct and valid for this call.
// frames can vary. Write 2 * frames floats. Keep history across calls.
// Audio thread: avoid allocation, locks, logging and file I/O.
void filter(const float *input, float *output, size_t frames, double sample_rate);

#include <stdio.h>
#include "eq.h"
// One publisher (UI thread), one audio callback. Latest complete preset wins.
void filter_publish(const struct EqualizerPreset *preset);
// Call only after the previous audio callback has stopped.
void filter_reset(void);

void filter_set_volume(double linear_gain);
