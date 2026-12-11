#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "eq.h"

static void LoadBiQuad(const struct EqualizerFilterParameter *p,
                       unsigned sample_rate,
                       struct BiQuadIIRFilter *biquad)
{
  double A = pow(10, p->gain / 40);
  double omega = 2 * M_PI * p->fc / sample_rate;
  double sn = sin(omega);
  double cs = cos(omega);
  double alpha = sn / (2 * p->q);
  double beta = 2 * sqrt(A) * alpha;

  double b0, b1, b2, a0, a1, a2;

  switch (p->type) {
  case LOW_PASS:
    b0 = (1 - cs) / 2;
    b1 = 1 - cs;
    b2 = (1 - cs) / 2;
    a0 = 1 + alpha;
    a1 = -2 * cs;
    a2 = 1 - alpha;
    break;
  case HIGH_PASS:
    b0 = (1 + cs) / 2;
    b1 = -(1 + cs);
    b2 = (1 + cs) / 2;
    a0 = 1 + alpha;
    a1 = -2 * cs;
    a2 = 1 - alpha;
    break;
  case BAND_PASS:
    b0 = alpha;
    b1 = 0;
    b2 = -alpha;
    a0 = 1 + alpha;
    a1 = -2 * cs;
    a2 = 1 - alpha;
    break;
  case NOTCH:
    b0 = 1;
    b1 = -2 * cs;
    b2 = 1;
    a0 = 1 + alpha;
    a1 = -2 * cs;
    a2 = 1 - alpha;
    break;
  case ALL_PASS:
    b0 = 1 - alpha;
    b1 = -2 * cs;
    b2 = 1 + alpha;
    a0 = 1 + alpha;
    a1 = -2 * cs;
    a2 = 1 - alpha;
    break;
  case PEAKING:
    b0 = 1 + (alpha * A);
    b1 = -2 * cs;
    b2 = 1 - (alpha * A);
    a0 = 1 + (alpha / A);
    a1 = -2 * cs;
    a2 = 1 - (alpha / A);
    break;
  case LOW_SHELF:
    b0 = A * ((A + 1) - (A - 1) * cs + beta);
    b1 = 2 * A * ((A - 1) - (A + 1) * cs);
    b2 = A * ((A + 1) - (A - 1) * cs - beta);
    a0 = (A + 1) + (A - 1) * cs + beta;
    a1 = -2 * ((A - 1) + (A + 1) * cs);
    a2 = (A + 1) + (A - 1) * cs - beta;
    break;
  case HIGH_SHELF:
    b0 = A * ((A + 1) + (A - 1) * cs + beta);
    b1 = -2 * A * ((A - 1) + (A + 1) * cs);
    b2 = A * ((A + 1) + (A - 1) * cs - beta);
    a0 = (A + 1) - (A - 1) * cs + beta;
    a1 = 2 * ((A - 1) - (A + 1) * cs);
    a2 = (A + 1) - (A - 1) * cs - beta;
    break;
  }

  biquad->b0 = b0 / a0;
  biquad->b1 = b1 / a0;
  biquad->b2 = b2 / a0;
  biquad->a1 = a1 / a0;
  biquad->a2 = a2 / a0;

  biquad->s1 = (v2d){};
  biquad->s2 = (v2d){};
}


void
EqualizerLoadFilters(const struct EqualizerPreset *preset,
                     unsigned sample_rate,
                     struct BiQuadIIRFilter *filters)
{
  for (int i = 0; i < preset->num_filters; i++) {
    struct EqualizerFilterParameter band = preset->filters[i];
    if (band.fc >= sample_rate / 2.0) band.fc = sample_rate / 2 - 1;
    LoadBiQuad(&band, sample_rate, &filters[i]);
  }
}

static enum EqualizerFilterType
ParseFilterType(const char *str)
{
#define check_type(type, alt)                                         \
  if (strcasecmp(str, #type) == 0 || strcasecmp(str, alt) == 0)     \
    return type

  check_type(PEAKING, "PK");
  check_type(LOW_PASS, "LP");
  check_type(HIGH_PASS, "HP");
  check_type(BAND_PASS, "BP");
  check_type(NOTCH, "NO");
  check_type(ALL_PASS, "AP");
  check_type(LOW_SHELF, "LS");
  check_type(HIGH_SHELF, "HS");
  if (strcasecmp(str, "LSC") == 0) return LOW_SHELF;
  if (strcasecmp(str, "HSC") == 0) return HIGH_SHELF;
#undef check_type

  return 0;
}

bool EqualizerValidQ(float q)
{
  return isfinite(q) && q >= .001f && q <= 1000;
}

static const char whitespace[] = " \t\r\n";

static int
ParseFilterParams(struct EqualizerFilterParameter *filter, char *params, bool *enabled)
{
  char *token, *saveptr;

  token = strtok_r(params, whitespace, &saveptr);
  if (token == NULL) {
    return -1;
  }

#define next_token() token = strtok_r(NULL, whitespace, &saveptr)
#define skip_token(s) if (token && strcasecmp(token, s) == 0) next_token()

  *enabled = strcasecmp(token, "OFF") != 0;
  if (!*enabled || strcasecmp(token, "ON") == 0) next_token();

  if (!token) return -1;
  filter->type = ParseFilterType(token);
  if (filter->type == 0) {
    return -1;
  }
  next_token();

  skip_token("Fc");
  if (!token || sscanf(token, "%u", &filter->fc) != 1) {
    return -1;
  }
  next_token();
  skip_token("Hz");

  if (filter->type == LOW_SHELF || filter->type == HIGH_SHELF ||
      filter->type == PEAKING) {
    skip_token("Gain");
    if (!token || sscanf(token, "%f", &filter->gain) != 1) {
      return -1;
    }
    next_token();
    skip_token("dB");

  } else {
    filter->gain = 0;
    filter->q = M_SQRT1_2;
    if (!token || strcasecmp(token, "Q") != 0) return 0;
  }

  skip_token("Q");
  char *end = NULL;
  filter->q = token ? strtof(token, &end) : 0;
  if (!token || *end || !EqualizerValidQ(filter->q)) {
    if (*enabled) return -1;
    filter->q = 1.41f;
  }

#undef skip_token
#undef next_token

  return 0;
}

int
EqualizerLoadPreset(struct EqualizerPreset *preset, FILE *inf, bool enabled[MAX_EQ_FILTERS])
{
  char *line = NULL;
  size_t line_size = 0;
  int ret = 0;

  while (!feof(inf)) {
    char *cmd, *params, *saveptr;

    if (getline(&line, &line_size, inf) < 0) {
        break;
    }

    cmd = strtok_r(line, ":", &saveptr);
    if (cmd == NULL) {
      continue;
    }
    params = strtok_r(NULL, ":", &saveptr);

    cmd = strtok_r(cmd, whitespace, &saveptr);
    if (!cmd) continue;
    if (strcasecmp(cmd, "filter") == 0) {
      if (params && preset->num_filters < MAX_EQ_FILTERS) {
        ret = ParseFilterParams(&preset->filters[preset->num_filters], params,
                                &enabled[preset->num_filters]);
        if (ret) break;
        preset->num_filters++;
      } else {
        ret = -1;
        break;
      }
    } else if (strcasecmp(cmd, "preamp") == 0) {
      if (!params || sscanf(params, " %f", &preset->preamp) != 1) {
        ret = -1;
        break;
      }
    }
  }

  free(line);
  return ret;
}
