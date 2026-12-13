#pragma once
#import <Foundation/Foundation.h>

// The graphics settings Skyrim itself reads, out of the player's SkyrimPrefs.ini.
//
// Skyrim has no graphics menu of its own: on Windows they live in the launcher, which writes
// the values of low.ini / medium.ini / high.ini / VeryHigh.ini into SkyrimPrefs.ini. There is
// no launcher here, so this is that part of it, for the settings screen. Foundation only, so
// everything in it is tested without a window (tests/ios_layout_test.m).
//
// What it does, and the decisions under it
// ----------------------------------------
// * A preset is MERGED into the player's file, never copied over it. The four preset files are
//   fragments: they hold [Display], [LOD], [TerrainManager], [Grass], [Imagespace], [Water],
//   [BlurShaderHDR] and [Decals] and nothing else -- no [MAIN] (bGamepadEnable), no [Controls],
//   no [AudioMenu], no iSize W/H. Copied over SkyrimPrefs.ini, a preset would silently reset
//   the player's controls, volumes and the render size this app wrote. Merged, only the 39 keys
//   the preset applies change and every other line, comment and key the game added is left as
//   it was. This is what macos/FNVApp.m's applyIniSettings does too; that code's own preset
//   TABLE, though, is a hand-tuned mapping that does not match the shipped files (its Low
//   writes anisotropy 0 and shadow distance 1500; low.ini says 1 and 2000), so "which preset"
//   here means the shipped files' values, which the player can check against the files they
//   have.
//
// * "Which preset is in effect" is judged on the file as it is now: Low, Medium, High or Very
//   High when every one of that preset's judged keys holds that preset's value (numerically, so
//   2500 equals 2500.0000), and Custom otherwise. A key the file lacks counts as different: the
//   game falls back to a built-in value we cannot see, so a match cannot be claimed. The judged
//   keys are the 43 each preset file states, less the four below.
//
// * Three of the preset keys are not taken from a preset and are not judged: iMultiSample,
//   iWaterMultisamples and bFXAAEnabled. Anti-aliasing is the app's own setting; and the D3D9
//   layer passes the game's multisample type straight to Metal (d3d9_metal.m creates real
//   multisample targets at the render size), so taking Medium's 4 or High's 8 would multiply the
//   memory of the main render target and depth buffer on a device with a hard memory ceiling.
//   VeryHigh's 16 is refused by CheckDeviceMultiSampleType (anything above 8), and what the game
//   does after a refusal is not verified. The macOS launcher never writes them either.
//
// * The fourth is iTexMipMapSkip, texture detail, which belongs to the player alone: a preset
//   never writes it and never judges it. Every preset above Low says 0 (full-size textures)
//   where Low says 1 (half size), so applying one used to multiply texture memory on a device
//   that has already peaked near 2 GB resident (WORK-PLAN item 5: the one crash on record had
//   the footprint at 2048 MiB), and skip 1 is the value that stopped the port's early
//   out-of-memory crashes. That is the reasoning; it is deliberately not on the screen. So a
//   preset writes its other settings and leaves this one exactly as it stands, and "which preset"
//   compares the rest: a file holding Low with texture detail at Half, Full or Quarter is Low.
//   (Had texture detail stayed in the comparison, Low with Half textures would read as Custom
//   the moment the player chose Full, and every other preset would read as Custom for as long as
//   the player kept the setting that protects the device.)
//
//   Its own default is Half (1), which is also what low.ini states, so the default and the
//   preset the install starts at agree instead of fighting. See applyStartingSettingsOnce.
//
// * Shadow resolution is three keys. The preset files set only iShadowMapResolution; the shipped
//   default file has iShadowMapResolutionPrimary 2048 / Secondary 1024 and NO iShadowMapResolution,
//   and the macOS launcher writes all three together (Secondary half of Primary, floor 512) in
//   the configuration it benchmarked. A file with only the Primary/Secondary pair crashed on the
//   Mac (docs/SESSION-REPORT-2026-11-19.md section 8: Metal "depthAttachmentPixelFormat ... is
//   not depth renderable"), so every preset and every shadow-resolution change writes all
//   three. Which of the three the engine reads in which situation is not verified.
//
// * Everything here is read by the game when it STARTS. A change is written at once and takes
//   effect the next launch; captureLaunchState records what the file held when the guest was
//   started, so the screen can say "running with X now, Y next launch" instead of looking like
//   it did nothing.
//
// * A fresh install starts at Low, once. applyStartingSettingsOnce writes Low's 39 settings and
//   texture detail's own default (Half) in one merge, and records that it did, in a small file
//   beside the prefs file (SkyrimPrefs.ini.ios-started-at-low). The record sits with the file
//   because it is a fact about that file: it moves with the game folder, nothing in the app's
//   settings (Reset Settings to Defaults included) can clear it, and the player who looks in the
//   folder can see it and delete it to have the step done again. It is a separate entry point
//   from applyPreset on purpose: applyPreset never touches texture detail, and this is the one
//   place that sets it without being asked.
//
//   It does not run over a choice already made. The install that had this screen before the
//   record existed has no record and a changed file; the copy taken before the first change made
//   from the screen (SkyrimPrefs.ini.before-ios-graphics) is the evidence, so its presence counts
//   as a recorded choice: nothing is applied, and the record is made.
//
// Writing, and why it cannot leave the file wrong
// ------------------------------------------------
// The loose end in docs/WORK-PLAN.md is a script whose restore-on-exit never fired. Nothing here
// has a restore step: no value is ever written temporarily, so there is nothing to forget to
// undo. Each change is one complete, valid file, written atomically (a temporary file renamed
// over the original: a kill mid-write leaves the old file, not half of one), only when something
// actually differs (so applying the same thing twice is a byte-identical no-op), and read back
// afterwards. Before the first change the file is copied to SkyrimPrefs.ini.before-ios-graphics,
// and that copy is never overwritten: it is the player's file as it was the moment this screen
// first touched it. (SkyrimPrefs.ini.before-ios-settings, from the render-scale code, is older:
// from before the app first wrote iSize, which on a device that has run for weeks predates the
// player's own edits.) If the copy cannot be made, nothing is written.
//
// One writer this cannot control: the guest has its own WritePrivateProfileStringA, and the Mac's
// SkyrimPrefs.ini shows it appending keys of its own. Whether it writes the graphics keys back
// with the values it loaded (undoing a change made here while the game runs) is NOT verified.
// The screen re-reads the file every time it opens, so it would show the reverted value rather
// than pretend; docs/TOUCH-SETTINGS.md has the check that settles it.
//
// Main thread only.

