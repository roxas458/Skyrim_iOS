#import "FNVGameplayTouchView.h"
#import "FNVTouchMath.h"
#import "FNVTouchLayout.h"
#import "FNVHUDPolicy.h"
#import "FNVLayoutStore.h"
#import "FNVTextEntry.h"
#include "input.h"
#include "load_screen.h"
#include "FNVPad.h"
#include "FNVDisplay.h"
#import <QuartzCore/QuartzCore.h>
#include <stdio.h>

// On-screen control. Not a UIButton: buttons swallow touches, and the camera has to be able
// to keep turning when a finger lands next to a control rather than on it.
@interface FNVControlView : UIView
@property (nonatomic) NSInteger index;
@property (nonatomic, strong) UILabel *caption;
@property (nonatomic, strong) UIImageView *glyph;
@property (nonatomic, copy) NSString *glyphName;
@property (nonatomic, strong) NSArray<UILabel *> *arrows;   // d-pad only: up, down, left, right
@end
@implementation FNVControlView @end

@interface FNVGameplayTouchView () <UIKeyInput>
@end

@implementation FNVGameplayTouchView {
    UITouch *_moveTouch;
    UITouch *_lookTouch;
    UITouch *_dragTouch;
    BOOL _primaryUsesTrigger;
    UIImpactFeedbackGenerator *_haptic;
    double _lastHaptic;
    NSMapTable *_pressOrigins;      // touch -> original location for action drags
    FNVSwipe _swipe;
    NSMapTable *_pressed;            // UITouch -> boxed control index
    CGPoint _moveOrigin, _lookOrigin;
    CGRect _moveZone;                // where a touch takes hold of the stick, from the layout resolver
    CGFloat _moveRadius;             // the ring's radius and the distance to full speed, same source
    CGVector _lookDeflect;
    NSMutableArray<FNVControlView *> *_controls;
    UIView *_stickRing, *_stickThumb;
    CADisplayLink *_tick;
    FNVTextEntry _textEntry;  // follows the game's text-field count; see -followTextField
    int _textSeen;            // the last reading of that count, 2 until there has been one: for the log
    BOOL _raiseFailLogged;    // one line per field that could not get the keyboard, not one per retry
    BOOL _weaponDrawn;
    uint8_t _gameMode;        // 0 while playing; otherwise FNVModeMenu or FNVModeFrontend
    uint32_t _latched;        // bit per control: toggle buttons that are currently on
    uint8_t _pendingMode; int _pendingTicks;   // see onTick: the overlay settles before it switches
    CFTimeInterval _menuRequestedAt;           // Journal/Menu/Wait pressed in play: bypasses low-draw load hold
    CGVector _keyMove, _keyLook;
    uint16_t _dpadMask;
}

// The camera reaches full deflection this far from where the finger landed.
static const CGFloat kLookRadius = 70.0;
static const CGFloat kLookDeadZone = 7.0;

// SF Symbols are rendered locally by UIKit; no game art or external assets.
static NSString *HUDSymbol(const FNVControl *c, BOOL drawn, uint8_t mode) {
    if (c->kind == FNVControlPrimary) return mode ? @"checkmark" : drawn ? @"flame" : @"hand.tap";
    if (!strcmp(c->id,"lhand")) return @"hand.raised";
    if (!strcmp(c->id,"interact")) return @"hand.tap";
    if (!strcmp(c->id,"weapon")) return drawn ? @"arrow.down.to.line" : @"arrow.up.to.line";
    if (!strcmp(c->id,"jump")) return @"arrow.up";
    if (!strcmp(c->id,"sneak")) return @"arrow.down";
    if (!strcmp(c->id,"sprint")) return @"forward.fill";
    if (!strcmp(c->id,"shout")) return @"waveform";
    if (!strcmp(c->id,"pov")) return @"eye";
    if (!strcmp(c->id,"favorites")) return @"star.fill";
    if (!strcmp(c->id,"journal")) return @"book";
    if (!strcmp(c->id,"stats")) return mode ? @"chevron.backward" : @"line.3.horizontal";
    return nil; // retain explicit labels for menu tabs and character creation
}


- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return self;
    self.multipleTouchEnabled = YES;
    self.opaque = NO;
    self.backgroundColor = UIColor.clearColor;
    _lookGain = 1.0;
    _hapticLevel = 1;
    _lastHaptic = -1;
    _swipeCamera = YES;
    _movementDeadZone = 0.08;
    _movementRadius = 62.0;
    _moveRadius = _movementRadius;
    _moveZone = CGRectMake(0, 0, frame.size.width * FNV_STICK_ZONE_FRACTION, frame.size.height);
    _controlScale = 1.0;
    _controlOpacity = 1.0;
    _pressed = [NSMapTable strongToStrongObjectsMapTable];
    _pressOrigins = [NSMapTable strongToStrongObjectsMapTable];
    _controls = [NSMutableArray array];
    _textSeen = 2;

