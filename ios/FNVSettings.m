#import "FNVSettings.h"
#import "FNVGameGraphics.h"
#include "FNVDisplay.h"
#include "FNVPad.h"
#include <math.h>
#include <stdio.h>

NSNotificationName const FNVSettingsDidChangeNotification = @"FNVSettingsDidChange";
const BOOL FNVSettingsControllerDetectionWired = NO;

// One prefix for everything this screen stores, so a defaults dump shows at a glance what
// belongs to it and a reset can be as blunt as "remove every key that starts with this".
#define KEY(name) (@"fnv.settings." name)

static CGFloat Clamp(CGFloat v, CGFloat lo, CGFloat hi) { return v < lo ? lo : (v > hi ? hi : v); }

static CGFloat DefaultControlScale(void) {
    return (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) ? 0.6 : 1.0;
}

@interface FNVSettings ()
@property (nonatomic, readwrite) FNVGameGraphics *gameGraphics;
@end

@implementation FNVSettings {
    NSInteger _launchRenderScalePct;
}

+ (NSInteger)renderScaleMin  { return 50; }
+ (NSInteger)renderScaleMax  { return 100; }
+ (CGFloat)controlScaleMin   { return 0.6; }   // layoutSubviews clamps to these two itself
+ (CGFloat)controlScaleMax   { return 1.6; }
+ (CGFloat)controlOpacityMin { return 0.2; }   // below this the controls cannot be found
+ (CGFloat)controlOpacityMax { return 1.0; }
+ (CGFloat)lookGainMin       { return 0.5; }
+ (CGFloat)lookGainMax       { return 2.0; }
+ (CGFloat)movementRadiusMin { return 40.0; }
+ (CGFloat)movementRadiusMax { return 110.0; }

+ (instancetype)shared {
    static FNVSettings *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [FNVSettings new]; });
    return s;
}

// Defaults equal what FNVGameplayTouchView initialises its own properties to, and what
// FNVApp.m used to hard-code for the display (65% with MetalFX Spatial, no AA: an A16 has far
// less headroom than the M-series this engine was developed on), so a player who never opens
// the screen sees no change.
- (instancetype)init {
    self = [super init];
    if (!self) return self;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    _renderScalePct = [self snapScale:[self integer:KEY("renderScalePct") fallback:65 from:ud]];
    _upscaler = [self integer:KEY("upscaler") fallback:1 from:ud] ? 1 : 0;
    NSInteger aa = [self integer:KEY("antiAliasing") fallback:0 from:ud];
    _antiAliasing = (aa >= 0 && aa <= 2) ? aa : 0;
    _controlScale = Clamp([self real:KEY("controlScale") fallback:DefaultControlScale() from:ud],
                          FNVSettings.controlScaleMin, FNVSettings.controlScaleMax);
    _controlOpacity = Clamp([self real:KEY("controlOpacity") fallback:1.0 from:ud],
                            FNVSettings.controlOpacityMin, FNVSettings.controlOpacityMax);
    _hapticLevel = MAX(0,MIN(3,[self integer:KEY("hapticLevel") fallback:1 from:ud]));
    _swipeCamera = [self integer:KEY("swipeCamera") fallback:1 from:ud] != 0;
    _movementDeadZone = Clamp([self real:KEY("movementDeadZone") fallback:0.08 from:ud],0,0.30);
    _lookGain = Clamp([self real:KEY("lookGain") fallback:1.0 from:ud],
                      FNVSettings.lookGainMin, FNVSettings.lookGainMax);
    _movementRadius = Clamp([self real:KEY("movementRadius") fallback:62.0 from:ud],
                            FNVSettings.movementRadiusMin, FNVSettings.movementRadiusMax);
    NSInteger v = [self integer:KEY("controlsVisibility") fallback:FNVControlsAutomatic from:ud];
    _controlsVisibility = (v == FNVControlsAlways || v == FNVControlsNever) ? v : FNVControlsAutomatic;
    NSInteger sc = [self integer:KEY("steamCloudSyncCount") fallback:FNVSteamCloudLimit3 from:ud];
    _steamCloudSyncCount = (sc == 0 || sc == 3 || sc == 5 || sc == 10) ? sc : FNVSteamCloudLimit3;
    _launchRenderScalePct = _renderScalePct;   // until ConfigureDisplay says otherwise
    return self;
}

