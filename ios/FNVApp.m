#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#include <math.h>
#import <TargetConditionals.h>
#import "FNVSurface.h"
#import "FNVGameplayTouchView.h"
#import "FNVPad.h"
#import "FNVSettings.h"
#include "FNVDisplay.h"
#ifndef FNV_PROBE
#include "FNVNativeMedia.h"
#endif
#import "input.h"
#ifndef FNV_PROBE
#import "FNVLauncherViewController.h"
#import "FNVSteamCloud.h"
#import "FNVSaveManagerViewController.h"
#import "FNVModManager.h"
#import "FNVModOrganizerViewController.h"
#endif
#import <CommonCrypto/CommonDigest.h>
#include <pthread.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>

// upstream/recomp/host/d3d9_metal.m: serialising the Metal pipeline archive costs hundreds of
// milliseconds and it used to happen during play -- every 25 pipelines, holding the lock the
// frame's thread takes when a new effect asks for a pipeline, which is what the player felt as
// the hitch on a new spell. It is written when the game is off the screen instead.
void d3d_save_pipeline_cache(void);

@interface MetalView : UIView
@end
// Documents/fnv.env: one KEY=VALUE per line, applied before the game starts.
//
// Every diagnostic in this project is an environment variable, which on a Mac is a word in
// front of the command and on an iPad is nothing at all -- there is no shell, and reaching one
// meant rebuilding, re-signing and reinstalling the app for a measurement. The file sits in
// the app's own Documents, which is reachable over USB, so a switch can be flipped from a
// cable and the next launch picks it up. That is how the numbers for the device get taken on
// the device rather than guessed from a Mac.
//
// Only FNV_ and SKYRIM_ names are honoured. The file is inside this app's container, but the
// environment also holds things the loader reads (DYLD_*), and a diagnostics switch has no
// business being able to set those.
static void FNVApplyEnvFile(NSURL *docs) {
    NSURL *url = [docs URLByAppendingPathComponent:@"fnv.env"];
    NSString *text = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];
    if (!text.length) return;
    NSCharacterSet *space = NSCharacterSet.whitespaceCharacterSet;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:space];
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:eq.location] stringByTrimmingCharactersInSet:space];
        NSString *value = [[line substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:space];
        if (![key hasPrefix:@"FNV_"] && ![key hasPrefix:@"SKYRIM_"]) {
            fprintf(stderr, "[env] ignoring %s\n", key.UTF8String);
            continue;
        }
        setenv(key.UTF8String, value.UTF8String, 1);
        fprintf(stderr, "[env] applied %s\n", key.UTF8String);
    }
}

@implementation MetalView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

static CAMetalLayer *screenLayer;
static pthread_mutex_t activeLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t activeChanged = PTHREAD_COND_INITIALIZER;
static BOOL active;

static void setActive(BOOL value) {
    pthread_mutex_lock(&activeLock);
    __atomic_store_n(&active, value, __ATOMIC_RELEASE);
    pthread_cond_broadcast(&activeChanged);
    pthread_mutex_unlock(&activeLock);
}
// Called from PeekMessage, which the game's message pump runs in a spin loop: four hundred
// thousand times in a single frame while it waits for a worker. Taking a mutex to read one
// flag four hundred thousand times is pure overhead in the case that is always true, so the
// flag is read atomically and the lock is only reached when the app really is in the
// background -- which is exactly when blocking is what we want.
void fnv_wait_active(void) {
    if (__atomic_load_n(&active, __ATOMIC_ACQUIRE)) return;
    pthread_mutex_lock(&activeLock);
    while (!active) pthread_cond_wait(&activeChanged, &activeLock);
    pthread_mutex_unlock(&activeLock);
}
static void onMain(dispatch_block_t work) {
    if (NSThread.isMainThread) work(); else dispatch_sync(dispatch_get_main_queue(), work);
}
CAMetalLayer *fnv_surface(id<MTLDevice> device, CGSize size) {
    onMain(^{
        screenLayer.device = device;
        screenLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        screenLayer.framebufferOnly = NO;
        screenLayer.drawableSize = size;
        screenLayer.contentsGravity = kCAGravityResizeAspect;
    });
    return screenLayer;
}
void fnv_resize_surface(CGSize size) {
    if (!screenLayer) return;
    onMain(^{ screenLayer.drawableSize = size; });
}

