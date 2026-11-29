#pragma once

#include "fft-real.h"

struct fft_convolute;

struct fft_convolute *
fft_convolute_create(size_t fft_size, size_t ifft_size, size_t fir_fft_size,
                     const float64x2_t *fir, size_t fir_len, double gain);
void fft_convolute_destroy(struct fft_convolute *);
void fft_convolute_apply(const struct fft_convolute *, float64x2_t *, void *tmp);
/* Allocates a buffer suitable for either input/output or scratch. */
void *fft_convolute_alloc_buf(const struct fft_convolute *);