// ---- INI text -----------------------------------------------------------------------------

// One `key=value` line of a section. `ident` is "section/key" lowercased, which is what a
// setting IS: GetPrivateProfile compares section and key case-insensitively.
@interface FNVIniEntry : NSObject
@property (nonatomic, readonly, copy) NSString *section, *key, *value, *ident;
+ (instancetype)section:(NSString *)section key:(NSString *)key value:(NSString *)value;
@end

// Every key=value in a file, in order. The first occurrence of a setting is the one
// GetPrivateProfile returns, so callers building a lookup should keep the first.
NSArray<FNVIniEntry *> *FNVIniParse(NSString *text);

// `text` with each edit applied and nothing else touched: a key that exists is changed in
// place (in every occurrence, keeping its own line ending); a key that does not exist is added
// at the end of its section; a section that does not exist is added at the end of the file. A
// value that already equals the edit (numerically, when both are numbers) is left alone, so an
// edit that changes nothing returns the very same string. When anything changed the result ends
// with a line terminator: the guest appends to this file without checking for one, which on the
// Mac produced `bReflectSky=0iWaterReflectHeight=512` out of two lines.
NSString *FNVIniApply(NSString *text, NSArray<FNVIniEntry *> *edits);

// Numbers compare as numbers ("2500" equals "2500.0000"), anything else case-insensitively;
// nil equals only nil.
BOOL FNVIniValuesEqual(NSString *a, NSString *b);

