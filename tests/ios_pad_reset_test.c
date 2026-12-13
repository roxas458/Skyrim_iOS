#include "FNVPad.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <time.h>
void input_key(int dik,int down){(void)dik;(void)down;}

static void check_mixed_input(void) {
    FNVPadState pad = {.buttons = 0x2000, .right_trigger = 73, .lx = 14000, .ry = -8000};
    FNVPadState out;
    fnv_pad_physical_state(&pad, 1);
    fnv_move(-0.25f, 0.5f);
    fnv_pad_look(0.25f, 0.5f);
    fnv_pad_button(0x1000, 1);
    fnv_pad_snapshot(&out);
    // Never splice a perpendicular touch axis into a physical stick.
    assert(out.lx == 14000 && out.ly == 0 && out.rx == 0 && out.ry == -8000);
    assert(out.buttons == 0x3000 && out.right_trigger == 73);
    pad.lx = 450;
    pad.ly = -300;
    fnv_pad_physical_state(&pad, 1);
    fnv_pad_snapshot(&out);
    assert(out.lx == -8192 && out.ly == 16384 && out.rx == 0 && out.ry == -8000);
    uint32_t seq = out.packet;
    pad.lx = -500;
    ++pad.packet;
    fnv_pad_physical_state(&pad, 1);
    fnv_pad_snapshot(&out);
    assert(out.packet == seq);
    pad.lx = 900;
    pad.ly = 900;
    pad.ry = 0;
    fnv_pad_physical_state(&pad, 1);
    fnv_pad_snapshot(&out);
    assert(out.lx == 900 && out.ly == 900 && out.rx == 8192 && out.ry == -16384);
    pad.lx = pad.ly = INT16_MIN; // sum of squares is outside the signed 32-bit range
    fnv_pad_physical_state(&pad, 1);
    fnv_pad_snapshot(&out);
    assert(out.lx == INT16_MIN && out.ly == INT16_MIN);
    fnv_pad_physical_state(NULL, 0);
    fnv_pad_snapshot(&out);
    assert(out.lx == -8192 && out.ly == 16384 && out.buttons == 0x1000 && !out.right_trigger);
    seq = out.packet;
    fnv_pad_physical_state(NULL, 0);
    fnv_pad_snapshot(&out);
    assert(seq == out.packet && !fnv_pad_connected());
    fnv_pad_reset();
    fnv_move(NAN, INFINITY);
    fnv_pad_look(-INFINITY, NAN);
    fnv_pad_snapshot(&out);
    assert(!out.lx && !out.ly && !out.rx && !out.ry);
    puts("PASS: independent stick ownership, neutral drift, disconnect and nonfinite axes");
}

int main(void) {
    fnv_use_analog(1);
    check_mixed_input();
    FNVPadState physical={.buttons=0x2000,.lx=1234,.rx=4321};
    fnv_pad_physical_state(&physical,1);
    fnv_move(.5f,.5f);fnv_pad_look(.5f,.5f);
    fnv_pad_button(0x1000,1);fnv_pad_trigger(1,1);
    FNVPadState state;fnv_pad_snapshot(&state);
    assert(state.buttons==0x3000&&state.right_trigger==255&&state.rx==4321);
    fnv_pad_reset();fnv_pad_snapshot(&state);
    assert(state.buttons==0x2000&&state.right_trigger==0&&state.lx==1234&&state.rx==4321&&state.ry==0&&state.ly==0);
    fnv_pad_physical_state(NULL,0);fnv_pad_snapshot(&state);
    assert(!state.buttons&&!state.lx&&!state.ly&&!state.rx&&!state.ry);
    // A rapid completed interaction must survive until the next guest poll.
    fnv_pad_button(0x1000,1);fnv_pad_finish_button(0x1000);
    fnv_pad_snapshot(&state);assert(state.buttons==0x1000);
    uint32_t seq=state.packet;
    fnv_pad_snapshot(&state);assert(!state.buttons&&state.packet!=seq);
    // A press that the game already saw needs no replay.
    fnv_pad_button(0x8000,1);fnv_pad_snapshot(&state);assert(state.buttons==0x8000);
    fnv_pad_finish_button(0x8000);fnv_pad_snapshot(&state);assert(!state.buttons);
    // Cancellation, reset, and weapon-context changes discard delayed taps.
    fnv_pad_button(0x1000,1);fnv_pad_button(0x1000,0);
    fnv_pad_snapshot(&state);assert(!state.buttons);
    fnv_pad_button(0x1000,1);fnv_pad_finish_button(0x1000);fnv_pad_cancel_taps(0x1000);
    fnv_pad_snapshot(&state);assert(!state.buttons);
    fnv_pad_button(0x2000,1);fnv_pad_finish_button(0x2000);fnv_pad_reset();
    fnv_pad_snapshot(&state);assert(!state.buttons);
    // Two different short digital actions may be delivered together.
    fnv_pad_button(0x1000,1);fnv_pad_finish_button(0x1000);
    fnv_pad_button(0x8000,1);fnv_pad_finish_button(0x8000);
    fnv_pad_snapshot(&state);assert(state.buttons==0x9000);
    fnv_pad_snapshot(&state);assert(!state.buttons);
    // Triggers retain immediate release semantics.
    fnv_pad_trigger(1,1);fnv_pad_trigger(1,0);fnv_pad_snapshot(&state);assert(!state.right_trigger);
    fnv_pad_button(0x2000,1);fnv_pad_finish_button(0x2000);
    struct timespec delay={.tv_sec=0,.tv_nsec=150000000};
    while(nanosleep(&delay,&delay)!=0){}
    fnv_pad_snapshot(&state);assert(!state.buttons);
    fnv_pad_look(0.7f,0.2f); fnv_pad_snapshot(&state);
    assert(state.rx && state.ry); seq=state.packet;
    delay=(struct timespec){.tv_nsec=180000000};
    while(nanosleep(&delay,&delay)!=0){}
    fnv_pad_snapshot(&state);
    assert(!state.rx && !state.ry && seq!=state.packet);
    seq=state.packet; fnv_pad_snapshot(&state); assert(seq==state.packet);
    puts("PASS: stale camera release changes the XInput packet once");
    puts("PASS: touch reset, physical input, bounded digital tap delivery and cancellation");
}
