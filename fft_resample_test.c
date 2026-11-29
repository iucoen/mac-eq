// FFT roundoff test through the SIMD configuration selected by fft-convolute.h.
// Build with make fft_resample_test.
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#include "fft-convolute.h"

#define LANES ((size_t)2)

static long double
sine(size_t j, size_t count, size_t lane)
{
  // 375 Hz occupies bin 160 in both blocks, avoiding spectral leakage.
  const long double pi = acosl(-1.0L);
  return sinl(2 * pi * ((160 * j) % count) / count + 0.7L * lane);
}

static unsigned
report(const char *stage, const float64x2_t *rx, size_t count)
{
  const double tolerance = sizeof(double) == sizeof(float) ? 2e-5 : 1e-11;
  long double squared_error = 0, squared_signal = 0;
  double maximum_error = 0;
  bool failed = false;

  for (size_t lane = 0; lane < LANES; ++lane) {
    for (size_t j = 0; j < count; ++j) {
      const long double expected = sine(j, count, lane);
      const double error = (double)fabsl((long double)rx[j][lane] - expected);
      squared_error += (long double)error * error;
      squared_signal += expected * expected;
      if (!(error <= tolerance)) failed = true;
      if (error > maximum_error) maximum_error = error;
    }
  }
  const double rms_error = (double)sqrtl(squared_error / (count * LANES));
  const double signal_rms = (double)sqrtl(squared_signal / (count * LANES));
  printf("%s: %zu lanes, %s, maximum error %.9g, RMS error %.9g, "
         "RMS noise %.2f dB re 1.0, SNR %.2f dB\n",
         stage, LANES, failed ? "FAIL" : "PASS", maximum_error, rms_error,
         20 * log10(rms_error), 20 * log10(signal_rms / rms_error));
  return failed;
}

int main(void)
{
  const size_t n = 20480, m = 18816;
  const float64x2_t identity[] = {{1.0, 1.0}};
  unsigned failures = 0;
  struct fft_convolute *down = fft_convolute_create(n, m, n, identity, 1, 1.0);
  struct fft_convolute *up = fft_convolute_create(m, n, m, identity, 1, 1.0);
  if (!down || !up) {
    fprintf(stderr, "Unable to create resamplers\n");
    if (down) fft_convolute_destroy(down);
    if (up) fft_convolute_destroy(up);
    return EXIT_FAILURE;
  }
  // Both directions have the same maximum length. Use the API for both buffers.
  float64x2_t *rx = fft_convolute_alloc_buf(down);
  void *tmp = fft_convolute_alloc_buf(down);
  if (!rx || !tmp) {
    fprintf(stderr, "Unable to allocate FFT buffers\n");
    free(rx);
    free(tmp);
    fft_convolute_destroy(down);
    fft_convolute_destroy(up);
    return EXIT_FAILURE;
  }
  for (size_t j = 0; j < n; ++j) {
    for (size_t lane = 0; lane < LANES; ++lane) {
      rx[j][lane] = (double)sine(j, n, lane);
    }
  }
  for (unsigned round = 1; round <= 10; ++round) {
    fft_convolute_apply(down, rx, tmp);
    if (round == 1) failures += report("first downsample 20480 -> 18816", rx, m);
    fft_convolute_apply(up, rx, tmp);
    if (round == 1) failures += report("after 1 round trip at 48 kHz", rx, n);
    if (round == 10) failures += report("after 10 round trips at 48 kHz", rx, n);
  }
  free(tmp);
  free(rx);
  fft_convolute_destroy(up);
  fft_convolute_destroy(down);
  return failures ? EXIT_FAILURE : EXIT_SUCCESS;
}