#ifndef FNV_PROBE
#if TARGET_OS_MACCATALYST
static NSString *exeHash(NSURL *url) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    [stream open];
    uint8_t buffer[16384]; NSInteger n;
    while ((n = [stream read:buffer maxLength:sizeof buffer]) > 0)
        CC_SHA256_Update(&hash, buffer, (CC_LONG)n);
    [stream close];
    if (n < 0) return nil;
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(bytes, &hash);
    NSMutableString *result = [NSMutableString string];
    for (size_t i=0; i<sizeof bytes; ++i) [result appendFormat:@"%02x",bytes[i]];
    return result;
}

#endif

static NSString *FNVPrefsPathForGameRoot(NSURL *root) {
    NSURL *userDir = [root URLByAppendingPathComponent:@"UserDocuments" isDirectory:YES];
    NSString *myGamesDir = [userDir.path stringByAppendingPathComponent:@"My Games/Skyrim"];
    return [myGamesDir stringByAppendingPathComponent:@"SkyrimPrefs.ini"];
}

// Skyrim reads its plugin list and INIs from the guest's LocalAppData / My Games.
// Without SkyrimLauncher we write plugins.txt ourselves, listing only the masters
// and DLC whose files are actually present, in the official load order.
static void FNVPrepareGameDirectory(NSURL *root) {
    if (!root) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *userDir = [root URLByAppendingPathComponent:@"UserDocuments" isDirectory:YES];
    NSString *localSkyrimDir = [userDir.path stringByAppendingPathComponent:@"LocalAppData/Skyrim"];
    [fm createDirectoryAtPath:localSkyrimDir withIntermediateDirectories:YES attributes:nil error:NULL];

    FNVModManager *modMgr = [FNVModManager shared];
    [modMgr configureWithGameRoot:root];

    NSString *myGamesDir = [userDir.path stringByAppendingPathComponent:@"My Games/Skyrim"];
    [fm createDirectoryAtPath:myGamesDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *prefs = [myGamesDir stringByAppendingPathComponent:@"SkyrimPrefs.ini"];
    if (![fm fileExistsAtPath:prefs]) {
        NSString *defaultPrefs = [root URLByAppendingPathComponent:@"Skyrim/SkyrimPrefs.ini"].path;
        if ([fm fileExistsAtPath:defaultPrefs]) [fm copyItemAtPath:defaultPrefs toPath:prefs error:NULL];
    }
    NSString *skyrimIni = [myGamesDir stringByAppendingPathComponent:@"Skyrim.ini"];
    if (![fm fileExistsAtPath:skyrimIni]) {
        NSString *defaultIni = [root URLByAppendingPathComponent:@"Skyrim_default.ini"].path;
        if ([fm fileExistsAtPath:defaultIni]) [fm copyItemAtPath:defaultIni toPath:skyrimIni error:NULL];
    }
    [modMgr syncPluginsTxtAndIni];
    NSString *savesDir = [myGamesDir stringByAppendingPathComponent:@"Saves"];
    [fm createDirectoryAtPath:savesDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [[FNVSteamCloud shared] configureWithGameRoot:root];
}
#endif

// ---- Mac debug keyboard -------------------------------------------------------------------
// Only for the Catalyst build, which runs in a window on the Mac for quick iteration. There is
// one pointer there, so walking and turning at once is impossible with the on-screen controls
// alone; this maps a keyboard onto the same virtual pad the overlay drives, so both paths end
// up in exactly the same place and the build under test stays the shipping one.
//
//   WASD  move            arrow keys  camera        drag right half  camera
//   Space jump            Shift sprint              C sneak
//   E     activate/accept Return accept             Esc  back / cancel
//   R     ready weapon    F shout                   Tab  journal
//   Q / X left / right trigger (menu tabs, attack and block in play)
@interface GameViewController : UIViewController
@property(nonatomic,weak) FNVGameplayTouchView *touch;
@end
@implementation GameViewController {
    NSMutableSet<NSNumber *> *_held;
}
- (BOOL)canBecomeFirstResponder { return YES; }

- (NSMutableSet<NSNumber *> *)held {
    if (!_held) _held = [NSMutableSet set];
    return _held;
}

static uint16_t fnv_key_button(long code) {
    switch (code) {
    case UIKeyboardHIDUsageKeyboardSpacebar:   return 0x8000;  // Jump
    case UIKeyboardHIDUsageKeyboardE:          return 0x1000;  // Activate / Accept
    case UIKeyboardHIDUsageKeyboardReturnOrEnter: return 0x1000;
    case UIKeyboardHIDUsageKeyboardEscape:     return 0x2000;  // Tween menu / Cancel
    case UIKeyboardHIDUsageKeyboardR:          return 0x4000;  // Ready weapon
    case UIKeyboardHIDUsageKeyboardF:          return 0x0200;  // Shout
    case UIKeyboardHIDUsageKeyboardLeftShift:  return 0x0100;  // Sprint
    case UIKeyboardHIDUsageKeyboardC:          return 0x0040;  // Sneak
    case UIKeyboardHIDUsageKeyboardTab:        return 0x0010;  // Journal
    case UIKeyboardHIDUsageKeyboardV:          return 0x0080;  // Toggle POV
    default: return 0;
    }
}

- (void)refreshAxes {
    NSSet *h = self.held;
    BOOL (^down)(long) = ^BOOL(long c){ return [h containsObject:@(c)]; };
    float mx = (down(UIKeyboardHIDUsageKeyboardD) ? 1.f : 0.f) - (down(UIKeyboardHIDUsageKeyboardA) ? 1.f : 0.f);
    float my = (down(UIKeyboardHIDUsageKeyboardW) ? 1.f : 0.f) - (down(UIKeyboardHIDUsageKeyboardS) ? 1.f : 0.f);
    float lx = (down(UIKeyboardHIDUsageKeyboardRightArrow) ? 1.f : 0.f) - (down(UIKeyboardHIDUsageKeyboardLeftArrow) ? 1.f : 0.f);
    float ly = (down(UIKeyboardHIDUsageKeyboardDownArrow) ? 1.f : 0.f) - (down(UIKeyboardHIDUsageKeyboardUpArrow) ? 1.f : 0.f);
    [self.touch setKeyMoveX:mx y:my];
    [self.touch setKeyLookX:lx y:ly];
}

- (BOOL)handleKey:(UIPress *)press down:(BOOL)down {
    if (!press.key) return NO;
    long c = (long)press.key.keyCode;
    if (down) [self.held addObject:@(c)]; else [self.held removeObject:@(c)];
    switch (c) {
    case UIKeyboardHIDUsageKeyboardW: case UIKeyboardHIDUsageKeyboardA:
    case UIKeyboardHIDUsageKeyboardS: case UIKeyboardHIDUsageKeyboardD:
    case UIKeyboardHIDUsageKeyboardUpArrow: case UIKeyboardHIDUsageKeyboardDownArrow:
    case UIKeyboardHIDUsageKeyboardLeftArrow: case UIKeyboardHIDUsageKeyboardRightArrow:
        [self refreshAxes];
        return YES;
    case UIKeyboardHIDUsageKeyboardQ: fnv_pad_trigger(0, down); return YES;
    case UIKeyboardHIDUsageKeyboardX: fnv_pad_trigger(1, down); return YES;
    default: break;
    }
    uint16_t mask = fnv_key_button(c);
    if (!mask) return NO;
    fnv_pad_button(mask, down);
    return YES;
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSMutableSet *rest = [NSMutableSet set];
    for (UIPress *p in presses) if (![self handleKey:p down:YES]) [rest addObject:p];
    if (rest.count) [super pressesBegan:rest withEvent:event];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    NSMutableSet *rest = [NSMutableSet set];
    for (UIPress *p in presses) if (![self handleKey:p down:NO]) [rest addObject:p];
    if (rest.count) [super pressesEnded:rest withEvent:event];
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *p in presses) [self handleKey:p down:NO];
    [super pressesCancelled:presses withEvent:event];
}
@end

@interface App : UIResponder <UIApplicationDelegate, UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow *window;
@property(nonatomic,strong) UILabel *status;
@property(nonatomic,strong) FNVGameplayTouchView *touch;
@property(nonatomic,strong) NSURL *gameRoot;
@property(nonatomic,strong) NSURL *logURL;
@property(nonatomic) CGSize nativeSize;
@property(nonatomic) BOOL gameStarted;
@property(nonatomic,strong) GCController *controller;
@property(nonatomic) BOOL acceptsPad;
@end
@implementation App
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    return YES;
}