typedef NS_ENUM(NSInteger, FNVIniWrite) {
    FNVIniWriteFailed = -1,    // nothing was changed
    FNVIniWriteUnchanged = 0,  // already held these values; the file was not touched
    FNVIniWriteChanged = 1,
};
// Applies `edits` to the file at `path` (Latin-1: Skyrim's INIs are not UTF-8). `backupSuffix`,
// if given, names a copy of the original made once, before the first change, and never
// replaced. Does not create a file that is not there.
FNVIniWrite FNVIniMergeFile(NSString *path, NSArray<FNVIniEntry *> *edits, NSString *backupSuffix);

// ---- presets ------------------------------------------------------------------------------

typedef NS_ENUM(NSInteger, FNVQualityPreset) {
    FNVPresetCustom = -1,
    FNVPresetLow = 0, FNVPresetMedium = 1, FNVPresetHigh = 2, FNVPresetVeryHigh = 3,
};
#define FNV_PRESET_COUNT 4

NSString *FNVQualityPresetName(FNVQualityPreset p);       // "Low", "Ultra" (VeryHigh.ini), "Custom"
NSString *FNVQualityPresetFileName(FNVQualityPreset p);   // "low.ini" ... "VeryHigh.ini"

// A setting where the file and a preset disagree.
@interface FNVPresetDifference : NSObject
@property (nonatomic, readonly, copy) NSString *key;      // spelled as the preset spells it
@property (nonatomic, readonly, copy) NSString *have;     // nil: the file has no such key
@property (nonatomic, readonly, copy) NSString *want;
@end

@interface FNVPresetMatch : NSObject
// The preset whose every setting the file holds, else FNVPresetCustom.
@property (nonatomic, readonly) FNVQualityPreset preset;
// The preset it differs from least (lowest on a tie); equal to `preset` when that is not Custom.
@property (nonatomic, readonly) FNVQualityPreset closest;
// Where it differs from `closest`: settings with a different value first, then settings the
// file does not have.
@property (nonatomic, readonly) NSArray<FNVPresetDifference *> *differences;
@property (nonatomic, readonly) NSUInteger compared;      // how many settings were compared
@property (nonatomic, readonly) NSUInteger missing;       // how many of `differences` are absent from the file
// Close enough that naming `closest` helps: a handful of differences, not most of the file.
// The shipped default file differs from every preset in 24 to 39 of the 39 judged settings.
@property (nonatomic, readonly) BOOL isNearClosest;
@end

// Settings that are one control each, with their own scale.
typedef NS_ENUM(NSInteger, FNVGraphicsKnob) {
    FNVKnobTextureSkip,       // iTexMipMapSkip: 0 full size, 1 half, 2 quarter
    FNVKnobAnisotropy,        // iMaxAnisotropy: 1 (off), 2, 4, 8, 16
    FNVKnobShadowResolution,  // iShadowMapResolution (and Primary/Secondary): 512, 1024, 2048, 4096
    FNVKnobShadowDistance,    // fShadowDistance
};

// Groups of keys that move together, each set to the value one preset gives it. They are the
// preset files' own grouping (by section) so no new scale is invented: the control for a group
// is "Low / Medium / High / Very High", and Custom when its keys match none of them.
typedef NS_ENUM(NSInteger, FNVGraphicsGroup) {
    FNVGroupDrawDistance,     // [LOD] fade multipliers, [TerrainManager] block distances, mesh LOD fade
    FNVGroupTrees,            // fTreeLoadDistance, fTreesMidLODSwitchDist
    FNVGroupGrass,            // [Grass]: fGrassStartFadeDistance, b30GrassVS
    FNVGroupWater,            // [Water]: the four reflection switches
};
#define FNV_GROUP_COUNT 4
NSString *FNVGraphicsGroupName(FNVGraphicsGroup g);

extern NSNotificationName const FNVGameGraphicsDidChangeNotification;

@interface FNVGameGraphics : NSObject
// `presetDirectory` is where low.ini ... VeryHigh.ini are (next to TESV.exe); may be nil.
- (instancetype)initWithPrefsPath:(NSString *)prefsPath presetDirectory:(NSString *)presetDirectory;

