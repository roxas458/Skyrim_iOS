// fnv_load_screen() in host/input.c as the overlay calls it: the menu count read out of a fake guest
// image, frames presented through input_frame_draws() the way d3d9_metal.m does, and the real clock.
// tests/world_state_test.c replays the rule itself; this is the plumbing around it, whose failure
// would not show there -- a frame counter that never moves would hold every menu for the longest
// hold (15 s) and every replay of the rule would still pass.
//
//   default   the hold on: a menu opened over a world is let go of within a fraction of a second, a
//             loading screen is held through its stale first frame, its hitch and its end, and the
//             log says so
//   off       FNV_LOAD_HOLD_FRAMES=0: the same loading screen is never held and the log says nothing
//             (the A/B for a device run: the behaviour before the hold existed)
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "input.h"

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

// ---- the host side -------------------------------------------------------------------------
uint8_t *MEM;
uint32_t host_image_base;
void fnv_pad_button(uint16_t mask, int down) { (void)mask; (void)down; }
void fnv_pad_trigger(int right, int down) { (void)right; (void)down; }
void fnv_pad_look(float x, float y) { (void)x; (void)y; }
void fnv_move(float right, float forward) { (void)right; (void)forward; }
void gheap_report(void) {}

#define IMAGE_BASE 0x400000u
#define MENU_COUNT 0x01b3e428u           // fnv_menu_depth()'s dword
#define WORLD_FLAG 0x012de6b4u           // the game's own flag, left at 0: it is the draw count that makes the world here

static void set_depth(uint32_t v) { memcpy(MEM + MENU_COUNT, &v, 4); }
static void set_world_flag(uint32_t v) { memcpy(MEM + WORLD_FLAG, &v, 4); }

static uint64_t now_ms(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u; }

// The overlay's tick, and the game's frames, at 60 Hz for `ms`: every pass the guest presents one
// frame of `draws` (none when draws is -1: a hitch), then the overlay reads. Returns the answer of
// the last tick; *first and *last are the answers' extremes over the phase, *released_at the ms into
// the phase of the first tick that answered 0 after a 1.
static int phase(int draws, int ms, int *lo, int *hi, int *released_at) {
    uint64_t t0 = now_ms(); int r = -2, seen_hold = 0;
    *lo = 9; *hi = -9; *released_at = -1;
    while (now_ms() - t0 < (uint64_t)ms) {
        usleep(16000);
        if (draws >= 0) input_frame_draws((uint64_t)draws);
        int depth = fnv_menu_depth(), world = fnv_world_loaded();
        r = fnv_load_screen(depth, world);
        if (r < *lo) *lo = r;
        if (r > *hi) *hi = r;
        if (r == 1) seen_hold = 1;
        if (r == 0 && seen_hold && *released_at < 0) *released_at = (int)(now_ms() - t0);
    }
    return r;
}

int main(int argc, char **argv) {
    int off = argc > 1 && !strcmp(argv[1], "off");
    int modded = argc > 1 && !strcmp(argv[1], "modded");
    MEM = calloc(1, 0x02000000u);
    host_image_base = IMAGE_BASE;
    input_publish_image(host_image_base, 0x02000000u - host_image_base);
    int lo, hi, rel, r;

    if (modded) {
        set_world_flag(25u);
        set_depth(1);
        r = phase(2, 300, &lo, &hi, &rel);
        CHECK(fnv_world_loaded() == 0, "modded main menu: expected world == 0, got %d", fnv_world_loaded());

        set_depth(0);
        r = phase(850, 500, &lo, &hi, &rel);
        CHECK(fnv_world_loaded() == 1, "modded world: expected world == 1 after 0.5 s of 850 draws, got %d", fnv_world_loaded());
        CHECK(hi == 0 && lo == 0, "modded play with nothing open: held (%d..%d)", lo, hi);

        set_depth(1);
        r = phase(850, 1200, &lo, &hi, &rel);
        CHECK(fnv_world_loaded() == 1, "modded menu over world: world dropped");
        CHECK(hi == 1, "modded menu opening was not held for even a tick");
        CHECK(r == 0 && rel >= 60 && rel < 700, "modded menu over world released in %d ms (last %d)", rel, r);

        set_depth(0);
        r = phase(850, 300, &lo, &hi, &rel);
        CHECK(fnv_world_loaded() == 1, "modded menu close: world dropped");
        CHECK(hi == 0, "modded menu closing over world held");

        if (failures) { printf("%d check(s) failed\n", failures); return 1; }
        puts("PASS: non-binary world flag (25) falls back to draw-count inference and tracks menu open/close");
        return 0;
    }

    // A world, drawn for long enough to be one, with nothing holding input: nothing held.
    set_depth(0);
    r = phase(850, 500, &lo, &hi, &rel);
    CHECK(fnv_world_loaded() == 1, "the world was not taken as up after 0.5 s of 850 draws");
    CHECK(hi == 0 && lo == 0, "play with nothing open: held (%d..%d)", lo, hi);

    // A menu opens over it, and the world is still drawn: held for a moment and then believed.
    set_depth(1);
    r = phase(850, 1200, &lo, &hi, &rel);
    if (off) CHECK(hi == 0, "a menu opening, hold off: held");
    else {
        CHECK(hi == 1, "a menu opening was not held for even a tick");
        CHECK(r == 0 && rel >= 60 && rel < 700, "a menu over a world was let go of %d ms in (last answer %d), expected between 60 and 700: is the frame counter moving?", rel, r);
    }
    set_depth(0);
    r = phase(850, 300, &lo, &hi, &rel);
    CHECK(hi == 0, "a menu closing over a world held");

    // A load: the count rises with the world's own frame still the last one presented, then the
    // loading screen, then a hitch with the count already 0, then the world.
    set_depth(1);
    r = phase(850, 40, &lo, &hi, &rel);                  // the stale frame
    r = phase(36, 900, &lo, &hi, &rel);                  // the loading screen
    if (off) CHECK(hi == 0, "a loading screen, hold off: held");
    else CHECK(lo == 1 && hi == 1, "a loading screen was not held throughout (%d..%d)", lo, hi);
    set_depth(0);
    r = phase(-1, 200, &lo, &hi, &rel);                  // the last hitch: no frame presented, the count at 0
    if (off) CHECK(hi == 0, "the last hitch, hold off: held");
    else CHECK(lo == 1 && hi == 1, "the end of the load, with no world drawn yet, was not held (%d..%d)", lo, hi);
    r = phase(2000, 1200, &lo, &hi, &rel);               // the world is back
    if (!off) CHECK(r == 0 && rel >= 60 && rel < 700, "the hold let go %d ms after the world was back (last answer %d), expected between 60 and 700", rel, r);
    CHECK(r == 0, "still held 1.2 s after the world was back");

    // Unreadable readings are passed up.
    CHECK(fnv_load_screen(-1, 1) == -1 && fnv_load_screen(1, -1) == -1, "unreadable readings were not passed up");

    if (failures) { printf("%d check(s) failed\n", failures); return 1; }
    puts(off ? "PASS: with FNV_LOAD_HOLD_FRAMES=0 nothing is held, as before the hold existed"
             : "PASS: a menu over a world is let go of within 0.7 s; a load is held from its stale first frame through its hitch to the world's return, and let go of after it");
    return 0;
}
