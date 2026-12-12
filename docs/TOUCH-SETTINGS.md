# Settings screen and layout editor

> **Note:** Pre-launch and restart-required graphics settings (`Game graphics`, `Detail`, and `Render scale`) have since moved into the launcher's **Graphics Settings** screen (`FNVSettingsModeLauncher`, see [IOS-LAUNCHER.md](IOS-LAUNCHER.md)). The in-game **Settings** button now opens `FNVSettingsModeInGame` with live-only controls (`Upscaler`, `Anti-aliasing`, `On-screen controls`, `Edit Control Layout…`).

Code: `ios/FNVSettings.*` (model), `ios/FNVSettingsViewController.*` (screen),
`ios/FNVGameGraphics.*` (the game's own graphics settings in `SkyrimPrefs.ini`: which preset the
file is, merging into it, the backup), `ios/FNVLayoutStore.*` (override layer and the shared
placement resolver), `ios/FNVLayoutEditorController.*` (editor), `ios/FNVSettingsCoordinator.m`
(the button, the glue). Tests: `tests/ios_layout_test.py`.

## Opening it

A **Settings** button, top right, appears only while the game is in a menu or on the main
menu (the overlay's own game-driven state, `-isMenuOpen`). It is never on screen in play, so
it cannot be hit in a fight. Press Menu in play to open the Tween menu and it is there. It
stays available when the on-screen controls are set to Never.

Not a gesture: more fingers collide with a real fight (stick, camera, attack and block are
four contacts already), and a gesture cannot be found by someone who has not read this. The
overlay has no gestures at all; the one it had, three fingers for the keyboard, is gone.

## What takes effect when

| setting | when | why |
|---|---|---|
| upscaler, anti-aliasing | immediately | `d3d_backend_present_impl` reads both every frame |
| render scale | next launch | the guest creates its D3D9 device once, at the size Skyrim reads from `iSize W`/`iSize H` in `SkyrimPrefs.ini`. `FNVSettingsConfigureDisplay` writes those before the guest starts |
| quality preset, texture detail, anisotropy, shadow resolution and distance, draw distance, trees, grass, water reflections | next launch | everything the game itself reads out of `SkyrimPrefs.ini` it reads once, when it starts. The screen writes the file at once; the control shows what the file now says and an orange note says what the running game started with |
| control size, opacity, camera sensitivity, stick radius, visibility | immediately | properties on the overlay |

A new install's starting settings (the Low preset and texture detail Half, below) are the exception to "next
launch": they are written before the guest starts, so the first launch already runs with them and nothing is
shown as waiting for a restart.

At 100% render scale the picture is already output-sized, the renderer skips the upscaler,
and the upscaler setting does nothing; the screen says so.

Before this work the iOS app never wrote `iSize W/H` (the macOS launcher does), so the 65%
it configured reached the output size but not the guest's own resolution. The first launch
after this change rewrites those two keys; a one-time backup is kept beside the file as
`SkyrimPrefs.ini.before-ios-settings`.

## Game graphics: the part of the Windows launcher we did not have

Skyrim has no graphics menu of its own. On Windows the launcher writes the values of `low.ini`,
`medium.ini`, `high.ini` or `VeryHigh.ini` into `SkyrimPrefs.ini`; here nothing did, so the player
could change no graphics setting at all (WORK-PLAN item 3). `ios/FNVGameGraphics.*` is that part of
the launcher, and the screen is its face. Source of the behaviour below: the four preset files
themselves, `macos/FNVApp.m` (the launcher this was brought over from), and the Mac's own
`SkyrimPrefs.ini`. The iPad's file was not read for the first pass; it was read on 2 December (WORK-PLAN
item 3), and the second pass (WORK-PLAN item 9) is what using the screen on the device decided: a preset
does not touch texture detail, and a new install starts at Low.

### The screen

*Game graphics* opens with the **quality preset**: Low, Medium, High, Very High, and under it the
sentence this feature exists for, which says which preset the file is or **Custom**, and what
about it is custom. *Detail* has the settings the preset is made of that a player can reason
about: **texture detail** (`iTexMipMapSkip`: full, half, quarter; no preset changes it, below), **anisotropic filtering**,
**shadow resolution**, **shadow distance**, and four rows that take their value from a preset's
own grouping, so no new scale is invented: **draw distance** (the `[LOD]` fade multipliers, the
`[TerrainManager]` block distances, mesh LOD fade), **trees** (`fTreeLoadDistance`,
`fTreesMidLODSwitchDist`), **grass** (`[Grass]`) and **water reflections** (`[Water]`). Each of
those four reads Low / Medium / High / Very High, or Custom with nothing selected when its keys match
none of them. *Rendering* keeps render scale, upscaler and anti-aliasing, where they were.