#ifndef FNV_PROBE
    for (NSUInteger i = 0; i < kFNVControlCount; i++) {
        const FNVControl *c = &kFNVControls[i];
        FNVControlView *v = [FNVControlView new];
        v.index = (NSInteger)i;
        v.userInteractionEnabled = NO;
        v.layer.borderWidth = 1.0;
        v.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.42].CGColor;
        v.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.20];
        if (c->kind == FNVControlDPad) {
            NSMutableArray *arrows = [NSMutableArray array];
            for (NSString *glyph in @[@"\u25B2", @"\u25BC", @"\u25C0", @"\u25B6"]) {
                UILabel *a = [UILabel new];
                a.text = glyph; a.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.75];
                a.textAlignment = NSTextAlignmentCenter;
                [v addSubview:a]; [arrows addObject:a];
            }
            v.arrows = arrows;
            [self addSubview:v];
            [_controls addObject:v];
            continue;
        }
        UILabel *l = [UILabel new];
        l.text = [NSString stringWithUTF8String:c->label];
        l.textColor = UIColor.whiteColor;
        l.textAlignment = NSTextAlignmentCenter;
        l.adjustsFontSizeToFitWidth = YES;
        l.minimumScaleFactor = 0.65;
        l.layer.shadowColor=UIColor.blackColor.CGColor;
        l.layer.shadowOpacity=0.85;
        l.layer.shadowRadius=1.5;
        l.layer.shadowOffset=CGSizeMake(0,1);
        [v addSubview:l];
        v.caption = l;
        v.glyph = [[UIImageView alloc] initWithFrame:CGRectZero];
        v.glyph.contentMode = UIViewContentModeScaleAspectFit;
        v.glyph.tintColor = [UIColor.whiteColor colorWithAlphaComponent:0.94];
        [v addSubview:v.glyph];
        [self addSubview:v];
        [_controls addObject:v];
    }
#endif

    _stickRing = [UIView new]; _stickThumb = [UIView new];
    for (UIView *v in @[_stickRing, _stickThumb]) {
        v.userInteractionEnabled = NO;
        v.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.45].CGColor;
        v.layer.borderWidth = 1.5;
        v.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.12];
        [self addSubview:v];
    }

    _stickThumb.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.19];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(willResign:)
        name:UIApplicationWillResignActiveNotification object:nil];
    return self;
}

// CADisplayLink retains its target. Stop it when this overlay leaves the
// window so that an old view cannot keep publishing input over its successor.
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && !_tick) {
        _tick = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick)];
        [_tick addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } else if (!self.window && _tick) {
        [_tick invalidate];
        _tick = nil;
        [self resetTouches];
    }
}