// Keep GameController callbacks on the main queue and publish one complete
// XInput snapshot under the pad mutex, including when a device reconnects.
static void publishGamepad(GCExtendedGamepad *pad) {
    FNVPadState state = {0};
    if (pad) {
        state.lx = (int16_t)lround(pad.leftThumbstick.xAxis.value * 32767.0);
        state.ly = (int16_t)lround(pad.leftThumbstick.yAxis.value * 32767.0);
        state.rx = (int16_t)lround(pad.rightThumbstick.xAxis.value * 32767.0);
        state.ry = (int16_t)lround(pad.rightThumbstick.yAxis.value * 32767.0);
        state.left_trigger = (uint8_t)lround(pad.leftTrigger.value * 255.0);
        state.right_trigger = (uint8_t)lround(pad.rightTrigger.value * 255.0);
        if (pad.dpad.up.isPressed) state.buttons |= 0x0001;
        if (pad.dpad.down.isPressed) state.buttons |= 0x0002;
        if (pad.dpad.left.isPressed) state.buttons |= 0x0004;
        if (pad.dpad.right.isPressed) state.buttons |= 0x0008;
        if (pad.buttonMenu.isPressed) state.buttons |= 0x0010;
        if (pad.buttonOptions.isPressed) state.buttons |= 0x0020;
        if (pad.leftThumbstickButton.isPressed) state.buttons |= 0x0040;
        if (pad.rightThumbstickButton.isPressed) state.buttons |= 0x0080;
        if (pad.leftShoulder.isPressed) state.buttons |= 0x0100;
        if (pad.rightShoulder.isPressed) state.buttons |= 0x0200;
        if (pad.buttonA.isPressed) state.buttons |= 0x1000;
        if (pad.buttonB.isPressed) state.buttons |= 0x2000;
        if (pad.buttonX.isPressed) state.buttons |= 0x4000;
        if (pad.buttonY.isPressed) state.buttons |= 0x8000;
    }
    fnv_pad_physical_state(&state, pad != nil);
}

