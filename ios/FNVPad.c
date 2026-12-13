#include "FNVPad.h"
#include "input.h"
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <time.h>

// Touch overlay state and physical-controller state are kept separately and merged
// in fnv_pad_snapshot, so a connected controller works alongside the touch layer
// instead of replacing it.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

// Touch overlay
static int16_t x, y;
static uint32_t packet;
static int analog;
static uint16_t buttons;
static uint16_t unsampled_buttons, pending_taps;
// A completed tap is delivered at most once to XInput, and expires rather
// than arriving late after a stalled game. No buffering of triggers or latches.
#define TAP_BUFFER_NS 100000000ull
static uint64_t tap_expires[16];
static uint8_t triggers[2];

// Physical controller
static FNVPadState physical;
static int connected;

// Touch look. A swipe is a delta while a stick is a position, so the deflection is
// held only briefly: a finger that stops moving sends no further events and the
// stick recentres on its own, with no timer to run.
#define LOOK_HOLD_NS 150000000ull  /* 150 ms: a safety net if the view's frame tick stops */
static int16_t look_x, look_y;
static uint64_t look_ns;
static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static int16_t axis(float v) {
    if (!isfinite(v)) return 0;
    return (int16_t)lroundf(fmaxf(-1, fminf(1, v)) * 32767);
}

void fnv_move(float right, float forward) {
    pthread_mutex_lock(&lock);
    int16_t nextX = axis(right), nextY = axis(forward);
    if (nextX != x || nextY != y) {
        x = nextX; y = nextY; ++packet;
        if (!analog) {
            input_key(0x11, y > 5500); input_key(0x1f, y < -5500);
            input_key(0x20, x > 5500); input_key(0x1e, x < -5500);
        }
    }
    pthread_mutex_unlock(&lock);
}

// x/y are stick deflection in -1..1, resent every frame by the view while the finger is
// held. Zero must register too, otherwise releasing the stick would not stop the camera.
void fnv_pad_look(float x, float y) {
    pthread_mutex_lock(&lock);
    int16_t nx = axis(x), ny = axis(-y);                   // screen y grows downward
    if (nx != look_x || ny != look_y) ++packet;
    look_x = nx; look_y = ny; look_ns = now_ns();
    pthread_mutex_unlock(&lock);
}

void fnv_pad_state(int16_t *outX, int16_t *outY, uint32_t *seq) {
    pthread_mutex_lock(&lock);
    *outX = x; *outY = y; *seq = packet;
    pthread_mutex_unlock(&lock);
}

void fnv_use_analog(int enabled) {
    // Called during startup, before accepting movement.
    pthread_mutex_lock(&lock); analog = !!enabled; pthread_mutex_unlock(&lock);
}

// Analog stick handling is enabled either by the touch layer asking for it or by a
// physical controller being present. dinput.c calls this to decide axis vs key input.
int fnv_analog_enabled(void) {
    pthread_mutex_lock(&lock);
    int enabled = analog || connected;
    pthread_mutex_unlock(&lock);
    return enabled;
}

// Reject small centre drift before comparing packets. This is a noise
// floor of 1/32 full travel, independent of the touch movement dead zone.
static void filter_stick(int16_t *sx, int16_t *sy) {
    int32_t dx = *sx, dy = *sy;
    uint32_t radius2 = (uint32_t)(dx * dx) + (uint32_t)(dy * dy);
    if (radius2 <= 1024u * 1024u) *sx = *sy = 0;
}

void fnv_pad_physical_state(const FNVPadState *state, int is_connected) {
    FNVPadState next = {0};
    if (is_connected && state) {
        next = *state;
        filter_stick(&next.lx, &next.ly);
        filter_stick(&next.rx, &next.ry);
    }
    pthread_mutex_lock(&lock);
    next.packet = physical.packet; // the controller's packet number is independent
    if (connected != !!is_connected || memcmp(&next, &physical, sizeof next) != 0) {
        ++next.packet;
        physical = next;
    }
    connected = !!is_connected;
    pthread_mutex_unlock(&lock);
}

int fnv_pad_connected(void) {
    pthread_mutex_lock(&lock);
    int c = connected;
    pthread_mutex_unlock(&lock);
    return c;
}