// Where the game's picture actually sits inside the view. The Metal layer is set to
// kCAGravityResizeAspect, so a window whose shape differs from the render target gets bars
// rather than a stretched image -- on the Mac debug window that is 83 pt top and bottom. A
// control that has to line up with something the game draws must be placed inside this
// rectangle, not inside the view, or it drifts by the height of those bars.
- (CGRect)imageRect {
    CGRect b = self.bounds;
    unsigned ow = fnv_output_width(), oh = fnv_output_height();
    if (!ow || !oh || b.size.width <= 0 || b.size.height <= 0) return b;
    CGFloat aspect = (CGFloat)ow / (CGFloat)oh;
    CGFloat iw = b.size.width, ih = iw / aspect;
    if (ih > b.size.height) { ih = b.size.height; iw = ih * aspect; }
    return CGRectMake(b.origin.x + (b.size.width - iw) / 2,
                      b.origin.y + (b.size.height - ih) / 2, iw, ih);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect img = [self imageRect];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    static BOOL logged = NO;
    if (!logged && w > 1 && h > 1) {
        logged = YES;
        fprintf(stderr, "[overlay] view %.0fx%.0f pt, image %.0fx%.0f at %.0f,%.0f, output %ux%u\n",
                w, h, img.size.width, img.size.height, img.origin.x, img.origin.y,
                fnv_output_width(), fnv_output_height());
    }
    CGFloat s = MAX(0.6, MIN(1.6, self.controlScale));
    FNVLayoutSpace space = { UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets), img, s, self.movementRadius };

    for (FNVControlView *v in _controls) {
        const FNVControl *c = &kFNVControls[v.index];
        if (c->kind == FNVControlStick) { v.hidden = YES; continue; }   // the ring below is its view
        uint8_t mode = _gameMode ? _gameMode : (_weaponDrawn ? FNVModeDrawn : FNVModeSheathed);
        BOOL wasHidden = v.hidden;
        v.hidden = !(c->modes & mode);
        if (c->kind == FNVControlPrimary)
            v.caption.text = (_gameMode & FNVModeDialogue) ? @"Reply" : _gameMode ? @"Accept" : (_weaponDrawn ? @"Attack" : @"Interact");
        else if (c->mask == 0x2000 && c->kind == FNVControlButton)
            v.caption.text = (_gameMode & FNVModeDialogue) ? @"Exit"
                           : _gameMode ? @"Back" : @"Menu";
        else if (c->mask == 0x4000 && c->kind == FNVControlButton && (c->modes & FNVModePlay))
            v.caption.text = _weaponDrawn ? @"Sheathe" : @"Draw";   // the menu copy stays "X"
        else if (c->kind == FNVControlTriggerLeft && c->fx == 0)
            v.caption.text = [self leftHandLabel];
        // Table position and size, then the player's overrides on top (FNVLayoutStore.h).
        FNVPlacement place = FNVLayoutResolve(c, FNVLayoutSetForMode(mode), space);
        v.hidden = v.hidden || place.hidden;
        CGFloat rad = place.radius;
        v.bounds = CGRectMake(0, 0, rad * 2, rad * 2);
        v.center = place.center;
        v.layer.cornerRadius = rad;
        v.alpha = MAX(0.15,self.controlOpacity * [FNVLayoutStore.shared opacityForControl:c inSet:FNVLayoutSetForMode(mode)]);
        // Hide immediately for correct hit testing; only newly visible controls fade in.
        // Respect Reduce Motion and avoid animating offscreen test/layout passes.
        if (v.hidden) [v.layer removeAnimationForKey:@"hud.appear"];
        else if (wasHidden && self.window && !UIAccessibilityIsReduceMotionEnabled()) {
            CABasicAnimation *fade=[CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue=@0;fade.toValue=@(v.alpha);fade.duration=0.15;
            [v.layer addAnimation:fade forKey:@"hud.appear"];
        }
        if (v.arrows) {
            CGFloat g = rad * 0.52, box = rad * 0.52;
            CGPoint at[4] = {{0, -g}, {0, g}, {-g, 0}, {g, 0}};
            for (NSUInteger a = 0; a < 4; a++) {
                UILabel *lab = v.arrows[a];
                lab.font = [UIFont systemFontOfSize:MAX(10.0, rad * 0.26)];
                lab.bounds = CGRectMake(0, 0, box * 2, box);
                lab.center = CGPointMake(rad + at[a].x, rad + at[a].y);
            }
            continue;
        }
        NSString *symbol = HUDSymbol(c, _weaponDrawn, _gameMode);
        if (symbol != v.glyphName && ![symbol isEqualToString:v.glyphName]) {
            v.glyphName=symbol;
            v.glyph.image=symbol?[UIImage systemImageNamed:symbol]:nil;
        }
        UIImage *image=v.glyph.image;
        v.glyph.hidden = !image;
        if (image) {
            CGFloat d = rad * 0.80;
            v.glyph.frame = CGRectMake(rad - d/2, rad * 0.25, d, d);
            v.caption.frame = CGRectMake(3, rad * 1.14, MAX(1, rad * 2 - 6), rad * 0.55);
        } else {
            v.caption.frame = CGRectInset(v.bounds, 4, MAX(0, rad - 11));
        }
        v.caption.font = [UIFont systemFontOfSize:MAX(9.0, rad * 0.30) weight:UIFontWeightSemibold];
    }

    // The stick is an entry in the control table like the buttons, so where its ring rests, how
    // big it is and which part of the screen takes hold of it come out of the same resolver the
    // layout editor draws with. Up and in from the very corner by default: a thumb resting on
    // the bottom-left edge of a tablet cannot reach past the bezel, and the corner is also where
    // a hand grips the slate. The ring is positioned from the floating origin while a finger
    // holds it, and from home otherwise.
    uint8_t stickMode = _gameMode ? _gameMode : (_weaponDrawn ? FNVModeDrawn : FNVModeSheathed);
    const FNVControl *stick = FNVLayoutStickControl();
    FNVPlacement home = FNVLayoutResolve(stick, FNVLayoutSetForMode(stickMode), space);
    _moveRadius = home.radius;
    _moveZone = FNVLayoutStickZone(stick, FNVLayoutSetForMode(stickMode), space, self.bounds);
    if (!_moveTouch) _moveOrigin = home.center;
    _stickRing.bounds = CGRectMake(0, 0, _moveRadius * 2, _moveRadius * 2);
    _stickRing.center = _moveOrigin;
    _stickRing.layer.cornerRadius = _moveRadius;
    CGFloat thumbRadius = _moveRadius * 0.38;
    _stickThumb.bounds = CGRectMake(0, 0, thumbRadius * 2, thumbRadius * 2);
    if (!_moveTouch) _stickThumb.center = _moveOrigin;
    _stickThumb.layer.cornerRadius = thumbRadius;
    _stickRing.alpha = _stickThumb.alpha = MAX(0.15,self.controlOpacity * [FNVLayoutStore.shared opacityForControl:stick inSet:FNVLayoutSetForMode(stickMode)]);
}

