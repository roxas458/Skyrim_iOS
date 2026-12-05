#include "ios_audio.h"
#include "audio_pcm.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
int main(void) {
    assert(!ios_audio_is_suspended());
    uint32_t gen=ios_audio_generation();
    ios_audio_set_blocked(IOS_AUDIO_BACKGROUND,1);
    ios_audio_set_blocked(IOS_AUDIO_INTERRUPTION,1);
    assert(ios_audio_is_suspended() && ios_audio_generation()!=gen);
    ios_audio_set_blocked(IOS_AUDIO_BACKGROUND,0);
    assert(ios_audio_is_suspended());
    ios_audio_set_blocked(IOS_AUDIO_INTERRUPTION,0);
    assert(!ios_audio_is_suspended());
    gen=ios_audio_generation();
    ios_audio_route_changed();
    assert(ios_audio_generation()!=gen);
    float samples[2048];
    ios_audio_tone(samples,1024,48000);
    assert(samples[0]==0 && samples[2046]==0);
    int nonzero=0;
    for(int i=0;i<1024;i++) {
        assert(isfinite(samples[2*i]) && fabsf(samples[2*i])<=0.08001f);
        assert(samples[2*i]==samples[2*i+1]);
        if(samples[2*i]!=0) nonzero=1;
    }
    assert(nonzero);
    puts("audio state and PCM tests passed");
}
