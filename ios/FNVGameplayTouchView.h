#import <UIKit/UIKit.h>

@interface FNVGameplayTouchView : UIView
@property (nonatomic, copy) void (^movementChanged)(float right, float forward);
@property (nonatomic, copy) void (^lookChanged)(float x, float y);   // stick deflection, -1..1
@property (nonatomic) NSInteger hapticLevel;  // 0 off, 1 light, 2 medium, 3 strong
@property (nonatomic) BOOL swipeCamera;         // relative swipe or legacy held deflection
@property (nonatomic) CGFloat movementDeadZone; // radial fraction, 0..0.30
@property (nonatomic) CGFloat lookGain;        // multiplies camera deflection
@property (nonatomic) CGFloat movementRadius;  // UIKit points; the stick's own size in the layout editor multiplies it
@property (nonatomic) CGFloat controlScale;    // size and spacing of the on-screen controls
@property (nonatomic) CGFloat controlOpacity;
- (void)resetTouches;

// Hardware keyboard, used by the Mac debug build; -1..1 on each axis.
- (void)setKeyMoveX:(float)x y:(float)y;
- (void)setKeyLookX:(float)x y:(float)y;
- (BOOL)isMenuOpen;
@end