// ---- control hit testing -----------------------------------------------------------------
- (NSInteger)controlAt:(CGPoint)p {
    // Nearest centre wins, so overlapping touch targets stay predictable.
    NSInteger best = -1; CGFloat bestD = CGFLOAT_MAX;
    for (FNVControlView *v in _controls) {
        if (v.hidden) continue;
        CGFloat dx = p.x - v.center.x, dy = p.y - v.center.y;
        CGFloat d = hypot(dx, dy), rad = v.bounds.size.width / 2;
        if (d <= rad && d < bestD) { bestD = d; best = v.index; }
    }
    if (best>=0) return best;
    // Only expand small controls, and only after checking every exact target.
    // Avoid stealing a hit from a neighboring button.
    for(FNVControlView *v in _controls){
        if(v.hidden)continue;
        CGFloat rad=v.bounds.size.width/2;
        if(rad>=22)continue;
        CGFloat d=hypot(p.x-v.center.x,p.y-v.center.y);
        if(d<=rad+MIN(5.0,22-rad)&&d<bestD){best=v.index;bestD=d;}
    }
    return best;
}

// A real d-pad, not four buttons: the pressed direction follows the finger, and only one
// direction is held at a time.
- (void)dpadTo:(CGPoint)p in:(FNVControlView *)v {
    uint16_t want = 0;
    if (v) {
        CGFloat dx = p.x - v.center.x, dy = p.y - v.center.y, rad = v.bounds.size.width / 2;
        if (hypot(dx, dy) > rad * 0.28)                       // dead centre
            want = fabs(dx) > fabs(dy) ? (dx < 0 ? 0x0004 : 0x0008)
                                       : (dy < 0 ? 0x0001 : 0x0002);
    }
    if (want == _dpadMask) return;
    if (_dpadMask) fnv_pad_button(_dpadMask, 0);
    _dpadMask = want;
    if (want) fnv_pad_button(want, 1);
    if (v) {
        static const uint16_t order[4] = {0x0001, 0x0002, 0x0004, 0x0008};
        for (NSUInteger a = 0; a < 4; a++)
            v.arrows[a].textColor = [UIColor.whiteColor colorWithAlphaComponent:
                                     (order[a] == want) ? 1.0 : 0.75];
    }
}

- (void)setControl:(NSInteger)i down:(BOOL)down preserveTap:(BOOL)preserveTap {
    const FNVControl *c = &kFNVControls[i];
    if (c->toggle) {
        // A normal lift leaves the latch alone. UIKit can also cancel just
        // this finger while the app stays active. Never leave it on then.
        uint32_t bit = 1u << i;
        if (!down && (preserveTap || !(_latched & bit))) return;
        BOOL on = !(_latched & bit);
        _latched = on ? (_latched | bit) : (_latched & ~bit);
        fnv_pad_button(c->mask, on);
        FNVControlView *lv = _controls[(NSUInteger)i];
        lv.backgroundColor = [(on ? UIColor.whiteColor : UIColor.blackColor)
                              colorWithAlphaComponent:on ? 0.34 : 0.26];
        lv.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:on ? 0.95 : 0.42].CGColor;
        return;
    }
    switch (c->kind) {
    case FNVControlTriggerLeft:  fnv_pad_trigger(0, down); break;
    case FNVControlTriggerRight: fnv_pad_trigger(1, down); break;
    case FNVControlPrimary:
        // Release the same binding that was pressed, even if the game
        // changes weapon/menu state while the finger is held.
        if (down) _primaryUsesTrigger = _weaponDrawn && !_gameMode;
        if (_primaryUsesTrigger) fnv_pad_trigger(1, down);
        else if (!down && preserveTap) fnv_pad_finish_button(0x1000);
        else fnv_pad_button(0x1000, down);
        if (!down) _primaryUsesTrigger = NO;   // Activate in play, Accept in a menu
        break;
    case FNVControlDPad:
        if (!down) [self dpadTo:CGPointZero in:nil];
        break;
    case FNVControlStick:
        return;                   // a zone, not a button: nothing to press, and no view to tint
    default:
        if (!down && preserveTap) fnv_pad_finish_button(c->mask);
        else fnv_pad_button(c->mask, down);
        if (down && !_gameMode && FNVHUDMenuShortcut(c->mask))
            _menuRequestedAt = CACurrentMediaTime();
        // Ready Weapon changes what the primary button does, but the overlay does not decide
        // that -- the game does, and onTick reads it. Guessing here is what used to drift.
        break;
    }
    FNVControlView *v = _controls[(NSUInteger)i];
    v.backgroundColor = [(down ? UIColor.whiteColor : UIColor.blackColor)
                         colorWithAlphaComponent:down ? 0.34 : 0.20];
    v.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:down ? 0.95 : 0.42].CGColor;
}

