#pragma once
#include <stddef.h>
/* Generate an original, short, quiet stereo diagnostic tone, not game audio. */
void ios_audio_tone(float *stereo, size_t frames, unsigned rate);
