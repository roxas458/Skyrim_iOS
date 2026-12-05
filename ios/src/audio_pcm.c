#include "audio_pcm.h"
#include <math.h>
void ios_audio_tone(float *stereo,size_t frames,unsigned rate) {
    if (!stereo || !rate) return;
    size_t fade=rate/100;
    for(size_t i=0;i<frames;++i) {
        size_t tail=frames-1-i;
        float gain=1.0f;
        if(fade && i<fade) gain=(float)i/(float)fade;
        if(fade && tail<fade && (float)tail/(float)fade<gain) gain=(float)tail/(float)fade;
        float v=0.08f*gain*sinf(6.28318530718f*440.0f*(float)i/(float)rate);
        stereo[2*i]=stereo[2*i+1]=v;
    }
}