// The pulse acknowledges accepted touch input, not a game event or hit result.
- (void)setHapticLevel:(NSInteger)level {
    NSInteger next=FNVHUDHapticLevel((int)MAX(0,MIN(3,level)));
    if (_hapticLevel==next) return;
    _hapticLevel=next;_haptic=nil;_lastHaptic=-1;
}
- (void)feedbackForAcceptedPress {
    BOOL eligible=self.window!=nil && !self.hidden &&
        UIDevice.currentDevice.userInterfaceIdiom==UIUserInterfaceIdiomPhone &&
        UIApplication.sharedApplication.applicationState==UIApplicationStateActive;
    if (!FNVHUDHapticPulse(&_lastHaptic,(int)self.hapticLevel,eligible,CACurrentMediaTime())) return;
    if (!_haptic) {
        UIImpactFeedbackStyle style=self.hapticLevel==3?UIImpactFeedbackStyleHeavy:
            self.hapticLevel==2?UIImpactFeedbackStyleMedium:UIImpactFeedbackStyleLight;
        _haptic=[[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    }
    [_haptic impactOccurred];
}
- (void)releaseChangedWeaponActions:(BOOL)drawn {
    // Movement and free look remain held. Release primary and any action that
    // will disappear BEFORE swapping its binding/visibility.
    NSMutableSet *release=[NSMutableSet set];
    for (UITouch *touch in _pressed.keyEnumerator) {
        NSNumber *index=[_pressed objectForKey:touch];
        if (index && FNVHUDReleaseForWeapon(&kFNVControls[index.unsignedIntegerValue],drawn))
            [release addObject:touch];
    }
    [self releaseTouches:release preserveTap:NO];
    // Activate and Drawn-state Use share A. Do not replay an old interaction
    // against a different context after the weapon state changes.
    fnv_pad_cancel_taps(0x1000);
}

// ---- touches -----------------------------------------------------------------------------
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        CGPoint p = [touch locationInView:self];
        NSInteger i = [self controlAt:p];
        if (i >= 0) {
            // One owner per control: another finger cannot release a held action.
            BOOL owned = NO;
            for (NSNumber *held in _pressed.objectEnumerator)
                if (held.integerValue == i) { owned = YES; break; }
            if (owned) continue;
            [_pressed setObject:@(i) forKey:touch];
            [_pressOrigins setObject:[NSValue valueWithCGPoint:p] forKey:touch];
            if (kFNVControls[i].kind == FNVControlDPad) [self dpadTo:p in:_controls[(NSUInteger)i]];
            else [self setControl:i down:YES preserveTap:NO];
            [self feedbackForAcceptedPress];
            continue;
        }
        if (CGRectContainsPoint(_moveZone, p)) {          // the stick's zone (FNVLayoutStickZone)
            if (!_moveTouch) {
                _moveTouch = touch; _moveOrigin = p;
                _stickRing.center = p; _stickThumb.center = p;
            }
        } else if (!_lookTouch) {                          // open area: camera
            if (_dragTouch) {
                CGPoint last = [_dragTouch locationInView:self];
                [_pressOrigins setObject:[NSValue valueWithCGPoint:last] forKey:_dragTouch];
            }
            _lookTouch = touch; _dragTouch = nil; _lookOrigin = p; _lookDeflect = CGVectorMake(0, 0);
            FNVSwipeBegin(&_swipe,p.x,p.y,CACurrentMediaTime());
            [self publishLook];
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        CGPoint p = [touch locationInView:self];
        NSNumber *held = [_pressed objectForKey:touch];
        if (held) {
            // Holding attack or block and sliding also steers the camera, so the player can
            // strike and turn at the same time instead of choosing between them.
            FNVControlView *hv = _controls[(NSUInteger)held.integerValue];
            if (kFNVControls[held.integerValue].kind == FNVControlDPad) [self dpadTo:p in:hv];
            else if (!_gameMode && kFNVControls[held.integerValue].camera_drag) {
                // A free-look finger takes priority. Rebase other contacts as
                // they move so a handoff cannot replay their previous travel.
                if (_lookTouch || (_dragTouch && _dragTouch != touch)) {
                    [_pressOrigins setObject:[NSValue valueWithCGPoint:p] forKey:touch];
                    continue;
                }
                CGPoint origin = [[_pressOrigins objectForKey:touch] CGPointValue];
                if (_dragTouch != touch) {
                    if (hypot(p.x - origin.x, p.y - origin.y) <= kLookDeadZone) continue;
                    _dragTouch = touch;
                    FNVSwipeBegin(&_swipe,origin.x,origin.y,CACurrentMediaTime()-1.0/60.0);
                }
                [self updateLookFrom:origin to:p];
            }
            continue;
        }
        if (touch == _moveTouch) {
            FNVMove m = FNVMoveWithDeadZone(p.x - _moveOrigin.x, p.y - _moveOrigin.y,
                                          MAX(1.0, _moveRadius), self.movementDeadZone);
            if (self.movementChanged) self.movementChanged((float)m.x, (float)m.y);
            _stickThumb.center = CGPointMake(_moveOrigin.x + m.x * _moveRadius,
                                             _moveOrigin.y - m.y * _moveRadius);
        } else if (touch == _lookTouch) {
            [self updateLookFrom:_lookOrigin to:p];
        }
    }
}

- (void)setSwipeCamera:(BOOL)swipeCamera {
    if (_swipeCamera == swipeCamera) return;
    _swipeCamera = swipeCamera;
    [self resetTouches];
}

- (void)publishLook {
    FNVMove swipe = FNVSwipeSample(&_swipe,CACurrentMediaTime());
    CGFloat dx = self.swipeCamera ? swipe.x : _lookDeflect.dx;
    CGFloat dy = self.swipeCamera ? swipe.y : _lookDeflect.dy;
    CGFloat lx = dx * self.lookGain + _keyLook.dx;
    CGFloat ly = dy * self.lookGain + _keyLook.dy;
    if (self.lookChanged) self.lookChanged((float)MAX(-1.0,MIN(1.0,lx)),(float)MAX(-1.0,MIN(1.0,ly)));
}

- (void)updateLookFrom:(CGPoint)origin to:(CGPoint)p {
    if (self.swipeCamera) {
        FNVSwipeUpdate(&_swipe,p.x,p.y,CACurrentMediaTime());
    } else {
        [self deflectFrom:origin to:p];
    }
    [self publishLook]; // don't wait for the next display-link tick
}

- (void)deflectFrom:(CGPoint)origin to:(CGPoint)p {
    CGFloat dx = p.x - origin.x, dy = p.y - origin.y;
    CGFloat len = hypot(dx, dy);
    if (len <= kLookDeadZone) { _lookDeflect = CGVectorMake(0, 0); return; }
    CGFloat scale = MIN(1.0, (len - kLookDeadZone) / kLookRadius) / len;
    _lookDeflect = CGVectorMake(dx * scale, dy * scale);
}

- (void)releaseTouches:(NSSet<UITouch *> *)touches preserveTap:(BOOL)preserveTap {
    for (UITouch *touch in touches) {
        NSNumber *held = [_pressed objectForKey:touch];
        if (held) {
            [self setControl:held.integerValue down:NO preserveTap:preserveTap];
            [_pressed removeObjectForKey:touch];
            [_pressOrigins removeObjectForKey:touch];
            if (_dragTouch == touch) {
                _dragTouch = nil; _lookDeflect = CGVectorMake(0, 0); _swipe = (FNVSwipe){0};
                [self publishLook];
            }
            continue;
        }
        if (touch == _moveTouch) {
            _moveTouch = nil;
            if (self.movementChanged) self.movementChanged((float)_keyMove.dx, (float)_keyMove.dy);
            [self setNeedsLayout];
        } else if (touch == _lookTouch) {
            _lookTouch = nil; _lookDeflect = CGVectorMake(0, 0); _swipe = (FNVSwipe){0};
            [self publishLook];
        }
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self releaseTouches:t preserveTap:YES]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self releaseTouches:t preserveTap:NO]; }

