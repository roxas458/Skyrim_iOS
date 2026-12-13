#include "frame_pacing_policy.h"
#include <assert.h>
#include <stdio.h>
#define SEC 1000000000ull
int main(void) {
    SkyrimThermalPacing s={0};
    assert(skyrim_thermal_target(&s,SEC,0,0)==60);
    assert(skyrim_thermal_target(&s,2*SEC,1,0)==60);
    assert(skyrim_thermal_target(&s,3*SEC,2,0)==30);
    assert(skyrim_thermal_target(&s,4*SEC,3,0)==30);
    assert(skyrim_thermal_target(&s,5*SEC,0,1)==30);
    for (unsigned i=6;i<26;i++) {
        assert(skyrim_thermal_target(&s,i*SEC,0,0)==30);
        assert(skyrim_frame_target(30,s.target,0)==30);
        assert(skyrim_frame_target(60,s.target,0)==30);
    }
    assert(skyrim_thermal_target(&s,26*SEC,0,0)==60);
    assert(skyrim_frame_target(30,s.target,0)==30);
    assert(skyrim_frame_target(60,s.target,0)==60);
    assert(skyrim_frame_target(120,s.target,0)==60);
    assert(skyrim_frame_target(30,30,1)==0);
    assert(skyrim_frame_target(60,60,1)==0);
    assert(!skyrim_frame_needs_duration(0,120));
    assert(!skyrim_frame_needs_duration(60,60));
    assert(skyrim_frame_needs_duration(30,60));
    assert(skyrim_frame_needs_duration(30,120));
    assert(skyrim_frame_needs_duration(60,120));
    assert(skyrim_thermal_target(&s,27*SEC,2,0)==30);
    assert(skyrim_thermal_target(&s,28*SEC,0,0)==30);
    assert(skyrim_thermal_target(&s,100*SEC,0,0)==30);
    assert(skyrim_thermal_target(&s,99*SEC,0,0)==30);
    for(unsigned i=100;i<119;i++) assert(skyrim_thermal_target(&s,i*SEC,0,0)==30);
    assert(skyrim_thermal_target(&s,119*SEC,0,0)==60);
    assert(skyrim_thermal_target(&s,120*SEC,0,1)==30);
    assert(skyrim_thermal_target(&s,121*SEC,0,0)==30);
    assert(skyrim_thermal_target(&s,122*SEC,1,0)==30);
    assert(skyrim_thermal_target(&s,123*SEC,0,0)==30);
    assert(skyrim_frame_delay(0,SEC,60)==0);
    assert(skyrim_frame_delay(SEC,SEC+10000000,60)==6666667);
    assert(skyrim_frame_delay(SEC,SEC+40000000,60)==0);
    assert(skyrim_frame_delay(SEC,SEC-1,60)==0);
    assert(skyrim_frame_delay(SEC,SEC,0)==0);
    assert(skyrim_frame_delay(SEC,SEC+10000000,30)==23333334);
    puts("PASS: FPS cap, 60/120 Hz scheduling, thermal hysteresis, suspend recovery and frame deadlines");
    return 0;
}
