#pragma once
#include "FNVTouchLayout.h"
#include <math.h>

// Journal and general menus share the same control set and input bindings.
static inline unsigned FNVHUDContext(uint8_t mode) {
    if (mode & FNVModeDialogue) return 3;
    if (mode & FNVModeFrontend) return 2;
    if (mode & FNVModeMenu) return 1;
    return 0;
}
static inline int FNVHUDResetForMode(uint8_t oldMode,uint8_t newMode) {
    return FNVHUDContext(oldMode)!=FNVHUDContext(newMode);
}
static inline int FNVHUDReleaseForWeapon(const FNVControl *c,int drawn) {
    return c->kind==FNVControlPrimary || !(c->modes&(drawn?FNVModeDrawn:FNVModeSheathed));
}
static inline int FNVHUDMenuShortcut(uint16_t mask) {
    return mask==0x0010 || mask==0x2000 || mask==0x0020 || mask==0x0001;
}
static inline int FNVHUDHapticLevel(int level) { return level<0?0:level>3?3:level; }
// At most one accepted pulse per 45ms; disabled and ineligible requests
// never consume the cooldown. A backwards clock permits a fresh pulse.
static inline int FNVHUDHapticPulse(double *last,int level,int eligible,double now) {
    if (!FNVHUDHapticLevel(level)||!eligible||!isfinite(now)) return 0;
    if (*last>=0 && now>=*last && now-*last<0.045) return 0;
    *last=now;return 1;
}