- (void)resetTouches {
    // Drop the latches first, so the loop below really does release every button rather than
    // toggling a latched one back on.
    for (NSUInteger i = 0; i < kFNVControlCount; i++) {
        if (!(_latched & (1u << i))) continue;
        _latched &= ~(1u << i);
        fnv_pad_button(kFNVControls[i].mask, 0);
        FNVControlView *lv = _controls[i];
        lv.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.26];
        lv.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.42].CGColor;
    }
    [self releaseTouches:[NSSet setWithArray:_pressed.keyEnumerator.allObjects] preserveTap:NO];
    _dpadMask=0;
    _menuRequestedAt = 0;
    [_pressed removeAllObjects];
    [_pressOrigins removeAllObjects];
    _swipe = (FNVSwipe){0};
    _keyMove = _keyLook = CGVectorMake(0,0);
    _moveTouch = nil; _lookTouch = nil; _dragTouch = nil; _primaryUsesTrigger = NO; _lookDeflect = CGVectorMake(0, 0);
    if (self.movementChanged) self.movementChanged(0, 0);
    if (self.lookChanged) self.lookChanged((float)_keyLook.dx, (float)_keyLook.dy);
    fnv_pad_reset();
    [self setNeedsLayout];
}

- (void)willResign:(NSNotification *)n { [self resetTouches]; _haptic=nil; _lastHaptic=-1; }

// What the left hand is holding decides this label. The game state behind it -- which form is
// equipped in the left hand -- is not wired up yet, so it reads as the generic hand for now and
// this is the single place that changes once it is.
- (NSString *)leftHandLabel {
    return @"LHand";
}

