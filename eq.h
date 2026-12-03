#pragma once
#include <stdbool.h>
#include <stdio.h>

typedef double v2d __attribute__((vector_size(sizeof(double) * 2)));

struct BiQuadIIRFilter {
  double b0, b1, b2, a1, a2;
  v2d s1, s2;
};

static inline v2d
BiQuadProcess(struct BiQuadIIRFilter *biquad, v2d x)
{
  v2d y;

  y          = biquad->b0 * x                  + biquad->s1;
  biquad->s1 = biquad->b1 * x - biquad->a1 * y + biquad->s2;
  biquad->s2 = biquad->b2 * x - biquad->a2 * y;

  return y;
}

static inline v2d
BiQuadCascade(struct BiQuadIIRFilter *biquads, int num_filters, v2d sample)
{
  for (int i = 0; i < num_filters; i++) {
    sample = BiQuadProcess(biquads++, sample);
  }
  return sample;
}

enum EqualizerFilterType {
  PEAKING = 1,
  LOW_PASS,
  HIGH_PASS,
  BAND_PASS,
  LOW_SHELF,
  HIGH_SHELF,
  NOTCH,
  ALL_PASS,
};

struct EqualizerFilterParameter {
  enum EqualizerFilterType type;
  unsigned fc;
  float gain;
  float q;
};

#define MAX_EQ_FILTERS 16
struct EqualizerPreset {
  float preamp;
  int num_filters;
  struct EqualizerFilterParameter filters[MAX_EQ_FILTERS];
};

void EqualizerLoadFilters(const struct EqualizerPreset *preset,
                          unsigned sample_rate,
                          struct BiQuadIIRFilter *filters);
bool EqualizerValidQ(float q);
int EqualizerLoadPreset(struct EqualizerPreset *preset, FILE *inf, bool enabled[MAX_EQ_FILTERS]);
