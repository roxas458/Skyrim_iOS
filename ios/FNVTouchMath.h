#pragma once
#include <math.h>

/* All inputs are UIKit points. Keep the fractional part between move events. */
typedef struct { double x, y, carryX, carryY; } FNVLook;
typedef struct { int dx, dy; } FNVMouseDelta;
typedef struct { double x, y; } FNVMove;

static inline FNVMouseDelta FNVLookTo(FNVLook *look, double x, double y, double gain) {
    double dx = (x - look->x) * gain + look->carryX;
    double dy = (y - look->y) * gain + look->carryY;
    FNVMouseDelta result = { (int)dx, (int)dy };
    *look = (FNVLook){ x, y, dx - result.dx, dy - result.dy };
    return result;
}

/* x points right, y points forward. Magnitude saturates at the stick radius. */
static inline FNVMove FNVMoveFromOffset(double dx, double dy, double radius) {
    double divisor = fmax(radius, hypot(dx, dy));
    return (FNVMove){ dx / divisor, -dy / divisor };
}

// Radial dead zone, rescaled to retain the full analog range and direction.
static inline FNVMove FNVMoveWithDeadZone(double dx, double dy, double radius, double deadZone) {
    double len = hypot(dx, dy);
    if (!isfinite(len) || !isfinite(radius) || radius <= 0 || !isfinite(deadZone)) return (FNVMove){0,0};
    deadZone = fmax(0.0, fmin(0.30, deadZone));
    if (len <= radius * deadZone || len == 0) return (FNVMove){0,0};
    double magnitude = fmin(1.0, (len / radius - deadZone) / (1.0 - deadZone));
    return (FNVMove){dx / len * magnitude, -dy / len * magnitude};
}

// Translate finger velocity into the native gamepad look channel. Never keep
// rotating at a fixed finger position. All times are monotonic seconds.
typedef struct { double x, y, time, vx, vy; int active; } FNVSwipe;
static inline void FNVSwipeBegin(FNVSwipe *s, double x, double y, double t) {
    *s = (FNVSwipe){x,y,t,0,0,1};
}
static inline void FNVSwipeUpdate(FNVSwipe *s, double x, double y, double t) {
    if (!s->active || !isfinite(t) || t < s->time || t-s->time > 0.25) {
        FNVSwipeBegin(s,x,y,t); return;
    }
    double dx=x-s->x, dy=y-s->y;
    double dt=fmax(1.0/120.0, fmin(0.05,t-s->time));
    double len=hypot(dx,dy);
    double mag=fmin(1.0,len/(dt*480.0));
    if (!isfinite(len) || len <= 0.05) s->vx=s->vy=0;
    else { s->vx=dx/len*mag; s->vy=dy/len*mag; }
    s->x=x; s->y=y; s->time=t;
}
static inline FNVMove FNVSwipeSample(const FNVSwipe *s,double t) {
    double age=t-s->time;
    if (!s->active || !isfinite(age) || age < 0 || age >= 0.085) return (FNVMove){0,0};
    double weight=age<=0.025 ? 1.0 : (0.085-age)/0.060;
    return (FNVMove){s->vx*weight,s->vy*weight};
}
