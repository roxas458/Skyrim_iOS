#include "ios_audio.h"
#include <stdatomic.h>
static _Atomic unsigned blocked;
static _Atomic uint32_t generation = 1;
int ios_audio_is_suspended(void) {
    return atomic_load_explicit(&blocked,memory_order_acquire)!=0;
}
uint32_t ios_audio_generation(void) {
    return atomic_load_explicit(&generation,memory_order_acquire);
}
void ios_audio_set_blocked(unsigned reason,int value) {
    unsigned old = value ? atomic_fetch_or_explicit(&blocked,reason,memory_order_acq_rel)
                         : atomic_fetch_and_explicit(&blocked,~reason,memory_order_acq_rel);
    if ((old & reason) != (value ? reason : 0u))
        atomic_fetch_add_explicit(&generation,1,memory_order_release);
}
void ios_audio_route_changed(void) {
    atomic_fetch_add_explicit(&generation,1,memory_order_release);
}
