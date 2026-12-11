#import "FNVSettings.h"
#import "FNVSettingsViewController.h"
#import "FNVLayoutEditorController.h"
#import "FNVLayoutStore.h"
#import "FNVGameplayTouchView.h"

// Glue between the settings screens and the running game. It owns the Settings button, applies
// the saved settings to the overlay, and decides when the overlay is on screen at all. It
// lives outside FNVGameplayTouchView on purpose: that file is the overlay's hot path and under
// constant change, and everything here can be done from its public properties and from
// -isMenuOpen.
//
// How the settings screen is opened
// ---------------------------------
// A Settings button, top right, shown ONLY while the game is in a menu or on the frontend
// (-isMenuOpen: the overlay's three-state mode driven by the game's own memory). It is not
// on screen during play, so it cannot be hit in a fight, and a mis-tap in a menu costs one
// dismiss rather than a life.
//
// The alternatives, and why not:
//   * A gesture. Anything that needs more fingers collides with a real fight: stick, camera,
//     attack and block are four contacts before a finger is spare. A gesture is also invisible,
//     and the player who most needs settings is the one who has not read the docs. The overlay
//     has no gestures at all now; the one it had, three fingers for the keyboard, fired the
//     moment a third touch began and was taken out for the first of those reasons.
//   * A button in the gameplay layout. Exactly the accident to avoid.
//   * A long press on Menu. Hidden again, and it makes the one button that must always work
//     instantly into one that waits.
// Menu in play already opens the Tween menu, which is a menu, so the button appears there:
// two taps from anywhere in the game, none of them in the middle of combat, and on first
// launch it is sitting on the main menu, the calmest screen there is.
//
// The button stays available when the controls are set to Never. Someone who hid them for a
// gamepad must still be able to bring them back, and the pill is separate from the overlay,
// so it does not depend on it.

static const NSTimeInterval kPollInterval = 0.1;

@interface FNVSettingsCoordinator : NSObject
@end

@implementation FNVSettingsCoordinator {
    __weak UIViewController *_host;
    __weak FNVGameplayTouchView *_touch;
    UIButton *_entry;
    NSTimer *_poll;
    BOOL _presented;        // the settings sheet or the editor is up
    BOOL _editing;          // the editor is up, and the real overlay must stay hidden
}

- (instancetype)initWithHost:(UIViewController *)host touch:(FNVGameplayTouchView *)touch {
    self = [super init];
    if (!self) return self;
    _host = host; _touch = touch;
    [self buildEntry];
    [self applySettings];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(settingsChanged) name:FNVSettingsDidChangeNotification object:nil];
    // The overlay lays itself out only when told to, and the store knows nothing about views.
    [nc addObserver:self selector:@selector(layoutChanged) name:FNVLayoutDidChangeNotification object:nil];

    // Polled rather than observed: whether a gamepad is connected and whether a menu is open
    // are plain C reads with no change notification, and ten checks a second of two integers
    // costs nothing next to the frame the game is already drawing.
    _poll = [NSTimer timerWithTimeInterval:kPollInterval target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_poll forMode:NSRunLoopCommonModes];
    [self tick];
    return self;
}

- (void)buildEntry {
    UIViewController *host = _host;
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = @"Settings";
    cfg.image = [UIImage systemImageNamed:@"gearshape.fill"];
    cfg.imagePadding = 6;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.baseBackgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(10, 16, 10, 16);
    _entry = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    _entry.layer.cornerRadius = 22;
    _entry.layer.borderWidth = 1.5;
    _entry.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.42].CGColor;
    _entry.accessibilityLabel = @"Settings";
    _entry.hidden = YES;
    _entry.translatesAutoresizingMaskIntoConstraints = NO;
    [_entry addTarget:self action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    [host.view addSubview:_entry];
    UILayoutGuide *g = host.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_entry.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
        [_entry.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_entry.heightAnchor constraintEqualToConstant:44],
    ]];
}

// ---- applying -----------------------------------------------------------------------------
- (void)applySettings {
    FNVGameplayTouchView *t = _touch; FNVSettings *s = FNVSettings.shared;
    if (!t) return;
    t.controlScale = s.controlScale;
    t.controlOpacity = s.controlOpacity;
    t.lookGain = s.lookGain;
    t.hapticLevel = s.hapticLevel;
    t.swipeCamera = s.swipeCamera;
    t.movementDeadZone = s.movementDeadZone;
    t.movementRadius = s.movementRadius;
    [t setNeedsLayout];
}

- (void)settingsChanged { [self applySettings]; [self tick]; }
- (void)layoutChanged { [_touch setNeedsLayout]; }

- (void)tick {
    FNVGameplayTouchView *t = _touch;
    if (!t) return;
    // The overlay is hidden, not just faded: a hidden view takes no touches, so with the
    // controls off a finger on the glass sends nothing to the game. Its own frame tick keeps
    // running, so the menu state below stays current while it is out of sight.
    BOOL want = FNVSettings.shared.overlayWanted && !_editing;
    if (t.hidden == want) {
        t.hidden = !want;
        if (!want) [t resetTouches];     // nothing may stay held down behind a hidden overlay
    }
    _entry.hidden = !(t.isMenuOpen && !_presented);
}

// ---- presenting ---------------------------------------------------------------------------
- (void)openSettings {
    UIViewController *host = _host;
    // The button lingers up to one poll after a menu closes. Do not let that late tap open a
    // sheet in the middle of play.
    if (!host || _presented || host.presentedViewController || !_touch.isMenuOpen) return;
    _presented = YES;
    [_touch resetTouches];
    [self tick];

    FNVSettingsViewController *vc = [[FNVSettingsViewController alloc] initWithMode:FNVSettingsModeInGame];
    __weak typeof(self) weak = self;
    vc.onDismiss = ^{ [weak finishPresenting]; };
    vc.onEditLayout = ^{ [weak openEditor]; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [host presentViewController:nav animated:YES completion:nil];
}

// Nothing of ours is on screen any more: the Settings button may return and the overlay is
// restored on the next tick.
- (void)finishPresenting {
    _editing = NO;
    _presented = NO;
    [self tick];
}

- (void)openEditor {
    UIViewController *host = _host;
    if (!host) return;
    // Presenting while the sheet is still on its way out is silently dropped by UIKit, so
    // the editor goes up from the completion handler.
    [host dismissViewControllerAnimated:YES completion:^{
        self->_editing = YES;
        [self tick];                     // hides the real overlay: the editor draws its own
        FNVLayoutEditorController *ed = [FNVLayoutEditorController new];
        ed.layoutSet = FNVLayoutSetPlay;
        __weak typeof(self) weak = self;
        ed.onDone = ^{
            // Back to the settings screen it was opened from, as a person leaving a sub-page
            // expects, with the overlay restored beneath it.
            [host dismissViewControllerAnimated:YES completion:^{
                [weak finishPresenting];
                [weak openSettings];
            }];
        };
        [host presentViewController:ed animated:YES completion:nil];
    }];
}
@end

void FNVSettingsInstall(UIViewController *host, FNVGameplayTouchView *touch) {
    static FNVSettingsCoordinator *keep;     // lives as long as the app does
    keep = [[FNVSettingsCoordinator alloc] initWithHost:host touch:touch];
    (void)keep;
}