// Stored values are checked, not trusted: a missing key, a string where a number belongs or a
// NaN all fall back to the default instead of reaching the renderer or a frame computation.
- (NSInteger)integer:(NSString *)key fallback:(NSInteger)d from:(NSUserDefaults *)ud {
    id o = [ud objectForKey:key];
    return [o isKindOfClass:NSNumber.class] ? [o integerValue] : d;
}
- (CGFloat)real:(NSString *)key fallback:(CGFloat)d from:(NSUserDefaults *)ud {
    id o = [ud objectForKey:key];
    return ([o isKindOfClass:NSNumber.class] && isfinite([o doubleValue])) ? [o doubleValue] : d;
}
- (NSInteger)snapScale:(NSInteger)pct {
    pct = (NSInteger)Clamp((CGFloat)pct, (CGFloat)FNVSettings.renderScaleMin, (CGFloat)FNVSettings.renderScaleMax);
    return ((pct + 2) / 5) * 5;
}

- (void)changedKey:(NSString *)key value:(id)value {
    [NSUserDefaults.standardUserDefaults setObject:value forKey:key];
    [NSNotificationCenter.defaultCenter postNotificationName:FNVSettingsDidChangeNotification object:self];
}

// --- Graphics -------------------------------------------------------------------------------
- (void)setRenderScalePct:(NSInteger)pct {
    pct = [self snapScale:pct];
    if (pct == _renderScalePct) return;
    _renderScalePct = pct;
    // Deliberately NOT applied to the display here: the guest has already created its device
    // at the old size, and changing the host's idea of the display under it would only make
    // GetSystemMetrics and the present parameters disagree. It is written to the INI and
    // configured at the next launch (FNVSettingsConfigureDisplay).
    [self changedKey:KEY("renderScalePct") value:@(pct)];
}
- (NSInteger)launchRenderScalePct { return _launchRenderScalePct; }
- (BOOL)renderScaleNeedsRestart { return _renderScalePct != _launchRenderScalePct; }

- (void)applyGraphics { fnv_graphics_configure((int)_upscaler, (int)_antiAliasing); }

- (void)setUpscaler:(NSInteger)u {
    u = u ? 1 : 0;
    if (u == _upscaler) return;
    _upscaler = u;
    [self applyGraphics];
    [self changedKey:KEY("upscaler") value:@(u)];
}
- (void)setAntiAliasing:(NSInteger)aa {
    if (aa < 0 || aa > 2 || aa == _antiAliasing) return;
    _antiAliasing = aa;
    [self applyGraphics];
    [self changedKey:KEY("antiAliasing") value:@(aa)];
}

// --- Controls -------------------------------------------------------------------------------
- (void)setControlScale:(CGFloat)v {
    v = Clamp(v, FNVSettings.controlScaleMin, FNVSettings.controlScaleMax);
    if (v == _controlScale) return;
    _controlScale = v; [self changedKey:KEY("controlScale") value:@(v)];
}
- (void)setControlOpacity:(CGFloat)v {
    v = Clamp(v, FNVSettings.controlOpacityMin, FNVSettings.controlOpacityMax);
    if (v == _controlOpacity) return;
    _controlOpacity = v; [self changedKey:KEY("controlOpacity") value:@(v)];
}
- (void)setHapticLevel:(NSInteger)v {
    v=MAX(0,MIN(3,v));
    if (_hapticLevel==v) return;
    _hapticLevel=v;[self changedKey:KEY("hapticLevel") value:@(v)];
}
- (void)setSwipeCamera:(BOOL)v {
    if (_swipeCamera == v) return;
    _swipeCamera = v; [self changedKey:KEY("swipeCamera") value:@(v)];
}
- (void)setMovementDeadZone:(CGFloat)v {
    v = isfinite(v) ? Clamp(v,0,0.30) : 0.08;
    if (_movementDeadZone == v) return;
    _movementDeadZone = v; [self changedKey:KEY("movementDeadZone") value:@(v)];
}
- (void)setLookGain:(CGFloat)v {
    v = Clamp(v, FNVSettings.lookGainMin, FNVSettings.lookGainMax);
    if (v == _lookGain) return;
    _lookGain = v; [self changedKey:KEY("lookGain") value:@(v)];
}
- (void)setMovementRadius:(CGFloat)v {
    v = Clamp(v, FNVSettings.movementRadiusMin, FNVSettings.movementRadiusMax);
    if (v == _movementRadius) return;
    _movementRadius = v; [self changedKey:KEY("movementRadius") value:@(v)];
}
- (void)setControlsVisibility:(FNVControlsVisibility)v {
    if (v != FNVControlsAlways && v != FNVControlsNever) v = FNVControlsAutomatic;
    if (v == _controlsVisibility) return;
    _controlsVisibility = v; [self changedKey:KEY("controlsVisibility") value:@(v)];
}
- (void)setSteamCloudSyncCount:(NSInteger)count {
    if (count != 0 && count != 3 && count != 5 && count != 10) count = FNVSteamCloudLimit3;
    if (count == _steamCloudSyncCount) return;
    _steamCloudSyncCount = count; [self changedKey:KEY("steamCloudSyncCount") value:@(count)];
}

