#include "fft-real.h"
#include <stdint.h>
typedef float64x2_t R;
typedef double S;
typedef fft_bin C;
typedef struct { double real, imag; } T;

#include "fft-impl.h"
#include "fft-twiddle.h"

struct fft_plan {
    uint32_t length;
    T *twiddle;
};

bool fft_length_supported(size_t n)
{
  if (n == 0) return false;
  if (n != (uint32_t)n) return false;
  if (n % 2 == 1) return false;

  while (n % 2 == 0) n /= 2;
  while (n % 3 == 0) n /= 3;
  while (n % 5 == 0) n /= 5;
  while (n % 7 == 0) n /= 7;

  return n == 1;
}

fft_plan *fft_plan_create(size_t length) {
    if (!fft_length_supported(length)) return NULL;
    fft_plan *plan = malloc(sizeof(*plan));
    if (!plan) return NULL;
    plan->length = (uint32_t)length;
    plan->twiddle = fft_gen_twiddle(plan->length);
    if (!plan->twiddle) { free(plan); return NULL; }
    return plan;
}

void fft_plan_destroy(fft_plan *plan) {
    if (plan) free(plan->twiddle);
    free(plan);
}

void fft_forward_real(const fft_plan *plan, const R *samples, fft_bin *bins) {
    uint32_t half = plan->length / 2;
    fft_recursive((const C *)samples, bins, half, plan->twiddle, 1, 2);
    fft_real_split(false, bins, half, plan->twiddle);
}

void fft_inverse_real(const fft_plan *plan, fft_bin *bins, R *samples) {
    uint32_t half = plan->length / 2;
    fft_real_split(true, bins, half, plan->twiddle);
    fft_recursive(bins, (C *)samples, half, plan->twiddle, 1, 2);
}
