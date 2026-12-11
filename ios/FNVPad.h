#pragma once
#include <stdint.h>

typedef struct {
    uint32_t packet;
    uint16_t buttons;
    uint8_t left_trigger, right_trigger;
    int16_t lx, ly, rx, ry;
} FNVPadState;

// --- On-screen touch controls -------------------------------------------------
void fnv_move(float right, float forward);
void fnv_pad_state(int16_t *x, int16_t *y, uint32_t *packet);
void fnv_use_analog(int enabled);
void fnv_pad_button(uint16_t mask, int down);
// Normal release may preserve a completed, not-yet-polled digital tap once.
// Cancelled touches must use fnv_pad_button(mask,0) instead.
void fnv_pad_finish_button(uint16_t mask);
void fnv_pad_cancel_taps(uint16_t mask);
void fnv_pad_trigger(int right, int down);
// Camera look as right-stick deflection. Skyrim ignores mouse movement while
// bGamepadEnable is set, so the look region drives the stick instead.
void fnv_pad_look(float x, float y);

// --- Physical controller (GameController framework) --------------------------
void fnv_pad_physical_state(const FNVPadState *state, int connected);
int fnv_pad_connected(void);

// --- Shared ------------------------------------------------------------------
int fnv_analog_enabled(void);
void fnv_pad_snapshot(FNVPadState *state);
void fnv_pad_reset(void); // clear touch overlay state; preserve independent physical input