@property (nonatomic, readonly, copy) NSString *prefsPath;
@property (nonatomic, readonly) BOOL available;           // the prefs file exists and was read
@property (nonatomic, readonly) BOOL presetsAvailable;    // all four preset files were found and read
@property (nonatomic, readonly, copy) NSString *presetProblem;   // why not, in words for the screen

// Re-reads the prefs file and the presets. Cheap (about 10 KB); the screen calls it whenever it
// appears, since the game writes to the file too.
- (void)reload;

// Remembers what the file holds now as what the game is running with. Call once, after the
// launch-time writes and before the guest starts.
- (void)captureLaunchState;

// Presets.
- (FNVPresetMatch *)matchAtLaunch:(BOOL)atLaunch;

// How many settings choosing `preset` would change in the file as it is now, for the screen to
// say before it replaces values the player chose one at a time. Texture detail is never one of them.
- (NSUInteger)changesForPreset:(FNVQualityPreset)preset;

// Writes the preset's settings, 39 of them, and nothing else: texture detail stays exactly as it
// stands, whatever it is.
- (BOOL)applyPreset:(FNVQualityPreset)preset;

// What a new install starts with: the Low preset, and texture detail at its own default (Half),
// given once. One merge, so one backup (the file as it was, before the first change of any kind)
// and one atomic write; then the record.
typedef NS_ENUM(NSInteger, FNVStartingOutcome) {
    FNVStartingApplied,        // written now
    FNVStartingAlreadyDone,    // recorded by an earlier launch; nothing to do
    FNVStartingChoiceExists,   // the player has already changed this file from the screen: left alone, now recorded
    FNVStartingNotPossible,    // no prefs file, no usable presets, or the write failed: nothing recorded, tried again next launch
};
- (FNVStartingOutcome)applyStartingSettingsOnce;
// Texture detail's own default: iTexMipMapSkip 1, Half, which is also what low.ini states.
+ (NSInteger)defaultTextureSkip;
// The record: a file beside the prefs file. Present means the starting settings are not given again.
+ (NSString *)startedSuffix;
- (NSString *)startedPath;
- (BOOL)startedRecorded;

// The words for the line under the preset control: which preset the file is, or "Custom" and in
// what way it is not one (the settings that differ, named as the file spells them, and that the
// game falls back to values of its own for any the file lacks), that texture detail is not part
// of a preset, and when a change is waiting for a restart, what the running game started with.
// In the model, not the view, so the tests can hold the one sentence this whole feature exists
// to produce.
- (NSString *)presetStatusText;
- (NSString *)presetStatusTextShowingPending:(BOOL)showPending;

// Groups.
- (FNVQualityPreset)presetOfGroup:(FNVGraphicsGroup)g atLaunch:(BOOL)atLaunch;
- (BOOL)setGroup:(FNVGraphicsGroup)g toPreset:(FNVQualityPreset)preset;
- (BOOL)groupChangedSinceLaunch:(FNVGraphicsGroup)g;

// Single settings. NAN when the file does not say. A value off the control's scale is refused.
- (double)valueOfKnob:(FNVGraphicsKnob)k atLaunch:(BOOL)atLaunch;
- (BOOL)setKnob:(FNVGraphicsKnob)k value:(double)v;
- (BOOL)knobChangedSinceLaunch:(FNVGraphicsKnob)k;
+ (double)shadowDistanceMin;
+ (double)shadowDistanceMax;

// True when a change made since the game started has not been picked up by it yet.
- (BOOL)changedSinceLaunch;
// The same, for the settings a preset is made of. Texture detail is not one of them, so changing
// it alone does not make the preset row say "restart": the texture row says that in its own words.
- (BOOL)presetChangedSinceLaunch;

// The copy of the player's file made before this screen first changed it.
+ (NSString *)backupSuffix;
- (NSString *)backupPath;
- (BOOL)backupExists;

// One line for the log: which preset the file is, and the settings people ask about.
- (NSString *)summaryAtLaunch:(BOOL)atLaunch;
@end
