#include "FNVPad.h"
#include <assert.h>
#include <stdio.h>
#include <time.h>
void input_key(int dik,int down){(void)dik;(void)down;}
int main(void) {
    fnv_use_analog(1);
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