- (void)updateController {
    GCController *next = nil;
    if (self.acceptsPad && self.gameStarted) {
        for (GCController *candidate in GCController.controllers) {
            if (!candidate.extendedGamepad) continue;
            if (!next) next = candidate;
            if (candidate == self.controller) { next = candidate; break; }
        }
    }
    if (next == self.controller) return;
    self.controller.extendedGamepad.valueChangedHandler = nil;
    self.controller = next;
    if (next) {
        next.handlerQueue = dispatch_get_main_queue();
        __weak typeof(self) weakSelf = self;
        next.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *pad, GCControllerElement *element) {
            (void)element;
            App *owner = weakSelf;
            if (owner.acceptsPad && owner.controller.extendedGamepad == pad) publishGamepad(pad);
        };
    }
    publishGamepad(next.extendedGamepad);
}

- (void)controllerChanged:(NSNotification *)notification {
    (void)notification;
    dispatch_async(dispatch_get_main_queue(), ^{ [self updateController]; });
}

- (void)installGameViewControllerAnimated:(BOOL)animated {
    GameViewController *vc = [GameViewController new];
    MetalView *view = [[MetalView alloc] initWithFrame:self.window.bounds];
    vc.view = view;
    screenLayer = (CAMetalLayer *)view.layer;
    self.touch = [[FNVGameplayTouchView alloc] initWithFrame:view.bounds];
    self.touch.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.touch.movementChanged = ^(float x, float y){ fnv_move(x,y); };
    self.touch.lookChanged = ^(float x, float y){ fnv_pad_look(x,y); };
    [view addSubview:self.touch];
    vc.touch = self.touch;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(controllerChanged:) name:GCControllerDidConnectNotification object:nil];
    [nc addObserver:self selector:@selector(controllerChanged:) name:GCControllerDidDisconnectNotification object:nil];
    [self updateController];
    FNVSettingsInstall(vc, self.touch);
    self.status = [UILabel new];
    self.status.numberOfLines = 0; self.status.textColor = UIColor.whiteColor;
    self.status.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.5];
    self.status.font = [UIFont systemFontOfSize:15]; self.status.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.status];
    [NSLayoutConstraint activateConstraints:@[
        [self.status.leadingAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [self.status.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.status.trailingAnchor constraintLessThanOrEqualToAnchor:view.safeAreaLayoutGuide.trailingAnchor constant:-8]]];
    if (animated && self.window.rootViewController) {
        [UIView transitionWithView:self.window
                          duration:0.25
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{ self.window.rootViewController = vc; }
                        completion:nil];
    } else {
        self.window.rootViewController = vc;
    }
    [self.window makeKeyAndVisible];
}