// The one place the three-way setting becomes a yes or a no.
//
// Automatic asks fnv_pad_connected(), which is what fnv_pad_physical_state() sets and what
// the merged pad snapshot already treats as "a controller is present". Nothing on iOS calls
// fnv_pad_physical_state yet, so today that is always 0 and Automatic is Always. Nothing is
// invented here to fake a controller; when the GameController code lands this starts
// returning NO for a connected pad and the setting does what its name says.
- (BOOL)overlayWanted {
    switch (_controlsVisibility) {
    case FNVControlsAlways: return YES;
    case FNVControlsNever:  return NO;
    case FNVControlsAutomatic: return !fnv_pad_connected();
    }
    return YES;
}

- (void)resetControlSettings {
    self.controlScale = DefaultControlScale(); self.controlOpacity = 1.0; self.lookGain = 1.0;
    self.hapticLevel = 1;
    self.swipeCamera = YES; self.movementDeadZone = 0.08;
    self.movementRadius = 62.0; self.controlsVisibility = FNVControlsAutomatic;
}
- (void)resetGraphicsSettings {
    self.renderScalePct = 65; self.upscaler = 1; self.antiAliasing = 0;
}
- (void)resetLiveRenderingSettings {
    self.upscaler = 1; self.antiAliasing = 0;
}

// Same rounding as fnv_display_configure_scaled, which cannot be called to ask: it mutates the
// display the running guest is using.
+ (CGSize)renderSizeForScale:(NSInteger)pct output:(CGSize)output {
    unsigned ow = (unsigned)output.width, oh = (unsigned)output.height;
    if (!ow || !oh) return CGSizeZero;
    pct = pct < 50 ? 50 : (pct > 100 ? 100 : pct);
    unsigned rw = ((ow * (unsigned)pct / 100u) / 2u) * 2u;
    unsigned rh = ((oh * (unsigned)pct / 100u) / 2u) * 2u;
    if (rw < 640u) rw = 640u;
    if (rh < 480u) rh = 480u;
    if (rw > ow) rw = ow;
    if (rh > oh) rh = oh;
    return CGSizeMake(rw, rh);
}

- (void)markLaunchedWith:(NSInteger)pct { _launchRenderScalePct = pct; }
@end

// ---- launch -------------------------------------------------------------------------------

// A new install starts at Low, once (FNVGameGraphics.h has the rules and the reasons). This is
// where it is done, and where it is said in the log, which is what survives to be read.
static void ApplyStartingGraphics(FNVGameGraphics *g) {
    switch ([g applyStartingSettingsOnce]) {
    case FNVStartingApplied:
        // No copy when there was nothing to change: the file already held Low and Half.
        if (g.backupExists)
            fprintf(stderr, "[settings] starting graphics: Low preset and texture detail Half, once; the file as it was is kept as %s\n",
                    g.backupPath.lastPathComponent.UTF8String);
        else
            fprintf(stderr, "[settings] starting graphics: the file already held the Low preset and texture detail Half; recorded, nothing written\n");
        break;
    case FNVStartingChoiceExists:
        fprintf(stderr, "[settings] starting graphics: not applied, the file has already been changed from the settings screen (%s kept)\n",
                g.backupPath.lastPathComponent.UTF8String);
        break;
    case FNVStartingNotPossible:
        fprintf(stderr, "[settings] starting graphics: not applied (%s), will be tried again at the next launch\n",
                (g.presetsAvailable ? @"the file could not be written" : g.presetProblem).UTF8String);
        break;
    case FNVStartingAlreadyDone:
        break;
    }
}

