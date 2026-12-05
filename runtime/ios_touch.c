#include "ios_touch.h"
#include <math.h>
#include <string.h>
void ios_touch_axes(float x,float y,float deadzone,int16_t *ax,int16_t *ay) {
    *ax=*ay=0;
    if(!isfinite(x)||!isfinite(y)) return;
    if(deadzone<0||deadzone>=1) deadzone=0;
    float len=hypotf(x,y);
    if(len<=deadzone) return;
    float mag=(fminf(len,1)-deadzone)/(1-deadzone);
    *ax=(int16_t)lroundf(32767*x/len*mag);
    *ay=(int16_t)lroundf(-32767*y/len*mag);
}
void ios_touch_init(IOSTouchModel *m,float radius,float sensitivity) {
    memset(m,0,sizeof *m);
    m->radius=isfinite(radius)&&radius>0?radius:60;
    m->sensitivity=isfinite(sensitivity)&&sensitivity>0?sensitivity:1;
}
void ios_touch_reset(IOSTouchModel *m) { memset(m->fingers,0,sizeof m->fingers); }
int ios_touch_begin(IOSTouchModel *m,uint64_t id,int role,uint16_t button,float x,float y,float ox,float oy) {
    if(role<IOS_TOUCH_MOVE||role>IOS_TOUCH_RT) return 0;
    int slot=-1;
    for(int i=0;i<10;i++) {
        IOSTouchFinger *f=&m->fingers[i];
        if(f->role&&f->id==id) return 0;
        if((role==IOS_TOUCH_MOVE||role==IOS_TOUCH_LOOK)&&f->role==role) return 0;
        if(!f->role&&slot<0) slot=i;
    }
    if(slot<0) return 0;
    m->fingers[slot]=(IOSTouchFinger){id,role,button,x,y,ox,oy};
    return 1;
}
void ios_touch_move(IOSTouchModel *m,uint64_t id,float x,float y) {
    for(int i=0;i<10;i++) if(m->fingers[i].role&&m->fingers[i].id==id) {
        m->fingers[i].x=x;m->fingers[i].y=y;return;
    }
}
void ios_touch_end(IOSTouchModel *m,uint64_t id) {
    for(int i=0;i<10;i++) if(m->fingers[i].role&&m->fingers[i].id==id) {
        m->fingers[i].role=0;return;
    }
}
IOSTouchState ios_touch_state(const IOSTouchModel *m) {
    IOSTouchState s={0};
    for(int i=0;i<10;i++) {
        const IOSTouchFinger *f=&m->fingers[i];
        float x=(f->x-f->ox)/m->radius,y=(f->y-f->oy)/m->radius;
        switch(f->role) {
        case IOS_TOUCH_MOVE: ios_touch_axes(x,y,.12f,&s.lx,&s.ly);break;
        case IOS_TOUCH_LOOK: ios_touch_axes(x*m->sensitivity,y*m->sensitivity,.05f,&s.rx,&s.ry);break;
        case IOS_TOUCH_BUTTON: s.buttons|=f->button;break;
        case IOS_TOUCH_LT: s.lt=255;break;
        case IOS_TOUCH_RT: s.rt=255;break;
        default:break;
        }
    }
    return s;
}