#ifndef FNV_PROBE
- (void)installSteamCloudConflictHandler {
    __weak typeof(self) weakSelf = self;
    [FNVSteamCloud shared].conflictHandler = ^(NSArray<FNVSteamCloudConflictItem *> *conflicts,
                                               void (^decision)(FNVSteamCloudConflictResolution)) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.gameStarted || !s.window ||
            UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
            decision(FNVSteamCloudConflictSkip);
            return;
        }

        UIViewController *presenter = s.window.rootViewController;
        while (presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed) {
            presenter = presenter.presentedViewController;
        }
        if (!presenter || presenter.viewIfLoaded.window == nil) {
            decision(FNVSteamCloudConflictSkip);
            return;
        }

        NSMutableArray<NSString *> *names = [NSMutableArray array];
        uint64_t newestLocal = 0, newestCloud = 0;
        for (FNVSteamCloudConflictItem *c in conflicts) {
            if (names.count < 3 && c.basename.length) [names addObject:c.basename];
            if (c.localTimestamp > newestLocal) newestLocal = c.localTimestamp;
            if (c.cloudTimestamp > newestCloud) newestCloud = c.cloudTimestamp;
        }
        NSString *listStr = [names componentsJoinedByString:@", "];
        if (conflicts.count > 3) {
            listStr = [NSString stringWithFormat:@"%@, and %lu more", listStr, (unsigned long)(conflicts.count - 3)];
        }

        NSDateFormatter *df = [NSDateFormatter new];
        df.dateStyle = NSDateFormatterMediumStyle;
        df.timeStyle = NSDateFormatterShortStyle;
        NSString *localDateStr = newestLocal > 0
            ? [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)newestLocal]]
            : @"unknown";
        NSString *cloudDateStr = newestCloud > 0
            ? [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)newestCloud]]
            : @"unknown";

        NSString *msg = [NSString stringWithFormat:
            @"%lu save file%@ differ%@ between this device and Steam Cloud (%@).\n\n"
            @"This Device: %@\nSteam Cloud: %@\n\n"
            @"Nothing has been overwritten yet. Choose which saves to keep:",
            (unsigned long)conflicts.count,
            conflicts.count == 1 ? @"" : @"s",
            conflicts.count == 1 ? @"s" : @"",
            listStr,
            localDateStr,
            cloudDateStr];

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Steam Cloud Save Conflict"
                                                                       message:msg
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Keep Device Saves (Upload)"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            (void)a;
            decision(FNVSteamCloudConflictKeepDevice);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Use Steam Cloud Saves (Download)"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *a) {
            (void)a;
            decision(FNVSteamCloudConflictUseCloud);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Don't Sync"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction *a) {
            (void)a;
            decision(FNVSteamCloudConflictSkip);
        }]];
        [presenter presentViewController:alert animated:YES completion:nil];
    };
}

- (BOOL)startValidatedGame {
    if (self.gameStarted) return YES;
    NSURL *root = self.gameRoot;
    NSURL *log = self.logURL;
    if (chdir(root.fileSystemRepresentation)) {
        fprintf(stderr, "[launcher] cannot enter the game directory\n");
        return NO;
    }
    FNVPrepareGameDirectory(root);
    if (![[FNVModManager shared] applyToVFS]) {
        fprintf(stderr, "[launcher] could not mount all enabled mods\n");
        return NO;
    }
    [FNVSteamCloud shared].gameRunning = YES;
    self.gameStarted = YES;
    [self installGameViewControllerAnimated:(self.window.rootViewController != nil)];
    setenv("SKYRIM_ROOT", root.fileSystemRepresentation, 1);
    setenv("FNV_ROOT", root.fileSystemRepresentation, 1);
    fnv_use_analog(1);

    NSString *prefs = FNVPrefsPathForGameRoot(root);
    FNVSettingsConfigureDisplay(self.nativeSize, prefs, root.path);
    fprintf(stderr, "[display] render %ux%u -> output %ux%u\n",
            fnv_display_width(), fnv_display_height(), fnv_output_width(), fnv_output_height());
    fnv_audio_start();
    self.status.text = nil;

    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            fnv_wait_active();
            extern int fnv_run_game(int, char **);
            char *argv[] = {"skyrim-ios", "TESV.exe", NULL};
            int rc = fnv_run_game(2, argv);
            // A verbose trace can be hundreds of MiB. Keep diagnostic memory bounded.
            NSString *failureDetail = nil;
            FILE *fp = rc ? fopen(log.fileSystemRepresentation, "rb") : NULL;
            if (fp) {
                if (fseeko(fp, -65536, SEEK_END) != 0) rewind(fp);
                char line[1024];
                while (fgets(line, sizeof line, fp)) {
                    if (!strncmp(line, "[host] TRAP", 11) || !strncmp(line, "[loader] ", 9) ||
                        !strncmp(line, "[metal] initialization failed", 29))
                        failureDetail = [NSString stringWithUTF8String:line];
                }
                fclose(fp);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                self.status.text = failureDetail ?: [NSString stringWithFormat:@"Host returned %d. See Documents/fnv.log.",rc];
            });
        }
    }];
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];
    return YES;
}

