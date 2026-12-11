#pragma once
// Conservative launch-time policy. Never alter the running game's graphics.
// NSProcessInfo thermal values: nominal=0, fair=1, serious=2, critical=3.
static inline unsigned skyrim_prewarm_workers(unsigned active_cpus, int thermal, int low_power) {
    if (low_power || thermal >= 2 || active_cpus <= 2) return 1;
    if (thermal == 1 || active_cpus < 6) return 2;
    return 4;
}
