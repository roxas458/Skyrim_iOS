#include "FNVPad.h"
#include <assert.h>
#include <stdio.h>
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
    puts("PASS: touch reset clears camera and preserves independent physical input");
}