- (void)onTick {
    [self publishLook];
    // Menu state comes from the game itself: fnv_menu_depth() reads Skyrim's own count of
    // menus holding input. It returns -1 while the guest is not mapped yet, or if the value
    // is not a plausible depth, and the overlay then keeps the gameplay set rather than
    // flickering. An earlier attempt used buffered keyboard polling as the signal, but the
    // game polls that during play too, which flipped the whole overlay mid-stride.
    // Whether a weapon or spell is out comes from the game as well, so the Draw/Sheathe label
    // and the primary button follow it even when the game puts the weapon away by itself.
    int drawn = fnv_weapon_drawn();
    if (drawn >= 0 && (BOOL)drawn != _weaponDrawn) {
        if (!_gameMode) [self releaseChangedWeaponActions:(BOOL)drawn];
        _weaponDrawn = (BOOL)drawn; [self setNeedsLayout];
    }

    int depth = fnv_menu_depth(), world = fnv_world_loaded();
    if (depth >= 0 && world >= 0) {
        // Gameplay layout only when a world is up and nothing is holding input. On the main
        // menu the count dips to zero for a frame or two while the menu is being built, and
        // without the world check the overlay would flash the gameplay set there.
        //
        // A load between locations holds input as well, so the count reads it as a menu, and
        // the controls used to swap to the menu set for the length of it and back afterwards.
        // fnv_load_screen() says when what holds input is a load and not a menu the player can
        // act in (load_screen.h has how), and while it does the layout stays exactly as it is.
        int loading = fnv_load_screen(depth, world) == 1;
        // The Journal draws ~49 calls/frame once open, below FNV_LOAD_DRAWS (100), so
        // fnv_load_screen takes it for a doorway load and holds gameplay controls until the 15 s
        // timeout. When the player just tapped Journal, Menu or Wait from play, believe depth > 0
        // immediately so the controls switch right away while doorway loads stay held.
        if (_menuRequestedAt > 0) {
            if (!world || _gameMode != 0 || CACurrentMediaTime() - _menuRequestedAt >= 1.5)
                _menuRequestedAt = 0;
            else if (depth > 0)
                loading = 0;
        }

        // Three states, not two. Before a world is up -- intro videos, the main menu, the load
        // that follows -- Journal, Back and the tab arrows have nothing to act on, so the
        // frontend gets the primary button alone.
        uint8_t mode = !world ? FNVModeFrontend : (depth > 0 ? FNVModeMenu : 0);
        // The journal is a menu and also itself: every menu control, L, R and X included,
        // matches FNVModeMenu, and the journal's own bit is only here for the log and for a
        // later narrowing of those three (see "menu only" in FNVTouchLayout.h).
        if (mode == FNVModeMenu && fnv_journal_open() == 1) mode |= FNVModeJournal;
        // A conversation holds no menu, so the count above reads it as play. It is its own
        // state: Accept picks a reply, Back ends it, and nothing else does anything.
        if (mode == 0 && fnv_dialogue_open() == 1) mode = FNVModeDialogue;

        // The overlay reads these from the UI thread while the game writes them from its own,
        // so it samples at a different point in the frame than the game finishes at. The
        // journal bit is briefly set part-way through a frame in menus that are not the
        // journal -- sampling once per guest frame never sees it, sampling on the display link
        // does -- and the tab arrows flickered in the Tween menu because of it. A value has to
        // hold for a few ticks before the overlay acts on it. Three at 60 Hz is 50 ms: too
        // short to notice, long enough that no transient survives it. The rule is
        // fnv_layout_settle(), so that the test replays the code that runs here.
        uint8_t previousMode=_gameMode;
        if (fnv_layout_settle(&_gameMode, &_pendingMode, &_pendingTicks, mode, loading)) {
            fprintf(stderr, "[overlay] %s (menu depth %d, world %d)\n",
                    mode == FNVModeFrontend ? "frontend layout"
                    : (mode & FNVModeDialogue) ? "dialogue layout"
                    : (mode & FNVModeJournal) ? "journal layout"
                    : mode ? "menu layout" : "gameplay layout", depth, world);
            // A menu takes the stick for navigation, so drop any camera deflection and let go
            // of anything held down; otherwise a button stays pressed behind the menu.
            if (FNVHUDResetForMode(previousMode,mode)) [self resetTouches];
            [self setNeedsLayout];
        }
    }
    [self followTextField];
}

// ---- system keyboard ---------------------------------------------------------------------
// Raised when the game opens a text field and put away when it closes it. The signal is the
// game's own count of open fields, fnv_text_input_wanted(): 1 for the console, an item rename
// and the race menu's name box, 0 for every other menu, so the keyboard cannot come up over
// the inventory and has no way to come up in play. It is NOT "the game read the keyboard
// buffered": Skyrim does that every frame, in every state, and a keyboard that followed it
// would be up all the time. What the count is, and the run that measured it, are in input.c.
//
// The rules for acting on it -- edges rather than levels, a short hold, and so leaving alone a
// keyboard the player has put away with its own key while the field is still open -- are
// FNVTextEntry.h's, where a test replays the recorded readings. Nothing else on this view raises
// or lowers the keyboard: there is no gesture for it.
- (void)followTextField {
    int wanted = fnv_text_input_wanted();
    if (wanted != _textSeen) {
        // Change only, so the iPad log says whether the signal reads at all (-1 for ever means
        // the pointer is wrong for this build) and when the name box opened and closed.
        fprintf(stderr, "[overlay] text field %s (keyboard %s)\n",
                wanted < 0 ? "state unreadable" : wanted ? "open" : "closed",
                self.isFirstResponder ? "up" : "down");
        _textSeen = wanted;
    }
    if (wanted == 0) _raiseFailLogged = NO;
    switch (fnv_text_entry_step(&_textEntry, wanted, self.isFirstResponder)) {
    case FNVTextRaise:
        if (![self becomeFirstResponder]) {
            // A hidden view cannot take focus (that is the rule for a text field, and this is
            // the same machinery), so with the controls set to Never the field opens and the
            // keyboard does not. Ask again on the next hold rather than giving up: it costs
            // one call every 50 ms, and the overlay may be shown again meanwhile.
            fnv_text_entry_raise_failed(&_textEntry);
            if (!_raiseFailLogged) {
                _raiseFailLogged = YES;
                fprintf(stderr, "[overlay] text field open but the overlay could not take the keyboard (hidden %d, window %d)\n",
                        self.hidden, self.window != nil);
            }
        } else {
            fprintf(stderr, "[overlay] keyboard raised for the text field\n");
        }
        break;
    case FNVTextLower:
        [self putKeyboardAway];
        fprintf(stderr, "[overlay] keyboard put away, the text field closed\n");
        break;
    case FNVTextKeep:
        break;
    }
}

