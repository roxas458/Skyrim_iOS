#pragma once
#import <UIKit/UIKit.h>

// Everything the player can change from the settings screen, persisted in NSUserDefaults
// under the "fnv.settings." prefix.
//
// What takes effect when -- found by reading the renderer (upstream/recomp/host/d3d9_metal.m)
// and the D3D9 layer, not by assuming:
//
//   upscaler, anti-aliasing   LIVE. d3d_backend_present_impl reads fnv_graphics_upscaler() and
//                             fnv_graphics_aa() on every frame, so changing them from the UI
//                             thread is picked up by the next present. (SMAA and FXAA build
//                             their pipelines lazily the first time they are used, which is a
//                             one-off hitch, and quietly fall back to "off" if that fails.)
//   render scale              NEXT LAUNCH. The guest creates its D3D9 device once, at the
//                             resolution Skyrim read from iSize W / iSize H in SkyrimPrefs.ini
//                             (CreateDevice takes the size from the present parameters and
//                             only falls back to fnv_display_width() when they are zero).
//                             Nothing in the host can make the guest Reset to another size,
//                             so the scale is applied by writing those two keys before the
//                             guest starts. The macOS launcher does the same; the iOS app
//                             did not, which meant the 65% it asked for was never actually
//                             what the guest rendered at.
//   control size, opacity, camera sensitivity, stick radius, controls visibility
//                             LIVE: plain properties on the overlay.
//   everything the game itself reads out of SkyrimPrefs.ini (preset, texture detail, shadows,
//   anisotropy, draw distance, trees, grass, water)
//                             NEXT LAUNCH. Skyrim reads its INI once, when it starts. These are
//                             not stored here at all: the file IS the setting, and FNVGameGraphics
//                             (FNVGameGraphics.h) reads and merges it. This class only owns the
//                             object, which FNVSettingsConfigureDisplay creates. (A new install's
//                             starting point, the Low preset and texture detail Half, is given
//                             once, and recorded beside the file, not here.)
//
// The renderer only runs an upscaler when the picture it is given is not already the output
// size, so at 100% render scale the upscaler setting has nothing to do; the screen says so.

extern NSNotificationName const FNVSettingsDidChangeNotification;

// When the on-screen controls are drawn and accept touches.
//
// "Never" is for playing with a physical gamepad. "Automatic" means "unless one is connected".
// The GameController wiring that would tell us does not exist yet (fnv_pad_physical_state has
// no caller on iOS, so fnv_pad_connected() is always 0), which makes Automatic behave exactly
// like Always today. That is the correct degradation, not a stub: the day something calls
// fnv_pad_physical_state, Automatic starts hiding the controls with no change here other than
// flipping FNVSettingsControllerDetectionWired, which only changes what the UI says.
typedef NS_ENUM(NSInteger, FNVControlsVisibility) {
    FNVControlsAutomatic = 0,   // the default: right for both cases once detection lands
    FNVControlsAlways    = 1,
    FNVControlsNever     = 2,
};

typedef NS_ENUM(NSInteger, FNVSteamCloudSyncLimit) {
    FNVSteamCloudLimitAll = 0,
    FNVSteamCloudLimit3   = 3,
    FNVSteamCloudLimit5   = 5,
    FNVSteamCloudLimit10  = 10,
};

// True once something feeds fnv_pad_physical_state. Only the wording of the Automatic note
// depends on it; the behaviour follows fnv_pad_connected() either way.
extern const BOOL FNVSettingsControllerDetectionWired;

@class FNVGameGraphics;

@interface FNVSettings : NSObject
+ (instancetype)shared;

// --- Graphics ---------------------------------------------------------------------------
@property (nonatomic) NSInteger renderScalePct;      // 50..100, steps of 5; applies next launch
@property (nonatomic) NSInteger upscaler;            // 0 Bilinear, 1 MetalFX Spatial; live
@property (nonatomic) NSInteger antiAliasing;        // 0 Off, 1 SMAA, 2 FXAA; live
// What this session actually started with. renderScalePct differing from it means a restart
// is pending.
@property (nonatomic, readonly) NSInteger launchRenderScalePct;
@property (nonatomic, readonly) BOOL renderScaleNeedsRestart;

