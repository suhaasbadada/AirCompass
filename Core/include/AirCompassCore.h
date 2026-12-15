#ifndef AIRCOMPASS_CORE_H
#define AIRCOMPASS_CORE_H
#include <stdint.h>
#include "AirCompassRoute.h"

uint32_t aircompass_sample_rate(void);

// now: 0 = ahead, 1 = now. Returns frames per channel, or zero for invalid input.
uint32_t aircompass_frames(uint32_t now);

// side: 0 = left, 1 = right. Supply two distinct, non-overlapping arrays of
// capacity writable floats each. The caller owns them and grants exclusive
// access for this call only. Returns frames written per channel, or zero
// without writing on invalid arguments or insufficient capacity.
uint32_t aircompass_render(uint32_t side, uint32_t now, float *left, float *right,
                           uint32_t capacity);

#endif
