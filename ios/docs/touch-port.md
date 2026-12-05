# Touch migration — 0.6.0
Native UIKit diagnostic: ten tracked contacts, analog movement, relative-origin
right-stick drag, ABXY, shoulders, triggers, D-pad, Back and Menu. A shared
portable axis helper applies a radial dead zone and XInput range. The lab
shows input values and reads an extended GameController profile; no game
actions are executed. Size, opacity and sensitivity preferences are saved
for the diagnostic, not yet applied to the original game overlay.
The SDL touch overlay now defaults on for iOS, ignores synthetic mouse
events, supports a right-side drag as a right analog stick and clears
touches on background events. Input shim locks virtual updates and state
reads; this is not a complete concurrency audit. The original D3D9 overlay
is not compiled until DXVK is ported. Game-specific bindings, trigger
buttons in the original overlay, safe area mapping, camera feel, gameplay
menus, controller disconnect and suspend/resume need device validation.
The C model test covers multiple simultaneous inputs and cancellation.