// Down, and focus back where it was. The Mac debug build takes its hardware keyboard through
// the game's view controller (GameViewController in FNVApp.m: WASD, Return, Tab and the rest
// reach it as presses), and presses go to the first responder. Whether UIKit gives the controller
// focus back by itself when this view lets go was not tested -- there was no way to put the
// keyboard up on the Mac before -- so it is handed back explicitly, which does nothing if it
// already has it. On the iPad it is harmless: the controller is not a text input, so no keyboard
// shows.
- (void)putKeyboardAway {
    [self resignFirstResponder];
    for (UIResponder *r = self.nextResponder; r; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) {
            if (r.canBecomeFirstResponder) [r becomeFirstResponder];
            break;
        }
    }
}

static const uint8_t kLetterDIK[26] = {
    0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
    0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C };

static int FNVDikForChar(unichar c, int *shift) {
    *shift = 0;
    if (c >= 'a' && c <= 'z') return kLetterDIK[c - 'a'];
    if (c >= 'A' && c <= 'Z') { *shift = 1; return kLetterDIK[c - 'A']; }
    switch (c) {
    case '1': return 0x02;  case '2': return 0x03;  case '3': return 0x04;  case '4': return 0x05;
    case '5': return 0x06;  case '6': return 0x07;  case '7': return 0x08;  case '8': return 0x09;
    case '9': return 0x0A;  case '0': return 0x0B;
    case ' ': return 0x39;  case '\t': return 0x0F;
    case '\n': case '\r': return 0x1C;
    case '-': return 0x0C;  case '=': return 0x0D;  case '[': return 0x1A;  case ']': return 0x1B;
    case ';': return 0x27;  case '\'': return 0x28; case '`': return 0x29;  case '\\': return 0x2B;
    case ',': return 0x33;  case '.': return 0x34;  case '/': return 0x35;
    case '!': *shift = 1; return 0x02;  case '@': *shift = 1; return 0x03;
    case '#': *shift = 1; return 0x04;  case '$': *shift = 1; return 0x05;
    case '%': *shift = 1; return 0x06;  case '^': *shift = 1; return 0x07;
    case '&': *shift = 1; return 0x08;  case '*': *shift = 1; return 0x09;
    case '(': *shift = 1; return 0x0A;  case ')': *shift = 1; return 0x0B;
    case '_': *shift = 1; return 0x0C;  case '+': *shift = 1; return 0x0D;
    case '{': *shift = 1; return 0x1A;  case '}': *shift = 1; return 0x1B;
    case ':': *shift = 1; return 0x27;  case '"': *shift = 1; return 0x28;
    case '~': *shift = 1; return 0x29;  case '|': *shift = 1; return 0x2B;
    case '<': *shift = 1; return 0x33;  case '>': *shift = 1; return 0x34;
    case '?': *shift = 1; return 0x35;
    default: return 0;
    }
}

// The guest polls once per frame, so the key is held briefly rather than pressed and released
// inside one turn of the run loop, which a poll could miss.
- (void)tapKey:(int)dik shift:(int)shift {
    if (!dik) return;
    if (shift) input_key(0x2A, 1);
    input_key(dik, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        input_key(dik, 0);
        if (shift) input_key(0x2A, 0);
    });
}

// ---- hardware keyboard (Mac debug) -------------------------------------------------------
// The Catalyst build has no second finger, so walking and turning at the same time needs a
// keyboard. The view keeps these apart from the touch state: a finger on the stick still
// wins, and the camera simply adds the two together.
- (void)setKeyMoveX:(float)x y:(float)y {
    _keyMove = CGVectorMake(x, y);
    if (!_moveTouch && self.movementChanged) self.movementChanged(x, y);
}
- (void)setKeyLookX:(float)x y:(float)y { _keyLook = CGVectorMake(x, y); [self publishLook]; }
// A conversation is not a menu to the one thing that asks: the Settings button rides on this,
// and the point of the dialogue set is that those two buttons are the only ones on screen.
- (BOOL)isMenuOpen { return _gameMode != 0 && !(_gameMode & FNVModeDialogue); }

- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }
- (UIKeyboardType)keyboardType { return UIKeyboardTypeASCIICapable; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextSpellCheckingType)spellCheckingType { return UITextSpellCheckingTypeNo; }

- (void)insertText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; i++) {
        int shift = 0;
        [self tapKey:FNVDikForChar([text characterAtIndex:i], &shift) shift:shift];
    }
}
- (void)deleteBackward { [self tapKey:0x0E shift:0]; }

- (void)dealloc {
    [_tick invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
@end
