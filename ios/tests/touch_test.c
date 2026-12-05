#include "ios_touch.h"
#include <assert.h>
#include <stdio.h>
int main(void){
 IOSTouchModel m;ios_touch_init(&m,50,1);
 assert(ios_touch_begin(&m,1,IOS_TOUCH_MOVE,0,50,0,0,0));
 assert(ios_touch_begin(&m,2,IOS_TOUCH_LOOK,0,0,0,0,0));
 assert(ios_touch_begin(&m,3,IOS_TOUCH_BUTTON,0x1000,0,0,0,0));
 assert(ios_touch_begin(&m,4,IOS_TOUCH_RT,0,0,0,0,0));
 assert(!ios_touch_begin(&m,5,IOS_TOUCH_MOVE,0,0,0,0,0));
 ios_touch_move(&m,2,0,-50);
 IOSTouchState s=ios_touch_state(&m);
 assert(s.lx==32767&&s.ry==32767&&s.buttons==0x1000&&s.rt==255);
 ios_touch_end(&m,3);s=ios_touch_state(&m);assert(!s.buttons&&s.lx==32767);
 ios_touch_reset(&m);s=ios_touch_state(&m);assert(!s.lx&&!s.ry&&!s.rt);
 int16_t x,y;ios_touch_axes(.01f,.01f,.12f,&x,&y);assert(!x&&!y);
 puts("touch model tests passed");
}