- (void)launchGame {
    FNVLauncherViewController *launcher = (id)self.window.rootViewController;
    if (self.gameStarted || ![launcher isKindOfClass:FNVLauncherViewController.class] ||
        !launcher.view.userInteractionEnabled) return;
    launcher.view.userInteractionEnabled = NO;
    UIButtonConfiguration *progress = launcher.playButton.configuration;
    progress.showsActivityIndicator = YES;
    launcher.playButton.configuration = progress;
    NSURL *root = self.gameRoot;
    NSString *expected = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVExecutableSHA256"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FNVLauncherGameState state = FNVLauncherInspectGameRoot(root, expected, NULL);
        if (state == FNVLauncherGameStateReady) {
            // Stop new downloads and drain any local replacement before the guest can save.
            [FNVSteamCloud shared].gameRunning = YES;
            FNVBackupLatestSave(root);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            launcher.view.userInteractionEnabled = YES;
            progress.showsActivityIndicator = NO;
            launcher.playButton.configuration = progress;
            if (self.gameStarted) return;
            if (launcher != self.window.rootViewController || launcher.presentedViewController) {
                [FNVSteamCloud shared].gameRunning = NO;
                return;
            }
            if (state != FNVLauncherGameStateReady) {
                [launcher refreshGameState];
                return;
            }
            if (![self startValidatedGame]) {
                [FNVSteamCloud shared].gameRunning = NO;
                UIAlertController *error = [UIAlertController alertControllerWithTitle:@"Could not open Skyrim"
                    message:@"Check the Skyrim folder and enabled mods. See Documents/fnv.log for details."
                    preferredStyle:UIAlertControllerStyleAlert];
                [error addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                [launcher presentViewController:error animated:YES completion:nil];
            }
        });
    });
}
#endif