void FNVSettingsConfigureDisplay(CGSize native, NSString *prefsPath, NSString *presetDirectory) {
    FNVSettings *s = FNVSettings.shared;
    fnv_display_configure_scaled((unsigned)native.width, (unsigned)native.height,
                                 (unsigned)s.renderScalePct);
    fnv_graphics_configure((int)s.upscaler, (int)s.antiAliasing);
    [s markLaunchedWith:s.renderScalePct];

    // The game's graphics come first, before anything else is written to the file, so that when a
    // new install is given its starting point the copy of the player's file taken first is the file
    // as it was and not that file with the render size already changed. (The iSize backup below
    // is a different copy: it is taken before iSize is first written, and so, on an install that
    // starts here, from a file that already has the starting graphics in it.)
    FNVGameGraphics *g = [[FNVGameGraphics alloc] initWithPrefsPath:prefsPath presetDirectory:presetDirectory];
    if (g.available) ApplyStartingGraphics(g);

    // The guest sizes its device from iSize W / iSize H in this file, so this is the only
    // thing that makes the scale real. The macOS launcher writes the same two keys; here
    // nothing did, and the scale configured above reached only the output size and a few
    // fallbacks. FNVIniMergeFile keeps a copy of the original once, before the first change,
    // because on the Mac the file is shared with the real game install, and touches nothing
    // else: not another key, comment or line ending.
    BOOL haveFile = prefsPath.length && [NSFileManager.defaultManager fileExistsAtPath:prefsPath];
    FNVIniWrite wrote = FNVIniWriteUnchanged;
    if (haveFile)
        wrote = FNVIniMergeFile(prefsPath, @[
            [FNVIniEntry section:@"Display" key:@"iSize W" value:[NSString stringWithFormat:@"%u", fnv_display_width()]],
            [FNVIniEntry section:@"Display" key:@"iSize H" value:[NSString stringWithFormat:@"%u", fnv_display_height()]],
        ], @".before-ios-settings");
    fprintf(stderr, "[settings] render scale %ld%%, upscaler=%s, aa=%s, controls=%s; iSize %ux%u %s\n",
            (long)s.renderScalePct, s.upscaler ? "metalfx" : "bilinear",
            s.antiAliasing == 1 ? "smaa" : (s.antiAliasing == 2 ? "fxaa" : "off"),
            s.controlsVisibility == FNVControlsAlways ? "always"
                : (s.controlsVisibility == FNVControlsNever ? "never" : "automatic"),
            fnv_display_width(), fnv_display_height(),
            !haveFile ? "not written (no SkyrimPrefs.ini)"
                      : (wrote == FNVIniWriteChanged ? "written" : (wrote == FNVIniWriteFailed ? "NOT written" : "unchanged")));

    // What the game is about to be started with, for the settings screen to compare against and
    // for the log: after this a change from the screen is "next launch", and this line says what
    // "now" was. A missing file is not created here; the screen then offers no game graphics.
    if (g.available) {
        [g captureLaunchState];
        s.gameGraphics = g;
        fprintf(stderr, "[settings] game graphics at launch: %s\n", [g summaryAtLaunch:YES].UTF8String);
    } else {
        s.gameGraphics = nil;
        fprintf(stderr, "[settings] game graphics: no readable SkyrimPrefs.ini, the screen will not offer them\n");
    }
}

void FNVSettingsPrepareLauncher(CGSize native, NSString *prefsPath, NSString *presetDirectory) {
    FNVSettings *s = FNVSettings.shared;
    fnv_display_configure_scaled((unsigned)native.width, (unsigned)native.height,
                                 (unsigned)s.renderScalePct);
    fnv_graphics_configure((int)s.upscaler, (int)s.antiAliasing);
    [s markLaunchedWith:s.renderScalePct];

    FNVGameGraphics *g = [[FNVGameGraphics alloc] initWithPrefsPath:prefsPath presetDirectory:presetDirectory];
    if (g.available) {
        ApplyStartingGraphics(g);
        [g captureLaunchState];
        s.gameGraphics = g;
    } else {
        s.gameGraphics = nil;
    }
}
