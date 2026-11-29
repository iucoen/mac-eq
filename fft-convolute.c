#include <stdalign.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "fft-convolute.h"

struct fft_convolute {
  uint32_t fft_size;
  uint32_t ifft_size;
  fft_plan *forward_plan;
  fft_plan *inverse_plan;
  fft_bin *fh;
};

struct fft_convolute *
fft_convolute_create(size_t fft_size, size_t ifft_size, size_t fir_fft_size,
                     const float64x2_t *fir, size_t fir_len, double gain)
{
  struct fft_convolute *fft;
  const size_t min_N = (fft_size < ifft_size) ? fft_size : ifft_size;
  const size_t fh_size = ((fir_fft_size > min_N) ? fir_fft_size : min_N)/2 + 1;
  float64x2_t *tmp = NULL;
  fft_plan *fir_plan = NULL;
  size_t i;

  if (!fft_length_supported(fft_size) || !fft_length_supported(ifft_size) ||
      !fft_length_supported(fir_fft_size)) return NULL;

  fft = calloc(1, sizeof(*fft));

  if (!fft) return NULL;

  fft->fft_size = fft_size;
  fft->ifft_size = ifft_size;

  fft->forward_plan = fft_plan_create(fft_size);
  if (fft_size != ifft_size) {
    fft->inverse_plan = fft_plan_create(ifft_size);
  } else {
    fft->inverse_plan = fft->forward_plan;
  }

  if (fir_fft_size == fft_size) {
    fir_plan = fft->forward_plan;
  } else if (fir_fft_size == ifft_size) {
    fir_plan = fft->inverse_plan;
  } else {
    fir_plan = fft_plan_create(fir_fft_size);
  }

  // Multiply IFFT scaling factor into gain.
  gain /= fft_size;

  tmp = aligned_alloc(alignof(float64x2_t), fir_fft_size * sizeof(float64x2_t));
  fft->fh = aligned_alloc(alignof(fft_bin), fh_size * sizeof(fft_bin));
  if (!fft->forward_plan || !fft->inverse_plan || !fir_plan || !tmp || !fft->fh) {
    if (fir_plan != fft->forward_plan && fir_plan != fft->inverse_plan) fft_plan_destroy(fir_plan);
    free(tmp);
    fft_convolute_destroy(fft);
    return NULL;
  }
  for (i = 0; i < fir_fft_size && i < fir_len; i++) {
    tmp[i] = fir[i] * gain;
  }
  for (; i < fir_fft_size; i++) {
    tmp[i] = (float64x2_t){};
  }

  // Real FFT
  fft_forward_real(fir_plan, tmp, fft->fh);

  for (i = fir_fft_size/2 + 1; i < fh_size; i++) {
    fft->fh[i] = (fft_bin){};
  }

  if (fir_plan != fft->forward_plan && fir_plan != fft->inverse_plan) {
    fft_plan_destroy(fir_plan);
  }
  free(tmp);

  return fft;
}

void
fft_convolute_destroy(struct fft_convolute *fft)
{
  free(fft->fh);
  if (fft->inverse_plan != fft->forward_plan) {
    fft_plan_destroy(fft->inverse_plan);
  }
  fft_plan_destroy(fft->forward_plan);
  free(fft);
}

void
fft_convolute_apply(const struct fft_convolute *fft, float64x2_t *x, void *tmpbuf)
{
  const size_t N = fft->fft_size;
  const size_t INV_N = fft->ifft_size;
  const size_t min_N = (N < INV_N) ? N : INV_N;
  size_t i;
  fft_bin *tmp = tmpbuf;

  // Real FFT
  fft_forward_real(fft->forward_plan, x, tmp);

  // Upsampling, half nyquist, since it will be duplicated to +/- sides.
  if (INV_N > N) {
    tmp[N/2].real *= 0.5;
    tmp[N/2].imag *= 0.5;
    memset(&tmp[N/2 + 1], 0, (INV_N/2 - N/2) * sizeof(fft_bin));
  }

  // Convolution theorem.
  for (i = 0; i <= min_N/2; i++) {
    tmp[i] = fft_bin_product(tmp[i], fft->fh[i]);
  }

  // Merge the filtered +/- output Nyquist contributions. Merging before
  // filtering would discard the input phase before the FIR acts on it.
  if (INV_N < N) {
    tmp[INV_N/2].real *= 2;
    tmp[INV_N/2].imag = (float64x2_t){0};
  }

  // Real IFFT
  fft_inverse_real(fft->inverse_plan, tmp, x);
}

void *fft_convolute_alloc_buf(const struct fft_convolute *fft)
{
  const size_t N = fft->fft_size;
  const size_t INV_N = fft->ifft_size;
  const size_t max_N = (N > INV_N) ? N : INV_N;

  return aligned_alloc(alignof(float64x2_t), sizeof(float64x2_t) * (max_N + 2));
}
