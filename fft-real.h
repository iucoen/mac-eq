#pragma once

#include <stddef.h>
#include <stdbool.h>

typedef double float64_t;
typedef double float64x2_t __attribute__((vector_size(2 * sizeof(double))));
typedef struct { float64x2_t real, imag; } fft_bin;
typedef struct fft_plan fft_plan;

// Both stereo lanes use the same immutable plan. Supported lengths are
// even products of powers of 2, 3, 5 and 7. Returns NULL on failure.
bool fft_length_supported(size_t length);
fft_plan *fft_plan_create(size_t length);
void fft_plan_destroy(fft_plan *plan);

// Distinct buffers: N stereo frames and N/2+1 stereo complex bins.
// Neither transform allocates. The inverse consumes its spectrum.
// A forward/inverse round trip scales the samples by N.
void fft_forward_real(const fft_plan *plan, const float64x2_t *samples, fft_bin *bins);
void fft_inverse_real(const fft_plan *plan, fft_bin *bins, float64x2_t *samples);

static inline fft_bin fft_bin_product(fft_bin a, fft_bin b) {
    return (fft_bin){a.real*b.real - a.imag*b.imag, a.real*b.imag + a.imag*b.real};
}
