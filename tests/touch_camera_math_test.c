#include "FNVTouchMath.h"
#include <assert.h>
#include <stdio.h>
#define NEAR(a,b) (fabs((a)-(b))<1e-6)
int main(void) {
    FNVMove m=FNVMoveWithDeadZone(3,0,62,.08);assert(m.x==0&&m.y==0);
    m=FNVMoveWithDeadZone(62,0,62,.08);assert(NEAR(m.x,1));
    m=FNVMoveWithDeadZone(31,0,62,0);assert(NEAR(m.x,.5));
    m=FNVMoveWithDeadZone(100,-100,62,.08);assert(NEAR(hypot(m.x,m.y),1)&&m.y>0);
    m=FNVMoveWithDeadZone(0,0,0,.08);assert(m.x==0&&m.y==0);
    FNVSwipe s={0};FNVSwipeBegin(&s,100,100,1);
    FNVSwipeUpdate(&s,104,100,1+1.0/60);
    m=FNVSwipeSample(&s,1+1.0/60);assert(NEAR(m.x,.5)&&m.y==0);
    FNVSwipe t={0};FNVSwipeBegin(&t,100,100,1);
    FNVSwipeUpdate(&t,102,100,1+1.0/120);
    assert(NEAR(FNVSwipeSample(&t,1+1.0/120).x,m.x));
    assert(FNVSwipeSample(&s,1+1.0/60+.05).x<m.x);
    assert(FNVSwipeSample(&s,1.2).x==0);
    FNVSwipeUpdate(&s,102,100,1.04);assert(FNVSwipeSample(&s,1.04).x<0);
    FNVSwipeUpdate(&s,150,150,2);assert(FNVSwipeSample(&s,2).x==0);
    s=(FNVSwipe){0};assert(FNVSwipeSample(&s,2).x==0);
    puts("PASS: radial dead zone, swipe speed, event-rate normalization, decay and reset");
}
