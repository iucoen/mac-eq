// Small direct-DFT reference tests through the selected C convolution API.
#define _GNU_SOURCE
#include <math.h>
#include <stdalign.h>
#include <stdbool.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

#include "fft-convolute.h"

#define LANE(x, lane) ((x)[lane])

#define LANES ((size_t)2)

typedef struct { long double real, imag; } reference_t;

// Independent reference: circular FIR in time, direct DFT, then evaluate
// the retained frequencies at the output sample positions. Split the
// input Nyquist equally when interpolating; sum both contributions at
// the output Nyquist when decimating.
static void
reference(const float64x2_t *input, size_t n, size_t m, size_t lane,
          const float64x2_t *fir, size_t fir_len,
          const reference_t *n_twiddle, const reference_t *m_twiddle,
          reference_t *output)
{
  long double *filtered = calloc(n, sizeof(*filtered));
  reference_t *spectrum = calloc(n, sizeof(*spectrum));

  for (size_t j = 0; j < n; j++) {
    for (size_t h = 0; h < fir_len; h++) {
      const size_t k = (j + n - h) % n;
      filtered[j] += LANE(input[k], lane) * (long double)LANE(fir[h], lane);
    }
  }
  for (size_t k = 0; k < n; k++) {
    for (size_t j = 0; j < n; j++) {
      const reference_t w = n_twiddle[(j * k) % n];
      const long double c = w.real, s = -w.imag;
      spectrum[k].real += filtered[j] * c / n;
      spectrum[k].imag += filtered[j] * s / n;
    }
  }
  for (size_t j = 0; j < m; j++) {
    reference_t sum = spectrum[0];
    for (size_t k = 1; k < n/2 && k <= m/2; k++) {
      const reference_t w = m_twiddle[(j * k) % m];
      const long double c = w.real, s = w.imag;
      sum.real += (spectrum[k].real + spectrum[n-k].real) * c
                + (spectrum[n-k].imag - spectrum[k].imag) * s;
      sum.imag += (spectrum[k].imag + spectrum[n-k].imag) * c
                + (spectrum[k].real - spectrum[n-k].real) * s;
    }
    if (n <= m) {
      const long double c = m_twiddle[((n/2) * j) % m].real;
      sum.real += spectrum[n/2].real * c;
      sum.imag += spectrum[n/2].imag * c;
    }
    output[j] = sum;
  }
  free(filtered);
  free(spectrum);
}

#define float64x2_bcast(x) ((float64x2_t){ (x), (x) })

int main(void)
{
  // Exercise every radix, repeated factors, and mixed-radix orderings.
  // The real FFT uses N/2 complex points: N=98 exercises 7*7, while
  // N=196 exercises 2*7*7 and N=210 exercises 3*5*7.
  static const size_t sizes[] = {
    2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 24, 28, 30, 32,
    36, 42, 50, 54, 64, 70, 98, 100, 128, 150, 196, 210
  };
  static const float64x2_t filters[][2] = {
    { float64x2_bcast(1.0), float64x2_bcast(0.0) },
    { float64x2_bcast(0.0), float64x2_bcast(1.0) },
    { float64x2_bcast(0.25), float64x2_bcast(0.75) }
  };
  const double tolerance = sizeof(double) == sizeof(float) ? 2e-5 : 1e-11;
  double worst = 0;
  unsigned failures = 0, cases = 0;
  reference_t *twiddle[sizeof(sizes)/sizeof(sizes[0])];
  const long double pi = acosl(-1.0L);
  // Independent long-double roots, shared across pairs, filters, and lanes.
  for (size_t a = 0; a < sizeof(sizes)/sizeof(sizes[0]); ++a) {
    twiddle[a] = calloc(sizes[a], sizeof(*twiddle[a]));
    for (size_t k = 0; k < sizes[a]; ++k) {
      const long double angle = 2 * pi * k / sizes[a];
      twiddle[a][k].real = cosl(angle);
      twiddle[a][k].imag = sinl(angle);
    }
  }

  // Reject invalid lengths in each of the three transform positions.
  static const size_t invalid[] = {0, 1, 3, 11, 22};
  for (size_t i = 0; i < sizeof(invalid)/sizeof(invalid[0]); ++i) {
    for (size_t position = 0; position < 3; ++position) {
      size_t lengths[] = {8, 8, 8};
      lengths[position] = invalid[i];
      struct fft_convolute *fft = fft_convolute_create(
          lengths[0], lengths[1], lengths[2], filters[0], 1, 1);
      if (fft) {
        fprintf(stderr, "Accepted invalid length %zu at position %zu\n",
                invalid[i], position);
        fft_convolute_destroy(fft);
        failures++;
      }
      cases++;
    }
  }

  for (size_t a = 0; a < sizeof(sizes)/sizeof(sizes[0]); a++) {
    const size_t n = sizes[a];
    for (size_t b = 0; b < sizeof(sizes)/sizeof(sizes[0]); b++) {
      const size_t m = sizes[b];
      float64x2_t *input = aligned_alloc(alignof(float64x2_t), n * sizeof(*input));
      reference_t *expected = calloc(m, sizeof(*expected));

      for (size_t j = 0; j < n; j++) {
        for (size_t lane = 0; lane < LANES; lane++) {
          // Include DC, input Nyquist, arbitrary phase, and a sine at the
          // output Nyquist. The 8 -> 4 delay case must retain that sine.
          const double phase = 2 * M_PI * (m/2) * j / n;
          LANE(input[j], lane) = (double)(0.3 + sin(phase)
            + cos(1.234*j + 0.7*lane) + 0.2*(j%2 ? -1 : 1));
        }
      }
      for (size_t h = 0; h < sizeof(filters)/sizeof(filters[0]); h++) {
        struct fft_convolute *fft = fft_convolute_create(n, m, n, filters[h], 2, 1);
        float64x2_t *rx = fft_convolute_alloc_buf(fft);
        void *tmp = fft_convolute_alloc_buf(fft);
        memcpy(rx, input, n * sizeof(*rx));
        fft_convolute_apply(fft, rx, tmp);
        {
          double error = 0;
          bool failed = false;
          for (size_t lane = 0; lane < LANES; lane++) {
            reference(input, n, m, lane, filters[h], 2, twiddle[a], twiddle[b], expected);
            for (size_t j = 0; j < m; j++) {
              const long double re = LANE(rx[j], lane);
              const double e = (double)hypotl(re - expected[j].real, expected[j].imag);
              if (!(e <= tolerance)) failed = true;
              if (e > error) error = e;
            }
          }
          if (error > worst) worst = error;
          if (failed) {
            fprintf(stderr, "%zu -> %zu, filter %zu, %s: error %.9g\n",
                    n, m, h, "real", error);
            failures++;
          }
          cases++;
        }
        free(tmp);
        free(rx);
        fft_convolute_destroy(fft);
      }
      free(input); free(expected);
    }
  }
  for (size_t a = 0; a < sizeof(sizes)/sizeof(sizes[0]); ++a) free(twiddle[a]);
  printf("%u cases, %zu lanes, %u failures, maximum error %.9g\n",
         cases, LANES, failures, worst);
  return failures != 0;
}