// iPadOS 26+ terminates apps that still drive the window from the application
// delegate (EXC_BREAKPOINT in ___UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption),
// so the window is created here, owned by the connecting window scene.
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.frame = windowScene.coordinateSpace.bounds;

    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *log = [docs URLByAppendingPathComponent:@"fnv.log"];
    self.logURL = log;
    freopen(log.fileSystemRepresentation, "w", stderr); setvbuf(stderr, NULL, _IONBF, 0);
    FNVApplyEnvFile(docs);
    NSString *revision=[NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVBuildSourceCommit"]?:@"unknown";
    NSString *buildVersion=[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"]?:@"unknown";
    id optValue = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVCompilerOptimization"];
    NSString *optimization = [optValue isKindOfClass:NSString.class] ? optValue : @"unknown";
    id traceValue = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVGuestCallTraceEnabled"];
    BOOL callTrace = [traceValue respondsToSelector:@selector(boolValue)] && [traceValue boolValue];
    fprintf(stderr, "[build] source=%s version=%s call_trace=%d opt=%s\n",
            revision.UTF8String, buildVersion.UTF8String, (int)callTrace, optimization.UTF8String);
    CGSize native = windowScene.screen.nativeBounds.size;
    self.nativeSize = native;
    fnv_display_configure((unsigned)native.width,(unsigned)native.height);
    fnv_display_set_refresh((int)windowScene.screen.maximumFramesPerSecond);

#ifdef FNV_PROBE
    self.gameStarted = YES;
    [self installGameViewControllerAnimated:NO];
    fnv_use_analog(1);
    self.status.text = @"Input / Metal probe · Swipe right half to change red and green. Hold left stick to change blue.";
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            fnv_wait_active();
            extern int fnv_probe(unsigned);
            int rc = fnv_probe(0);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.status.text = [NSString stringWithFormat:@"Host returned %d. See Documents/fnv.log.",rc];
            });
        }
    }];
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];
#else
    // --- Skyrim (32-bit LE, TESV.exe 1.9.32.0.8) -----------------------------
    // A pre-set SKYRIM_ROOT wins, which is how the Mac Catalyst debug build points straight
    // at the game data already installed on this machine instead of needing its own copy.
    const char *envRoot = getenv("SKYRIM_ROOT");
    NSURL *root = (envRoot && *envRoot) ? [NSURL fileURLWithPath:[NSString stringWithUTF8String:envRoot]]
                                        : [docs URLByAppendingPathComponent:@"Skyrim" isDirectory:YES];
    self.gameRoot = root;
    NSString *expected = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVExecutableSHA256"];

    const char *skip = getenv("SKYRIM_SKIP_LAUNCHER");
    if (skip && strcmp(skip, "1") == 0 &&
        FNVLauncherInspectGameRoot(root, expected, NULL) == FNVLauncherGameStateReady &&
        [self startValidatedGame]) {
        return;
    }

    [self installSteamCloudConflictHandler];

    __weak typeof(self) weakSelf = self;
    FNVLauncherViewController *launcher =
        [[FNVLauncherViewController alloc] initWithGameRoot:root
                                          expectedExeSHA256:expected
                                            prepareCallback:^(NSURL *readyRoot) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        FNVPrepareGameDirectory(readyRoot);
        // Mount once after the final mod selection at Play.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!s.gameStarted) [[FNVSteamCloud shared] syncNowWithCompletion:nil];
        });
        FNVSettingsPrepareLauncher(s.nativeSize, FNVPrefsPathForGameRoot(readyRoot), readyRoot.path);
    } playCallback:^{
        [weakSelf launchGame];
    }];
    self.window.rootViewController = launcher;
    [self.window makeKeyAndVisible];
#endif
}
- (void)sceneWillResignActive:(UIScene *)scene {
    self.acceptsPad = NO;
    [self updateController];
    if (self.gameStarted) {
        if ([self.window.rootViewController isKindOfClass:GameViewController.class]) {
            [((GameViewController *)self.window.rootViewController).held removeAllObjects];
        }
        [self.touch resetTouches];
#ifndef FNV_PROBE
        fnv_media_active(0);
        for (int i=0; i<2; ++i) input_mouse_button(i, 0);
        int keys[] = {0xc8,0xd0,0x1c,0x01,0x12,0x0f};
        for (unsigned i=0; i<sizeof keys/sizeof keys[0]; ++i) input_key(keys[i],0);
#endif
    }
    setActive(NO);
}
// Off the screen, so a second spent writing the pipeline archive costs the player nothing.
// Resign-active would be too early: it also fires for a notification banner or a swipe at
// Control Centre, and those are moments the game is still visible in.
- (void)sceneDidEnterBackground:(UIScene *)scene {
    (void)scene;
    if (self.gameStarted) {
        d3d_save_pipeline_cache();
#ifndef FNV_PROBE
        [[FNVSteamCloud shared] syncWithBackgroundTask];
#endif
    }
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    self.acceptsPad = YES;
    [self updateController];
#ifndef FNV_PROBE
    if (self.gameStarted) fnv_media_active(1);
#endif
    setActive(YES);
}
#ifndef FNV_PROBE
- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    (void)scene;
    if (self.gameStarted || !self.gameRoot || !self.window.rootViewController) return;
    for (UIOpenURLContext *ctx in URLContexts) {
        NSURL *url = ctx.URL;
        if ([url.scheme caseInsensitiveCompare:@"nxm"] != NSOrderedSame) continue;
        UIViewController *top = self.window.rootViewController;
        while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
            top = top.presentedViewController;
        }
        if ([top isKindOfClass:UINavigationController.class]) {
            UIViewController *rootVC = ((UINavigationController *)top).viewControllers.firstObject;
            if ([rootVC isKindOfClass:FNVModOrganizerViewController.class]) {
                [(FNVModOrganizerViewController *)rootVC handleIncomingNXMURL:url];
                return;
            }
        }
        FNVModOrganizerViewController *mods = [[FNVModOrganizerViewController alloc] initWithGameRoot:self.gameRoot];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:mods];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        [self.window.rootViewController presentViewController:nav animated:YES completion:^{
            [mods handleIncomingNXMURL:url];
        }];
        return;
    }
}
#endif
@end

