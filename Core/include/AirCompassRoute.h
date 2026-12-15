#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AirCompassRoute AirCompassRoute;
typedef struct {
    double latitude, longitude; // degrees
} AirCompassPoint;

#define AIRCOMPASS_ROUTE_UNCERTAIN 0u
#define AIRCOMPASS_ROUTE_TRACKING 1u
#define AIRCOMPASS_ROUTE_OFF_ROUTE 2u
#define AIRCOMPASS_ROUTE_ARRIVED 3u
#define AIRCOMPASS_ROUTE_WRONG_WAY 4u
#define AIRCOMPASS_ROUTE_AMBIGUOUS 5u

#define AIRCOMPASS_SIDE_LEFT 0u
#define AIRCOMPASS_SIDE_RIGHT 1u
#define AIRCOMPASS_SIDE_NONE 2u
#define AIRCOMPASS_SIDE_U_TURN 3u

#define AIRCOMPASS_CUE_NONE 0u
#define AIRCOMPASS_CUE_LEFT_AHEAD 1u
#define AIRCOMPASS_CUE_LEFT_NOW 2u
#define AIRCOMPASS_CUE_RIGHT_AHEAD 3u
#define AIRCOMPASS_CUE_RIGHT_NOW 4u
#define AIRCOMPASS_CUE_U_TURN 5u
#define AIRCOMPASS_CUE_WRONG_WAY 6u
#define AIRCOMPASS_CUE_ARRIVAL 7u

typedef struct {
    uint32_t status;
    uint32_t side;          // next turn, or NONE on the final stretch
    double distance_meters; // along route to that turn or the end
    uint32_t sound;         // one-shot AIRCOMPASS_CUE_* or NONE
} AirCompassProgress;

typedef struct {
    double length_meters;    // filtered route length
    double first_cue_meters; // estimated distance from start; ignore if sound is NONE
    uint32_t sound;          // first planned AIRCOMPASS_CUE_* or NONE
} AirCompassForecast;

// Copies the walking polyline in travel order. Provide count initialized,
// contiguous points readable for this call. Returns NULL for invalid input:
// count outside 2..16384, |latitude| > 85, |longitude| > 180, nonfinite
// coordinates, or a filtered route outside 10 m..50 km.
AirCompassRoute *aircompass_route_create(const AirCompassPoint *points, uint32_t count);

// Both reads are constant time. Serialize with update and free. NULL returns zeros.
// Furthest matched position, not distance walked. May be short of the end at arrival.
double aircompass_route_progress_meters(const AirCompassRoute *route);

// Original plan, independent of progress. Assumes accurate on-route fixes;
// an ambiguous cue position yields NONE. On turn-free routes this estimates
// entry into the arrival zone; live arrival requires a second reliable fix.
AirCompassForecast aircompass_route_forecast(const AirCompassRoute *route);

// Submit fresh fixes in order. Accuracy outside 0..10 m or invalid coordinates
// yield UNCERTAIN. Only TRACKING carries a side/distance/event; otherwise
// these are NONE/0. Pass elapsed seconds since the previous fix, or zero
// for the first fix or after a pause. ARRIVED is terminal. NULL returns UNCERTAIN.
// Use a live handle exclusively; serialize updates and free.
AirCompassProgress aircompass_route_update(AirCompassRoute *route, AirCompassPoint point,
                                          double horizontal_accuracy_meters, double elapsed_seconds);

// Same rules as update. Supply the immediately preceding, distinct fresh fix
// from this batch (within five seconds) as arrival evidence only.
AirCompassProgress aircompass_route_update_batch(AirCompassRoute *route, AirCompassPoint point,
    double accuracy, double elapsed, AirCompassPoint prior, double prior_accuracy);

// Same ownership and timing rules as update. Pass zero elapsed time on entry.
// Stay silent until two fixes confirm a forward rejoin; then resume normal updates.
AirCompassProgress aircompass_route_shortcut(AirCompassRoute *route, AirCompassPoint point,
                                            double horizontal_accuracy_meters, double elapsed_seconds);

// Free each created handle exactly once. NULL is a no-op.
void aircompass_route_free(AirCompassRoute *route);

#ifdef __cplusplus
}
#endif
