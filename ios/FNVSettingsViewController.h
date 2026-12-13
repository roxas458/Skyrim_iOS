#pragma once
#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, FNVSettingsMode) {
    FNVSettingsModeInGame   = 0,
    FNVSettingsModeLauncher = 1,
    FNVSettingsModePerformance = 2, // before Play, without INI presets or Steam actions
};

// The settings screen. Present it inside a UINavigationController as a form sheet: on the
// iPad that leaves the game (or launcher) visible and dimmed around it.
//
// FNVSettingsModeLauncher holds all settings that take effect at game launch (game graphics
// presets, detail settings, render scale) plus live rendering defaults.
// FNVSettingsModeInGame holds only live settings (upscaler, anti-aliasing, on-screen controls,
// layout editor) so players never change settings mid-game that require a restart.
@interface FNVSettingsViewController : UIViewController
@property (nonatomic, readonly) FNVSettingsMode mode;
- (instancetype)initWithMode:(FNVSettingsMode)mode;
// "Edit Control Layout…". The owner dismisses this screen and presents the editor, because
// the editor is full screen, over the game, and is not a child of this sheet.
@property (nonatomic, copy) void (^onEditLayout)(void);
// Called when the player closes the screen: Done, or swiping the sheet down. Not called when
// the owner dismisses it itself to open the editor; the owner already knows about that.
@property (nonatomic, copy) void (^onDismiss)(void);
// Optional Steam Cloud callbacks (used in FNVSettingsModeLauncher when presented from the launcher).
@property (nonatomic, copy) BOOL (^steamCloudSignedInProvider)(void);
@property (nonatomic, copy) NSString * (^steamCloudStatusProvider)(void);
@property (nonatomic, copy) void (^onSteamCloudSignIn)(void);
@property (nonatomic, copy) void (^onSteamCloudSyncNow)(void (^done)(void));
@property (nonatomic, copy) void (^onSteamCloudSignOut)(void);
@end
