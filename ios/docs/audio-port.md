# Audio migration — 0.5.0

Original pipeline: guest XAudio2 2.6/2.7 and DirectSound shims -> software
voice mixer / SDL2 queued or callback audio -> SDL CoreAudio -> iOS output.

The native diagnostic statically links the bundled SDL2 2.30.9 and plays a
short, generated 440 Hz tone only when Test audio is pressed. It validates
queue drain, not audible output or game content. No microphone permission,
background audio entitlement or game music is used. The SDL driver owns
AVAudioSession configuration; the diagnostic requests the ambient category.

The lifecycle observer tracks application inactivity, audio interruption,
media-services reset and route changes. XAudio2 iOS path clears queued data
and avoids advancing voices while suspended; on resume/route generation
change it reopens the device, with retry on failure. DirectSound callbacks
output silence while suspended; reopening DirectSound remains to be tested.
SDL handles its own CoreAudio interruptions. A 512 sample request is a
latency starting point, not measured hardware latency.

The XAudio2 and DirectSound shims are compile-only targets; they are not
yet connected to the diagnostic or a running game. Original mixer support
for PCM, ADPCM, channel matrices and voice routing is retained, not newly
validated. X3DAudio DLL, effects, compressed voice/music streams, actual
3D positional audio, guest callback synchronization and physical-device
route changes remain unverified. Do not claim gameplay audio works.

Host-only test checks lifecycle state transitions and finite, bounded PCM.
iOS device testing must confirm audible playback, interruption, route changes,
headphones, app suspend/resume and repeated tests without leaks.
