#pragma once
#include <stdint.h>
/* Audio session state is shared by the UIKit lifecycle and guest mixers.
 * The lifecycle owner must initialize this before entering the game. */
int ios_audio_is_suspended(void);
uint32_t ios_audio_generation(void);
void ios_audio_set_blocked(unsigned reason, int blocked);
void ios_audio_route_changed(void);
enum { IOS_AUDIO_BACKGROUND=1u, IOS_AUDIO_INTERRUPTION=2u, IOS_AUDIO_RESET=4u };
