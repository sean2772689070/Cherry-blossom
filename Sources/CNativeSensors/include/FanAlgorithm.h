#ifndef MC_FAN_ALGORITHM_H
#define MC_FAN_ALGORITHM_H
#include <math.h>
#include <stdbool.h>

#define MC_FAN_LIMIT 4200.0
#define MC_FAN_THERMAL_LIMIT 85.0

typedef struct {
    double temperature, target, last_time, cooling_since;
    bool ready, cooling;
} MCFanCurve;

// Pure control step: hardware I/O and safety fallback stay in the helper.
// Rising temperatures bypass filtering; falling temperatures require 1.5 C
// hysteresis and 8 seconds of sustained cooling, then a 12-second low-pass.
static inline double mc_fan_curve_step(MCFanCurve *s, double temperature,
                                       double minimum, double maximum,
                                       double start, double end, double now) {
    double cap = fmin(maximum, MC_FAN_LIMIT);
    if (!isfinite(temperature) || !isfinite(minimum) || !isfinite(maximum) ||
        !isfinite(start) || !isfinite(end) || !isfinite(now) || minimum <= 0 ||
        cap < minimum || end - start < 10 || temperature < 5 ||
        temperature >= MC_FAN_THERMAL_LIMIT) return NAN;
    double dt = s->ready ? fmax(0, fmin(2, now - s->last_time)) : 1;
    if (!s->ready) {
        s->temperature = temperature;
        s->target = fmax(minimum, fmin(cap, s->target));
    } else if (temperature >= s->temperature) {
        s->temperature = temperature;
        s->cooling = false;
    } else if (temperature <= s->temperature - 1.5) {
        if (!s->cooling) { s->cooling = true; s->cooling_since = now; }
        if (now - s->cooling_since >= 8)
            s->temperature += (temperature - s->temperature) * (1 - exp(-dt / 12));
    } else { s->cooling = false; }
    double fraction = fmax(0, fmin(1, (s->temperature - start) / (end - start)));
    double wanted = minimum + fraction * (cap - minimum);
    double result = fmax(s->target - 80 * dt, fmin(wanted, s->target + 400 * dt));
    // Never smooth away a hot spike at the configured maximum temperature.
    if (temperature >= end) result = cap;
    s->target = fmax(minimum, fmin(cap, result));
    s->last_time = now;
    s->ready = true;
    return s->target;
}
#endif