What is deliberately not on it: decal counts, specular and light fade, actor shadow counts, shadow
bias and mask, radial blur, HDR, `iTexMipMapMinimum`. They are not things a player can judge from a
menu opened in the middle of a game, and they still travel with a preset and count towards "which
preset" (below); they just have no control of their own. The macOS launcher's other popups
(display mode, FOV, mouse acceleration) are not graphics presets and stay out of this item.

Render scale is still adjustable and visible, but no longer presented as the lever it was: its
note says that lowering it costs sharpness and now buys little speed, because on the iPad the
game's own processing takes about as long per frame as the drawing does (GPU median 18.8-23.3 ms
against a main-thread CPU median of 20.6-25.1 ms, WORK-PLAN item 3, 30 November).

Everything in *Game graphics* and *Detail* is **next launch**. A change is written to the file at
once, and the screen then says both things: the control shows what the file holds, and an orange
note says "Restart the game to apply. It is running with X now." for as long as the running game
and the file disagree. Put a setting back and the note goes. A key that the *game* adds to the file
by itself while it runs is not counted as a change made here; only what this screen wrote is.
Sliders that write the file (shadow distance) commit when the finger lifts, so a drag is one
rewrite, not dozens.

### Which preset is in effect

The file is compared with each preset on **39 settings**: the 43 keys that all four preset files set, less
four that a preset neither writes nor judges (below). A preset is *in effect* when the file holds every
one of its 39. Numbers compare as numbers, so the player's `fShadowDistance=2500` equals the preset's
`2500.0000`; anything else compares case-insensitively; and a key the file **lacks** counts as different,
because the game then uses a built-in value we cannot see and a match cannot be claimed.

Otherwise it is **Custom**, and the sentence says how far from a preset it is. Close (eight differences or
fewer, about a fifth of the file) it names the preset and the differences, as the file spells them:
"Custom: none of the presets, but close to High. It differs in iMaxAnisotropy 4 (High: 8)." Far, it says so
and how many settings are missing from the file, because naming a nearest preset 24 of 39 settings away would
mislead. Measured on the real files, over the 39:

| file | against Low / Medium / High / Very High (differing or missing, of 39) | reads as |
|---|---|---|
| the shipped default `Skyrim/SkyrimPrefs.ini` | 35 / 24 / 37 / 39 | Custom, nowhere near |
| that file with `iTexMipMapSkip=1`, `iMaxAnisotropy=4` (the iPad's, as WORK-PLAN item 3 describes it; reconstructed) | 35 / 24 / 38 / 39 | Custom, nowhere near |
| this Mac's own file, after the launcher and the game have both written to it | 31 / 23 / 38 / 38 | Custom, nowhere near |
| any preset applied over any of them | 0 for that preset | that preset |
| a preset's own file, with texture detail at full, half or quarter | 0 for that preset | that preset |

The iPad's own file has since been read (WORK-PLAN item 3, 2 December): its nearest preset is Medium, 27 of
Medium's 43 keys away (15 differing, 12 absent). The screen counts 39 of those 43, so its figure is lower:
texture detail, one of the four it leaves out, is known to differ (Half against Medium's 0), and the other three
differ or are absent if that file spells them as the shipped default does, which puts the screen's count
for Medium between 23 and 26 of 39. That is Custom, and nowhere near, whichever it is. The file was not
kept, so this is derived rather than measured; the `game graphics at launch` line in `fnv.log` now names
the settings that keep a file from being a preset, and has the exact figure.

The comparison in WORK-PLAN item 3 listed five settings. It undercounts: the shipped default file lacks
15 of the 39 outright (`iShadowMapResolution`, `iActorShadowCountInt`/`Ext`, `fShadowBiasScale`,
`iShadowMaskQuarter`, `iRadialBlurLevel`, all four `[Water]` switches, `bDoHighDynamicRange`, four of the
five `[Decals]` keys), which is itself a reason it cannot be called a preset. And two of its rows are not the hand edits they
look like: `iBlurDeferredShadowMask=5`, `fShadowDistance=2500` and `bTreesReceiveShadows=0` are the
shipped default file's own values, and `bTreesReceiveShadows` is in none of the four preset files.
What a person chose by hand, going by the table, is `iTexMipMapSkip=1` and `iMaxAnisotropy=4`.

**Four of the preset's keys are not taken from it and not judged.** Three are anti-aliasing: `iMultiSample`,
`iWaterMultisamples`, `bFXAAEnabled`. Anti-aliasing is this app's own setting (Rendering). And the
D3D9 layer passes the game's multisample type straight to Metal: `d3d9.c` creates the backbuffer and
depth surface with it and `d3d9_metal.m` makes real `MTLTextureType2DMultisample` targets at the render
size. Medium's 4 or High's 8 would multiply the memory of the main target and its depth buffer on a
device that already runs near a memory ceiling. Very High's 16 is refused by `CheckDeviceMultiSampleType`
(it accepts up to 8), and what the game does after a refusal is not verified. The macOS launcher never
writes them either.

The fourth is **texture detail, `iTexMipMapSkip`, and it belongs to the player alone** (WORK-PLAN item 9, decided
on 2 December from using the screen on the device). Low says 1 (half size: every texture is loaded one size
smaller); Medium, High and Very High say 0. A preset that wrote it raised texture memory on a device that
has already peaked near 2 GB resident (the one crash on record, WORK-PLAN item 5, had the footprint at
2048 MiB), and skip 1 is the value that stopped the port's early out-of-memory crashes. That is the reason,
and it lives here and in the code comments and nowhere on the screen. So a preset writes its other
settings and leaves this one exactly as it stands, and "which preset" is a comparison over the rest:
**a file holding Low with texture detail at Half, Full or Quarter is Low**. Had it stayed in the comparison,
Low would read as Custom the moment the player chose Full, and every preset above Low would read as Custom for
as long as the player kept the very setting that protects the device.

What the screen then says about it. It is no longer part of a preset's identity, but it is still shown, and
three ways of showing it were open:

* *Judge it and list it as a difference.* The old behaviour. It is what made Low-with-Full-textures
  Custom; rejected.
* *Say nothing.* Then "holds the Low preset" sits over a file whose texture detail is not the one in `low.ini`, and
  a player who compares the two finds a disagreement the screen never mentioned.
* *Say once, plainly, that it is separate, and show the value where it is edited.* Taken. A recognised preset's
  sentence ends "Texture detail is not part of a preset; it is set under Detail." It does not repeat the value,
  because the Texture detail row directly below shows it and says what a restart would change, and a second
  copy of a number is a second place for it to go stale. That row's own note says presets leave it as the
  player set it and that a new install starts at Half. The word "exactly" is gone from that sentence: the
  comparison is over 39 of the 43 keys, and it was never exact about the anti-aliasing three either.

Texture detail is never in a "differs in ..." list and never in "Choosing X changes only that". Its restart
note belongs to its own row: the *preset* row says "Restart the game to apply. It is running with Low settings
now" only when a setting a preset is made of has changed since launch (`presetChangedSinceLaunch`), because that
sentence under a row that says Low, after nothing but a change of texture detail, would be about nothing.
And it is still in the log line (`preset Low; iTexMipMapSkip=1 ...`), next to the preset's name, because that
line is what is read when the screen is gone.

### Applying a preset: merged into the file, not copied over it

The four preset files are **fragments**: `[Display]`, `[LOD]`, `[TerrainManager]`, `[Grass]`,
`[Imagespace]`, `[Water]`, `[BlurShaderHDR]`, `[Decals]` and nothing else. No `[MAIN]`
(`bGamepadEnable`), no `[Controls]`, no `[AudioMenu]`, no `iSize W`/`iSize H`. Copied over
`SkyrimPrefs.ini` as "whole files", WORK-PLAN item 3's wording, a preset would reset the player's
controls, volumes and gamepad switch and the render size this app wrote, and would discard whatever
the player set by hand: the iPad's own mixture is the proof that such values exist. So a preset is
**merged**: its 39 settings are written over the player's file and every other line, comment, key the
game added and line ending is left exactly as it was. That is what `macos/FNVApp.m`'s
`applyIniSettings` does too.

Its preset *table* is another matter. The macOS launcher's mapping is its own, hand-tuned and
benchmarked, and does not match the shipped files:

| | macOS launcher | the shipped file |
|---|---|---|
| Low anisotropy / shadow distance / blur mask | 0 / 1500 / 2 | `low.ini`: 1 / 2000 / 0 |
| Medium anisotropy / texture skip | 4 / 1 | `medium.ini`: 1 / 0 |
| High blur mask | 5 | `high.ini`: 3 |
| Low grass fade distance | 2000 | `low.ini`: 0 |

This screen follows the shipped files, because "which preset is in effect" has to be something the
player can check against the files they have. Unifying the two tables is a separate decision.

Written with a preset, besides its 39 settings:

* **The three shadow-resolution keys move together.** The preset files set only
  `iShadowMapResolution`; the shipped default has `iShadowMapResolutionPrimary` 2048 / `Secondary` 1024
  and *no* `iShadowMapResolution`, and a file in that state crashed the Mac (SESSION-REPORT-2026-11-19,
  section 8: Metal "depthAttachmentPixelFormat ... is not depth renderable"). So every preset and every
  shadow-resolution change writes all three, Secondary half of Primary with a floor of 512, which is the
  macOS launcher's own pairing (512/512/512, 1024/1024/512, 2048/2048/1024, 4096/4096/2048). Which of the
  three the engine reads in which situation is not verified; making them agree is the safe reading. The
  first launch of a new install writes all three, as part of Low (below), so a fresh install is no longer in the
  state that crashed the Mac. Nothing adds the missing key to a file the starting settings do not run on,
  because that would change what an existing install renders, unasked; the iPad's file is not in that state (it
  has all three, WORK-PLAN item 3).
* **Texture detail is not written, whatever it holds.** The preset files state it (Low 1, the others 0), and an
  earlier pass wrote it and asked first when it would go down. It no longer writes it and has nothing to ask:
  after any preset the file's `iTexMipMapSkip` line is byte-identical, which the tests hold over every value the
  control offers, a value off the scale, spellings nobody would write (`  iTexMipMapSkip = 1  `, `01`, `0.0000`),
  a comment where the key would be, and no such key at all. Moving from one clean preset to another applies at
  once, with no dialog, because no hand-set value is lost; moving from Custom to any preset still asks, with the
  number of settings it would replace and the sentence "Texture detail stays as it is.", because that is where
  hand-set values are lost.

The confirmations and warnings in the settings files were each checked for whether this left them with nothing to
say. "Apply, keep my texture detail" and its paragraph about memory had nothing left and are gone, with the plan
object that carried the texture numbers (`FNVPresetPlan` is now `changesForPreset:`). The Custom-to-preset
confirmation, the group row's "your values match none of the presets; choosing one replaces them", the restart
notes and "Could not save" all still have a case that reaches them and are kept. One is nearly dead and is kept
on purpose: the confirmation's "A copy of your file as it is now is kept first". The first launch now makes that
copy, so the sentence can only be seen if the copy has been deleted or the first launch could not make it; it is
true when it is shown, and the alternative is a message that promises a copy that is not there.

### A new install starts at Low

The shipped `SkyrimPrefs.ini` is no preset: it lacks 15 of a preset's 39 settings outright and differs from each
in 24 to 39, so a player who never opened this screen met the port at whatever the game assumes for the keys
the file does not have (WORK-PLAN item 9). The first launch with no recorded graphics choice therefore gives the
file its starting point, **the Low preset and texture detail at its own default, Half**, in one merge
(`applyStartingSettingsOnce`, called from `FNVSettingsConfigureDisplay`), and records that it did. Low and the
default agree: `low.ini` says `iTexMipMapSkip=1`, which is Half, so a fresh install has nothing for the two to
fight over. This is the one place that writes texture detail without being asked, and the reason it is a
separate entry point from `applyPreset`. The rules, each with its reason:

* **Once.** The record is a small file beside the prefs file, `SkyrimPrefs.ini.ios-started-at-low`. It is a
  fact about that file, so it sits with it: it travels with the game folder, it can be seen in Files, and it can
  be deleted to have the step done again. Nothing the app does to its own settings can clear it, "Reset Settings
  to Defaults" included (which leaves the game graphics alone and says so). The tests hold both: a second launch
  changes nothing, and a launch after the player has chosen High and Full textures leaves them.
* **Never over a choice already made.** The install that had this screen before the record existed (the iPad,
  from the morning of 2 December) has no record and has a file the player has changed. The copy
  `SkyrimPrefs.ini.before-ios-graphics` is made before the first change from the screen and never replaced, so its
  presence is the evidence: where it exists the starting settings are not applied and the record is made. The
  same repairs a lost record. The device is expected to have that copy because the owner applied Low from the
  screen; that is inferred from what was reported, not read off the device.
* **The copy is the file as it was.** The starting settings go through the same merge as any other change, so
  the copy is taken before the first change and never replaced. On a first launch that is the first change of any
  kind, so the graphics are written *before* `iSize` is: `.before-ios-graphics` is then the file as it was seeded,
  and `.before-ios-settings` is that file with the starting settings already in it (still "from before `iSize`
  was written", as its name says). Done in the other order the copy would already have the render size changed.
* **Before the game starts, and before the launch state is taken**, so the starting settings are what the game is
  started with and the screen does not show them as waiting for a restart.
* **A failure records nothing and is tried again.** If the file cannot be written the next launch tries again, and
  so it does when the preset files are not next to the game. The copy is made before the write, so a write that
  fails after it leaves a copy of a file that did not change; that copy is removed, because at the next launch it
  would read as proof that the player had changed the file and the starting settings would never be given. If
  the process dies between the write and the record, the next launch finds the copy and records then, with the
  file as it was left, which is Low.
* **A hand-set texture detail on a file with no record and no copy is replaced by Half**, like everything else
  there. That file has never been changed from the screen, the shipped value (Full) is not a choice, and the
  copy holds whatever was there; but a Quarter set by hand in the INI before this screen existed would be
  replaced too. No install has been seen in that state.

### Where it is written, and why it cannot leave the file wrong

On the iPad, in the app container: the file is
`Documents/Skyrim/UserDocuments/My Games/Skyrim/SkyrimPrefs.ini` (seeded from `Skyrim/SkyrimPrefs.ini`
if missing, `ios/FNVApp.m`), the presets are `Documents/Skyrim/low.ini` ... `VeryHigh.ini`, found
case-insensitively. With `SKYRIM_ROOT` set (the Mac Catalyst build) the root is that. If the file is
not there the graphics rows are replaced by a sentence saying so; if a preset file is missing or has
no usable settings the preset and group rows are replaced by the name of the file and the rest of
*Detail* still works. Nothing is ever created from nothing.

The WORK-PLAN's loose end is a measurement script that edited the Mac's `SkyrimPrefs.ini` and left it
wrong because its restore-on-exit never ran. This write path has no restore step at all: no value is
ever written temporarily, so there is nothing to forget to undo. In particular:

* Each change is **one complete, valid file**, written atomically (a temporary file renamed over the
  original), so a kill part-way leaves the old file, not half of one; and then read back and compared.
  The screen re-reads the file after every attempt, so a write that failed shows as the control
  snapping back, with an alert, rather than as a setting that looks applied.
* It is **idempotent**: a value that already equals the edit (numerically) is not touched, an edit that
  changes nothing writes no byte and takes no backup, and applying the same preset twice is the same file.
* **Backups, kept beside the file and never overwritten:** `SkyrimPrefs.ini.before-ios-settings`, from
  before the app first wrote `iSize` (older: on a device that has run for weeks it predates the player's
  own edits), and `SkyrimPrefs.ini.before-ios-graphics`, from before the app **first** changed any
  graphics setting: the file the player had when they first tapped on an install that predates the starting
  settings, and on a new install the file as it was seeded (see above for why that is the order). If the
  second cannot be made, nothing is written. Only the first change is backed up: a hand edit made later, then a
  preset tap, is not recoverable; the confirmation says which of the two situations applies (the copy is
  about to be made, or the older one is kept as it is) rather than implying a fresh copy each time.
* Only the keys being changed are rewritten, keeping the key's own spelling and the line's own ending
  (CRLF in the files Skyrim ships), and the file is left ending in a newline. That last point is a
  fix for something seen on the Mac: the guest appends keys to this file without checking the last line
  has a terminator, and the Mac's file shows `bReflectSky=0iWaterReflectHeight=512` where two lines
  should be (the macOS launcher writes without a final newline, and the host's `WritePrivateProfileStringA`
  appends straight after it). Found, not fixed: neither `macos/FNVApp.m` nor the shim is part of this work.
  The same Mac file also has a blank line after most lines, from `applyIniSettings` splitting
  CRLF text on both characters.
* **One writer this cannot control.** The guest has its own `WritePrivateProfileStringA`, and the Mac's
  file shows it adding keys of its own (`iShadowFilter`, `bDeferredShadows`, a `[water]` block). Whether
  it writes the *graphics* keys back, with the values it loaded, when its own Settings menu is closed or the
  game exits, which would undo a change made here, is **not verified**. If it does, the screen shows the
  reverted value the next time it opens (it reads the file, not its memory), and the fix is to remember
  the player's choice and re-assert it before the guest starts; that was not built without evidence it is
  needed. On iOS the process is normally killed rather than exited, which helps, but the in-game Settings
  menu does not. The check below settles it.

### What the tests cover

`python3 tests/ios_layout_test.py` first reads the source of the two files whose strings a player can read,
`FNVSettingsViewController.m` and `FNVGameGraphics.m`, and fails on any string literal in them that says "crash"
or "out of memory" (comments are skipped: that is where the reasoning belongs). Then it builds the screen's model
and the real `FNVSettingsViewController` for Mac Catalyst with no window. The INI primitives: in-place edit,
insert at the end of the right section, new section, duplicates, CRLF, comments, a missing final newline, Latin-1
bytes, no file created. Preset detection against the fixtures and, when a game root is found (`SKYRIM_ROOT`, or
`~/Downloads/Skyrim`), against the real preset files, copied into a temporary directory and only read from:
each preset applied over the shipped default reads back as itself, with every other line byte-identical, the
`iTexMipMapSkip` line and the three anti-aliasing lines included; texture detail is held to its own line (every
preset over every value listed above leaves it byte-identical and reads as that preset), a preset's own file
reads as that preset with texture detail at full, half or quarter or with no such key, and preset files that do
not state it are still usable; the shipped default and the reconstructed iPad file read as Custom and not near,
and the iPad file with Low applied reads as Low with its Half untouched; High with one value changed reads as
Custom, close to High, differing in exactly that key, and texture detail is never in the list; a missing key is
a difference; ties go to the lowest preset; the shadow-resolution trio; groups; the backup written once from the
original bytes and not replaced; what changed since launch, including that a key the guest adds is not ours,
that a reverted file is shown as reverted, and that a change to texture detail alone is pending for the texture
row and not for the preset row; the log line names the settings that differ. The first launch, in a temporary
directory per case and against the real preset files as well: a new install reads as Low with Half textures
whatever texture detail the seed held (Full, Quarter, an odd spelling, no key); the copy is byte-identical to the
seeded file and `iSize` is written after it; a second launch changes nothing; a launch after the player has
chosen leaves the choice, with the record or without it; an install that has the copy and no record is not given
Low; a failed write records nothing, with the directory read-only and with the file immutable, and the next launch
applies; no presets next to the game records nothing until they are; no prefs file creates nothing. And the screen
itself, driven through its cells' own actions, with a subclass that records the alert instead of presenting it
(nothing can be presented without a window): the rows exist, the value and note say High and then Low with
"running with High now", Full textures leave the preset row on Low and put the restart note on the texture
row alone, a clean switch to Medium, High or Very High asks nothing, a tap from Custom asks, with exactly
Cancel and Apply, Cancel writes nothing and Apply leaves texture detail where it was, a slider writes only when
released, "Could not save" and the reset confirmation are raised when they should be, and every string the screen
shows and every alert it raises is read for "crash" and "out of memory" in each state (a new install, High
pending, Custom, the shipped default, no presets, no prefs file).
Twenty-one deliberate breakages of the implementation were each caught by at least one check, among them: a
preset writing texture detail again, judging it again, the first launch ignoring the record or never making it,
recording after a failed write, leaving its copy behind, or running over the screen's copy; the default being Full;
`iSize` written before the graphics; the preset row nagging about texture detail; and a "crash" sentence put back
into the texture note or a confirmation, once plainly and once split across two literals so that only the running
test can see it.

### Not verified, and the check on the iPad

Not verified from here:

* **What the one difference was on 2 December.** After the owner applied Low from the screen, the log read
  `custom, closest Low with 1 of 40 settings differing or missing`, and the difference was put down to texture
  detail, kept at 1. `low.ini` says `iTexMipMapSkip=1` (this Mac's copy; the iPad's was not read), so a file
  holding 1 does not differ from Low in that setting, and applying Low over the reconstructed iPad file leaves
  0 differences (the first pass wrote all 40 of its settings, texture detail among them, so it did too). So
  ignoring texture detail does not, on these files, explain that reading, and it is not shown that it makes that
  device's file read as Low. Two explanations fit and neither is checked: the game wrote a graphics key back after
  Low was applied (the write-back question, next), or the iPad's `low.ini` is not this Mac's. The log line now
  names the settings that differ, so the next launch answers it.
* Whether the guest writes graphics keys back (above).
* That the keys the macOS launcher has never written work on this port, which are all that a preset adds to
  what it benchmarked (`b30GrassVS`, `bDoHighDynamicRange`, the `[Decals]` block, the mesh LOD fade distances,
  the terrain block distances, `iActorShadowCount*`, `iShadowMaskQuarter`, `fShadowBiasScale`,
  `iRadialBlurLevel`, `iTexMipMapMinimum`; applying High or Very High on the iPad is their first use).
* The memory footprint of High or Very High on the A16 at the texture detail the player has (a preset no
  longer raises it, so the question is now High at Half, which is where a player who tapped High lands) with
  2048-4096 shadow maps; the one crash on record, WORK-PLAN item 5, had the footprint at 2048 MiB.
* **The first launch on a real new install.** It is exercised against fixtures and the real preset files, in
  temporary directories; it has not run on a device. Its effect there is Low with Half textures, which is
  what the owner's device already runs, so what is unmeasured is only that the path works.

The check, which is the human's. It is in two parts, because the first launch happens once on an install.
Do not launch the app until step 1 is done: the game truncates `fnv.log` when it starts.

**Part 1: the install as it is, which is what an update does to the device the owner has been using.**

1. Pull `Documents/fnv.log`, `SkyrimPrefs.ini` and `SkyrimPrefs.ini.before-ios-graphics` (it should be there: the
   owner's Low was written through the screen) from the container and keep them.
2. Install the build and launch. In `fnv.log`: `[settings] starting graphics: not applied, the file has already been
   changed from the settings screen (SkyrimPrefs.ini.before-ios-graphics kept)`, which is the install being
   treated as one that has a choice. (If it says `Low preset and texture detail Half, once` instead, there was no
   copy on the device and the file was replaced; the copy now holds the pulled file.) Then
   `[settings] game graphics at launch: ...`: `preset Low; iTexMipMapSkip=1 ...` if the file is Low on the 39
   settings, **or** `custom, closest Low with N of 39 settings differing or missing (<the settings, named>)`. The
   second is 2 December's reading, now with the names; whatever they are is the answer to the first item under
   *Not verified*. `SkyrimPrefs.ini` should be byte-identical to the one pulled in step 1: nothing was applied
   and `iSize` is unchanged at the same render scale.
3. Open Settings from the main menu. *Quality preset* reads Low with "Your SkyrimPrefs.ini holds the Low preset
   (low.ini). Texture detail is not part of a preset; it is set under Detail." (or Custom, naming the settings
   from step 2). *Texture detail* reads Half size, and its note says presets leave it as you set it and a new
   install starts at Half.
4. Tap Texture detail **Full**. *Quality preset* is still Low and has no "Restart" line; the texture note turns
   orange and says "Restart the game to apply. It is running with iTexMipMapSkip 1 now." Tap **Half**: it goes.
5. Tap **Medium**. It applies at once and asks nothing, the row reads Medium, and in `SkyrimPrefs.ini` the
   `iTexMipMapSkip` line is exactly the one pulled in step 1 while Medium's other settings and the three
   shadow-resolution keys have changed. Tap **Low** again; the same holds. (Do not launch the game on High or Very High
   in this check; that is a measurement of its own.)
6. **Settle the write-back question** before quitting: open the game's own Settings menu, change anything
   small, back out, reopen ours; the preset must still read what it did. Force-quit and relaunch: `fnv.log` says
   `preset Low` (or what you chose) and has no `starting graphics` line, and no row is orange. Only now is the
   setting known to take effect; whether the picture or the frame time changed is a separate measurement.

**Part 2: a new install.** This device cannot show it a second time without a reinstall, which would delete the
game with the container, so take away what the first launch leaves instead, after part 1: delete
`SkyrimPrefs.ini.ios-started-at-low` and `SkyrimPrefs.ini.before-ios-graphics`, and delete `SkyrimPrefs.ini` itself so
the app seeds it again from `Skyrim/SkyrimPrefs.ini` (put the file pulled in step 1 back afterwards if it
matters). Launch once. `fnv.log` says `starting graphics: Low preset and texture detail Half, once; the file as it was
is kept as SkyrimPrefs.ini.before-ios-graphics`; that copy is byte-identical to `Skyrim/SkyrimPrefs.ini`;
`SkyrimPrefs.ini` reads `preset Low` with `iTexMipMapSkip=1` (the shipped file says 0), has
`iShadowMapResolution`, `...Primary` and `...Secondary`, and has `iSize` at the render size; and
`SkyrimPrefs.ini.ios-started-at-low` exists. Relaunch: no `starting graphics` line. Leaving `SkyrimPrefs.ini` in
place and deleting only the two records is the harsher form of the same test: Low is then merged over the
owner's file, and the copy is that file.

## On-screen controls: Always / Automatic / Never

Always keeps touch input available alongside an extended gamepad. Automatic
hides the overlay while a supported controller is connected. Never hides it
even after disconnect. The in-menu Settings button stays available. Disconnecting
or leaving the foreground releases physical input. Resume samples the controller
again. Verify pairing, backgrounding and reconnect on a physical iPhone.

With the overlay hidden, the keyboard that comes up by itself for a text field probably does not
come up either: the overlay is what takes focus for it, and a hidden view is not given focus,
which is how UIKit treats a hidden text field and has not been tried here. See "System keyboard"
in `TOUCH-CONTROLS.md`. A hardware keyboard is unaffected.

## Layout overrides

`kFNVControls` stays the source of truth. Overrides are a separate dictionary in
`NSUserDefaults` (`fnv.layout.overrides.v2`), keyed by control `id` and then by layout
(`play`, `menu`), holding only what differs: `x`/`y` (centre as a fraction of the safe area),
`size` (multiplier on the table's radius), `hide`. Reset removes entries; an entry equal to
the defaults is deleted rather than stored, at either level.

`v1` kept one position and size per control, shared by both layouts, with only `hidePlay`/
`hideMenu` apart. It is read once if it is the only key present, folded into both layouts, and
removed, so a player who had already arranged their controls keeps them exactly where they
were.

* **Position is a fraction of the safe area**, not points from a corner. The table's offsets
  are tuned for one iPad; the same points put controls off a smaller Mac window, and a
  fraction survives rotation (the safe-area insets swap sides) and any screen size. The
  resolver also clamps every control inside the safe area, which fixes a latent problem:
  at control size 1.6 on an 11-inch iPad, Journal, Menu and View were placed above the top
  edge by the table's own 650 pt offset.
* **`fx`/`fy` controls (the L and R tab buttons) start on the game's own glyphs.** While they
  have no stored position they are placed at a fixed fraction of the picture, so they stay on
  the LT/RT tab icons the journal and the race menu draw, through any window size or render
  scale. That is a default, not a cage:
  dragging one stores a safe-area fraction like any other control, and Reset puts it back on
  the glyph. Size is 0.5 to 2x, same as everything else.
* **Controls the main menu shows cannot be hidden** (Interact/Accept and Menu/Back): they
  are the only way through the intro and out of the menu's sub-screens.
* **The movement stick is a control (`stick`), and the only one that is not a button.** It
  floats: a touch that is not on a button, and begins inside the stick's zone, puts the stick
  down where the finger landed, and lifting the finger returns movement to neutral and the ring
  to its resting place, where it stays drawn. Its stored position is where that ring rests, as
  a fraction of the safe area like the others; its size multiplies the *Movement stick radius*
  setting rather than the global control size, and the ring is drawn at that radius and full
  speed is that far from where the finger landed. The zone is the left 40% of the view until
  the stick is moved; after that it is that rectangle carried along by however far the ring
  moved from its default home, cut to the view, so the ring is always inside its own zone.
  `FNVLayoutStickZone` is the one definition, and the overlay's touch handling and the editor
  (which shades it) both ask it. It is in both layouts, with a position and size of its own in
  each, it cannot be hidden, and it needed no new key and no migration: a layout stored before
  has no `stick` entry and so gets the table's default, which is what the overlay did before.
  A device profile may place it like any control; the iPad (A16) one does not.
* **The editor's panels keep off the controls.** The bar (with its sentence inside it) and the
  inspector are placed by searching for a spot that covers none of them, in the bar's case also
  trying a shorter form; they step aside while a control is dragged, and the controls are drawn
  and hit above them. See `PlacePanel` in `FNVLayoutEditorController.m`.
* **A device profile underneath, where there is one.** `ios/FNVLayoutProfiles.m` holds
  layouts arranged by hand for particular models, matched on the model identifier
  (`iPad15,7`). A profile is a default, not stored changes: it sits between the table and the
  player's overrides, the player's field wins, Reset lands on the profile, and what is written
  to defaults is the difference from it -- so dragging a button back onto the profile's mark
  stops overriding it, and showing a button the profile hides stores an explicit `hide: false`
  rather than being overruled by an absent key. `tools/device_layout.py` reads a layout off a
  connected device and prints an entry for the table; `FNV_LAYOUT_PROFILE=<file.json>` loads
  one without a rebuild.
* **Two layouts, nothing shared.** Gameplay and Menus are different sets, and a control in
  both (Interact/Accept, Menu/Back, Journal) keeps its own position, size and visibility in
  each. Back is pressed while reading a menu and Menu while fighting, so one shared position
  meant dragging Back where you wanted it in a menu moved the Menu button in play. The editor
  edits the layout its picker shows, and for a control in both layouts the reset button says
  which copy it puts back ("Reset in Gameplay" / "Reset in Menus").
