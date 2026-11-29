#pragma once

#include <math.h>

#ifdef __APPLE__
#define sincos __sincos
#endif

static T *fft_gen_twiddle(uint32_t N)
{
  const uint32_t twiddle_size = (N + 1) / 2, quadrant_size = (N + 3)/4;
  T *twiddle = malloc(twiddle_size * sizeof(twiddle[0]));

  if (!twiddle) return NULL;

  // If N is odd, fill two quadrants. Otherwise, fill a single quadrant
  // if N/2 is odd, else fill half of quadrant.
  const uint32_t fill_end = (N % 2) ? twiddle_size : ((N % 4) ? quadrant_size : (N + 7)/8);

  const double angle = 2.0 * M_PI / N;
  uint32_t i = 0;

  twiddle[i++] = (T){ 1.0, 0.0 };

  while (i < fill_end) {
    double s, c;
    sincos(angle * i, &s, &c);
    twiddle[i++] = (T){ c, -s };
  }

  if (i * 8 == N) {
    twiddle[i++] = (T){ M_SQRT1_2, -M_SQRT1_2 };
  }

  // Finish quadrant by reflecting across y = x.
  while (i < quadrant_size) {
    const T t = twiddle[N/4 - i];
    // Reflect across y=-x, i.e. swap imag and real and negate.
    twiddle[i++] = (T){ -t.imag, -t.real };
  }

  if (i * 4 == N) {
    twiddle[i++] = (T){ 0.0, -1.0 };
  }

  // Finish second quadrant by reflecting across y axis.
  while (i < twiddle_size) {
    const T t = twiddle[N/2 - i];
    twiddle[i++] = (T){ -t.real, t.imag };
  }

  return twiddle;
}