// The game's own graphics settings in SkyrimPrefs.ini, with the file this session started from
// remembered. nil until FNVSettingsConfigureDisplay was given a prefs file that exists; the
// settings screen then says so instead of offering controls that would write nowhere.
@property (nonatomic, readonly) FNVGameGraphics *gameGraphics;

// --- Controls ---------------------------------------------------------------------------
@property (nonatomic) CGFloat controlScale;          // 0.6..1.6
@property (nonatomic) CGFloat controlOpacity;        // 0.2..1.0
@property (nonatomic) NSInteger hapticLevel; // 0..3, native touch feedback
@property (nonatomic) BOOL swipeCamera;
@property (nonatomic) CGFloat movementDeadZone;      // 0..0.30
@property (nonatomic) CGFloat lookGain;              // 0.5..2.0 camera sensitivity
@property (nonatomic) CGFloat movementRadius;        // 40..110 points
@property (nonatomic) FNVControlsVisibility controlsVisibility;

// --- Steam Cloud ------------------------------------------------------------------------
// Number of newest non-autosave saves to download alongside autosaves/quicksaves (0 = All).
@property (nonatomic) NSInteger steamCloudSyncCount;

// The decision the overlay follows: should it be on screen and taking touches right now?
- (BOOL)overlayWanted;

- (void)resetControlSettings;
- (void)resetGraphicsSettings;
- (void)resetLiveRenderingSettings;

// Limits, shared with the UI so a slider and the setter cannot disagree.
+ (NSInteger)renderScaleMin;  + (NSInteger)renderScaleMax;
+ (CGFloat)controlScaleMin;   + (CGFloat)controlScaleMax;
+ (CGFloat)controlOpacityMin; + (CGFloat)controlOpacityMax;
+ (CGFloat)lookGainMin;       + (CGFloat)lookGainMax;
+ (CGFloat)movementRadiusMin; + (CGFloat)movementRadiusMax;

// Internal render size for a scale, using the same rounding as fnv_display_configure_scaled,
// so the screen can say "1138 x 711" before anything has been configured.
+ (CGSize)renderSizeForScale:(NSInteger)pct output:(CGSize)output;
@end

// Called once at launch, on the main thread, before the guest starts: configures the display
// from the saved scale and the renderer from the saved upscaler / AA, and writes the matching
// iSize W / iSize H into `prefsPath` (SkyrimPrefs.ini; may be nil to skip). `native` is the
// panel's pixel size. `presetDirectory` is the folder with low.ini ... VeryHigh.ini, which is
// the game root next to TESV.exe (may be nil: presets are then not offered). The file as it
// stands after the write is what the game is started with, and is remembered as such.
//
// The first launch with no recorded graphics choice also applies the Low preset and texture
// detail's own default (Half) to the file, before anything else is written to it, and records
// that. A launch after that, or on a file the settings screen has already changed, never does.
void FNVSettingsConfigureDisplay(CGSize native, NSString *prefsPath, NSString *presetDirectory);

// Called when the launcher opens before the game starts: configures the display dimensions
// for the render scale preview, seeds the initial Low preset on a fresh install if needed,
// and prepares `gameGraphics` without writing iSize W/H until Play is pressed.
void FNVSettingsPrepareLauncher(CGSize native, NSString *prefsPath, NSString *presetDirectory);

@class FNVGameplayTouchView;
// Wires the settings screen to the app: applies the saved control settings to `touch`, keeps
// them applied, shows the Settings button on the frontend and in menus, and honours the
// controls-visibility setting. `host` is the view controller that presents the screens.
void FNVSettingsInstall(UIViewController *host, FNVGameplayTouchView *touch);