// Merge both input sources: buttons and triggers combine, and the physical sticks
// win only while actually deflected, so resting a controller never blocks touch.
void fnv_pad_snapshot(FNVPadState *state) {
    pthread_mutex_lock(&lock);
    FNVPadState out;
    uint64_t now = now_ns();
    uint16_t pulses = pending_taps;
    for (unsigned i=0;i<16;i++)
        if ((pulses&(1u<<i)) && now>=tap_expires[i]) pulses&=(uint16_t)~(1u<<i);
    if (pulses!=pending_taps) ++packet;
    if (look_ns && now - look_ns >= LOOK_HOLD_NS) {
        if (look_x || look_y) ++packet;
        look_ns = 0;
        look_x = look_y = 0;
    }
    out.packet = packet + physical.packet;
    out.buttons = (uint16_t)(buttons | physical.buttons | pulses);
    unsampled_buttons=0; // the current level has reached the guest
    pending_taps=0;
    if (pulses) ++packet; // next poll sees the release and a new packet
    out.left_trigger  = triggers[0] > physical.left_trigger  ? triggers[0] : physical.left_trigger;
    out.right_trigger = triggers[1] > physical.right_trigger ? triggers[1] : physical.right_trigger;
    // Choose a whole vector per stick. An intentional zero on one physical
    // axis must never pick up movement from a finger on the other source.
    int left = physical.lx || physical.ly;
    int right = physical.rx || physical.ry;
    out.lx = left ? physical.lx : x;
    out.ly = left ? physical.ly : y;
    out.rx = right ? physical.rx : look_x;
    out.ry = right ? physical.ry : look_y;
    *state = out;
    pthread_mutex_unlock(&lock);
}

void fnv_pad_reset(void) {
    pthread_mutex_lock(&lock);
    if (x || y) {
        x = y = 0; ++packet;
        if (!analog) {
            input_key(0x11, 0); input_key(0x1f, 0);
            input_key(0x20, 0); input_key(0x1e, 0);
        }
    }
    if (buttons || pending_taps || triggers[0] || triggers[1]) {
        buttons = 0; triggers[0] = triggers[1] = 0; packet++;
    }
    unsampled_buttons=pending_taps=0;
    memset(tap_expires,0,sizeof tap_expires);
    if (look_x || look_y) packet++;
    look_x = look_y = 0; look_ns = 0;
    // Resetting the overlay must not cancel an independent controller.
    pthread_mutex_unlock(&lock);
}

// Touch overlay button and trigger presses, called from FNVGameplayTouchView.
void fnv_pad_button(uint16_t mask, int down) {
    pthread_mutex_lock(&lock);
    uint16_t next = down ? (uint16_t)(buttons | mask) : (uint16_t)(buttons & ~mask);
    if (down) unsampled_buttons|=(uint16_t)(mask&~buttons);
    else unsampled_buttons&=(uint16_t)~mask;
    // Explicit cancellation or a fresh press supersedes an old pending tap.
    uint16_t cancelled=pending_taps&mask;
    pending_taps&=(uint16_t)~mask;
    if (next != buttons || cancelled) { buttons = next; packet++; }
    pthread_mutex_unlock(&lock);
}
void fnv_pad_finish_button(uint16_t mask) {
    pthread_mutex_lock(&lock);
    uint16_t pulse=(uint16_t)(buttons&unsampled_buttons&mask);
    if(pulse){
        uint64_t expires=now_ns()+TAP_BUFFER_NS;
        for(unsigned i=0;i<16;i++)if(pulse&(1u<<i))tap_expires[i]=expires;
        pending_taps|=pulse;
    }
    unsampled_buttons&=(uint16_t)~mask;
    uint16_t next=(uint16_t)(buttons&~mask);
    if(next!=buttons){buttons=next;++packet;}
    pthread_mutex_unlock(&lock);
}
void fnv_pad_cancel_taps(uint16_t mask) {
    pthread_mutex_lock(&lock);
    if(pending_taps&mask){pending_taps&=(uint16_t)~mask;++packet;}
    pthread_mutex_unlock(&lock);
}

void fnv_pad_trigger(int right, int down) {
    pthread_mutex_lock(&lock);
    unsigned i = !!right;
    uint8_t next = down ? 255 : 0;
    if (triggers[i] != next) { triggers[i] = next; packet++; }
    pthread_mutex_unlock(&lock);
}
