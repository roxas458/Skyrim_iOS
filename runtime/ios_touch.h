#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
enum { IOS_TOUCH_MOVE=1, IOS_TOUCH_LOOK, IOS_TOUCH_BUTTON, IOS_TOUCH_LT, IOS_TOUCH_RT };
typedef struct { uint16_t buttons; int16_t lx,ly,rx,ry; uint8_t lt,rt; } IOSTouchState;
typedef struct { uint64_t id; int role; uint16_t button; float x,y,ox,oy; } IOSTouchFinger;
typedef struct { IOSTouchFinger fingers[10]; float radius, sensitivity; } IOSTouchModel;
void ios_touch_init(IOSTouchModel *m,float radius,float sensitivity);
int ios_touch_begin(IOSTouchModel *m,uint64_t id,int role,uint16_t button,float x,float y,float ox,float oy);
void ios_touch_move(IOSTouchModel *m,uint64_t id,float x,float y);
void ios_touch_end(IOSTouchModel *m,uint64_t id);
void ios_touch_reset(IOSTouchModel *m);
IOSTouchState ios_touch_state(const IOSTouchModel *m);
void ios_touch_axes(float x,float y,float deadzone,int16_t *ax,int16_t *ay);
#ifdef __cplusplus
}
#endif
