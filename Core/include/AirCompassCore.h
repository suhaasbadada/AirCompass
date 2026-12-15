#ifndef AIRCOMPASS_CORE_H
#define AIRCOMPASS_CORE_H
#include <stdint.h>
#include "AirCompassRoute.h"

uint32_t aircompass_sample_rate(void);

// Accepts the nonzero AIRCOMPASS_CUE_* values in AirCompassRoute.h.
// Returns frames per channel, or zero for invalid input.
uint32_t aircompass_frames(uint32_t cue);

// Supply two distinct, non-overlapping arrays of
// capacity writable floats each. The caller owns them and grants exclusive
// access for this call only. Returns frames written per channel, or zero
// without writing on invalid arguments or insufficient capacity.
uint32_t aircompass_render(uint32_t cue, float *left, float *right, uint32_t capacity);

#endif
