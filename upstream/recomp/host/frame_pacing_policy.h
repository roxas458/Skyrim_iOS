#pragma once
#include <stdint.h>

typedef struct {
    unsigned target;
    uint64_t cool_since;
    uint64_t last_sample;
    int cooling;
} SkyrimThermalPacing;

// iOS thermal values: nominal=0, fair=1, serious=2, critical=3.
// React promptly to pressure, recover only after sustained cool samples.
// A suspend or backwards clock must not count as a period of cool gameplay.
static inline unsigned skyrim_thermal_target(SkyrimThermalPacing *s, uint64_t now,
                                              int thermal, int low_power) {
    if (!s->target) s->target = 60;
    if (now < s->last_sample || now - s->last_sample > 3000000000ull)
        s->cooling = 0;
    s->last_sample = now;
    if (low_power || thermal >= 2) {
        s->target = 30;
        s->cooling = 0;
    } else if (s->target == 30 && thermal == 0) {
        if (!s->cooling) { s->cool_since = now; s->cooling = 1; }
        if (now - s->cool_since >= 20000000000ull) {
            s->target = 60;
            s->cooling = 0;
        }
    } else {
        s->cooling = 0;
    }
    return s->target;
}

// Keep the user preference separate from thermal hysteresis. Going back to
// Performance must never clear a cooldown, and a cool device must stay capped
// in Battery mode. The unpaced diagnostic overrides both.
static inline unsigned skyrim_frame_target(unsigned limit, unsigned thermal_limit,
                                           int novsync) {
    if (novsync) return 0;
    return limit == 30 || thermal_limit == 30 ? 30u : 60u;
}

static inline int skyrim_frame_needs_duration(unsigned target, int refresh_hz) {
    return target == 30 || (target == 60 && refresh_hz > 62);
}

static inline uint64_t skyrim_frame_delay(uint64_t previous, uint64_t now, unsigned fps) {
    if (!previous || !fps || now < previous) return 0;
    uint64_t period = (1000000000ull + fps - 1) / fps;
    uint64_t elapsed = now - previous;
    return elapsed < period ? period - elapsed : 0;
}