#if TARGET_OS_MACCATALYST && !defined(FNV_PROBE)
static int runHeadlessCatalyst(void) {
    setenv("FNV_HEADLESS", "1", 1);

    const char *envRoot = getenv("SKYRIM_ROOT");
    if (!envRoot || !envRoot[0]) envRoot = getenv("FNV_ROOT");
    NSURL *root = nil;
    if (envRoot && envRoot[0]) {
        root = [NSURL fileURLWithPath:[NSString stringWithUTF8String:envRoot]];
    } else {
        NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        root = [docs URLByAppendingPathComponent:@"Skyrim" isDirectory:YES];
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *exe = [root URLByAppendingPathComponent:@"TESV.exe"];
    if (![fm fileExistsAtPath:[root URLByAppendingPathComponent:@"Data/Skyrim.esm"].path] ||
        ![fm fileExistsAtPath:exe.path]) {
        fprintf(stderr, "[headless] missing TESV.exe or Data/Skyrim.esm under %s\n", root.fileSystemRepresentation);
        return 2;
    }
    if (chdir(root.fileSystemRepresentation) != 0) {
        fprintf(stderr, "[headless] chdir failed for %s\n", root.fileSystemRepresentation);
        return 2;
    }

    const char *logStderr = getenv("SKYRIM_LOG_STDERR");
    if (!logStderr || strcmp(logStderr, "1") != 0) {
        NSURL *log = [root URLByAppendingPathComponent:@"fnv.log"];
        freopen(log.fileSystemRepresentation, "w", stderr);
        setvbuf(stderr, NULL, _IONBF, 0);
    }

    setenv("SKYRIM_ROOT", root.fileSystemRepresentation, 1);
    setenv("FNV_ROOT", root.fileSystemRepresentation, 1);
    FNVApplyEnvFile(root);

    NSString *expected = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVExecutableSHA256"];
    if (expected.length && ![expected isEqualToString:exeHash(exe)]) {
        fprintf(stderr, "[headless] TESV.exe hash mismatch under %s\n", root.fileSystemRepresentation);
        return 3;
    }

    NSString *revision = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVBuildSourceCommit"] ?: @"unknown";
    NSString *buildVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown";
    id optValue = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVCompilerOptimization"];
    NSString *optimization = [optValue isKindOfClass:NSString.class] ? optValue : @"unknown";
    id traceValue = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVGuestCallTraceEnabled"];
    BOOL callTrace = [traceValue respondsToSelector:@selector(boolValue)] && [traceValue boolValue];
    fprintf(stderr, "[build] source=%s version=%s call_trace=%d opt=%s (headless)\n",
            revision.UTF8String, buildVersion.UTF8String, (int)callTrace, optimization.UTF8String);

    CGSize headlessSize = CGSizeMake(1280, 720);
    fnv_display_configure((unsigned)headlessSize.width, (unsigned)headlessSize.height);
    fnv_use_analog(1);
    setActive(YES);

    FNVPrepareGameDirectory(root);
    if (![[FNVModManager shared] applyToVFS]) return 4;

    NSString *prefs = FNVPrefsPathForGameRoot(root);
    FNVSettingsConfigureDisplay(headlessSize, prefs, root.path);
    fprintf(stderr, "[display] render %ux%u -> output %ux%u (headless)\n",
            fnv_display_width(), fnv_display_height(), fnv_output_width(), fnv_output_height());

    dispatch_semaphore_t doneSem = dispatch_semaphore_create(0);
    __block int gameRc = 0;
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            extern int fnv_run_game(int, char **);
            char *gameArgv[] = {"skyrim-ios", "TESV.exe", NULL};
            gameRc = fnv_run_game(2, gameArgv);
            dispatch_semaphore_signal(doneSem);
        }
    }];
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];

    while (dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
        }
    }
    return gameRc;
}
#endif

int main(int argc, char **argv) {
#if TARGET_OS_MACCATALYST && !defined(FNV_PROBE)
    const char *hl = getenv("SKYRIM_HEADLESS");
    if (!hl || !hl[0]) hl = getenv("FNV_HEADLESS");
    if (hl && hl[0] && strcmp(hl, "0") != 0) {
        @autoreleasepool { return runHeadlessCatalyst(); }
    }
#endif
    @autoreleasepool { return UIApplicationMain(argc,argv,nil,NSStringFromClass(App.class)); }
}
