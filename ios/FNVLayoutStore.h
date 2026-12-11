#pragma once
#import <UIKit/UIKit.h>
#import "FNVTouchLayout.h"

// Player overrides for the on-screen control table.
//
// kFNVControls in FNVTouchLayout.h stays the source of truth for defaults. This is a separate
// layer on top of it: a dictionary, keyed by the control's `id` string, holding only what the
// player changed. A control the player never touched has no entry, so a default that moves in
// the table moves for everybody who has not chosen otherwise, and an entry whose control has
// been removed from the table is simply never looked up. Keying by index would break the
// first time the table is reordered, which it is, often.
//
// What is stored, and why
// -----------------------
// Position is the control's centre as a FRACTION OF THE SAFE AREA (0..1 from its top-left),
// not points from a corner. The table's points-from-the-bottom-right are tuned for one thumb
// on one iPad; the same numbers on a 1024x768 Mac window push the top controls off the screen
// and on an 11-inch iPad crowd the stick. Raw points are also what rotation breaks first:
// the game is landscape-only, but a landscape-left to landscape-right flip moves the safe
// area insets, and a fraction of whatever the safe area is now follows it without any
// bookkeeping. A fraction cannot leave the screen, and whatever the window becomes, the
// control keeps the same place relative to the others. It can distort distances between
// controls when the aspect ratio changes a lot, so the resolver also clamps every control
// inside the safe area with its radius, which is what actually keeps it reachable.
//
// Size is a multiplier on the table's radius, applied on top of the global size setting, so
// "make everything bigger" and "make Jump bigger" compose rather than fight.
//
// EVERYTHING IS PER LAYOUT SET. A control that appears in both sets -- Interact/Accept,
// Menu/Back, Journal -- is two different buttons as far as the hand is concerned: Back is
// pressed while reading a menu, Menu while fighting, and the comfortable spot for one is not
// the comfortable spot for the other. The first version of this file shared position and size
// between the sets and only kept `hidden` apart, and the first thing the player did was drag
// Back where they wanted it in a menu and find the Menu button had moved in play. So the
// stored entry is keyed by id and then by set, and an edit reaches exactly the layout being
// edited.
//
// Controls placed with fx/fy start on a glyph the game draws itself (the journal's LT/RT tab
// icons at 10.6% and 89.9% across the picture). That is where they belong by default and
// nothing else needs to be resolution independent for them to land on the mark -- but it is a
// default, not a cage. The player can drag one away like any other button, and Reset puts it
// back on the glyph; until they do, it tracks the picture rather than the safe area, so it
// stays on the icon through a resize or a change of render scale.
//
// Underneath the player's changes there may be a DEVICE PROFILE: a layout arranged by hand
// for this model of iPad and compiled in (FNVLayoutProfiles.h). It is a default, not a stored
// change -- the player's own entry wins field by field, Reset lands on the profile rather than
// on the table, and what gets written here is the difference from the profile, so dragging a
// button back onto the profile's mark stops overriding it. On a device with no profile nothing
// about this changes: the table is the default, as before.
//
// Controls that appear in the frontend ("essential") cannot be hidden: Accept and Back are
// the only way through the intro videos and out of the main menu's sub-screens, and a player
// who hides them has no way to get them back without a controller.
//
// THE STICK is an entry like the rest (id "stick", FNVControlStick) and is stored like the
// rest, which is what lets the editor pick it up: nothing here is special-cased on disk, so a
// layout written before the stick was an entry is read unchanged -- it has no "stick" key, and
// a control with no key is the table's default -- and the key stayed fnv.layout.overrides.v2.
// What differs is how the entry is read. Its position is where the ring rests, and its size
// multiplies the Movement stick radius setting rather than the global control size. The touch
// area a finger lands in to take hold of it -- the ZONE, FNVLayoutStickZone -- is positioned
// independently of the stick ring so the player can move the ring and its zone separately. The
// overlay's touch handling and the editor both ask for the zone here, so there is one
// definition of where the stick listens and the editor can draw and move it.
//
// Main thread only.

extern NSNotificationName const FNVLayoutDidChangeNotification;

// Two editable layouts. A control belongs to a set if it can appear in any mode of it; what it
// looks like and where it sits is then stored once per set it belongs to.
typedef NS_ENUM(NSInteger, FNVLayoutSet) {
    FNVLayoutSetPlay = 0,   // the world is up and nothing holds input
    FNVLayoutSetMenu,       // any menu, the journal, and the frontend
};

FNVLayoutSet FNVLayoutSetForMode(uint8_t gameMode);          // what _gameMode shows
BOOL FNVControlInSet(const FNVControl *c, FNVLayoutSet set);
BOOL FNVControlIsAnchored(const FNVControl *c);              // fx/fy: starts on the game's art
BOOL FNVControlIsEssential(const FNVControl *c);             // cannot be hidden
void FNVControlSizeRange(const FNVControl *c, CGFloat *lo, CGFloat *hi);

// One layout's worth of changes to one control.
typedef struct {
    BOOL hasPosition;
    CGFloat fx, fy;            // centre, as a fraction of the safe area, when hasPosition
    CGFloat size;              // multiplier on the table radius; 1 is the table's own
    BOOL hidden;               // in this set only
} FNVControlOverride;

// One layout's worth of position changes to the stick's touch zone.
typedef struct {
    BOOL hasPosition;
    CGFloat fx, fy;            // unclipped centre, as a fraction of view bounds, when hasPosition
} FNVStickZoneOverride;

// Everything the resolver needs to know about the view it is placing controls in.
typedef struct {
    CGRect safe;               // the view's bounds inset by its safe area
    CGRect image;              // where the game's picture sits in the view (see FNVLayoutImageRect)
    CGFloat scale;             // global control size, already clamped by the caller
    CGFloat stickRadius;       // the Movement stick radius setting, in points; 0 means the table's own
} FNVLayoutSpace;

typedef struct {
    CGPoint center;
    CGFloat radius;
    BOOL hidden;
} FNVPlacement;

// Where the Metal layer puts the game's picture inside `bounds`. It letterboxes with
// kCAGravityResizeAspect, so on a window shaped differently from the render target the picture
// is smaller than the view. Same arithmetic as -[FNVGameplayTouchView imageRect], which is
// private to that file; keep the two in step.
CGRect FNVLayoutImageRect(CGRect bounds);

// The table's own placement for a control, ignoring the player's overrides.
CGPoint FNVLayoutDefaultCenter(const FNVControl *c, FNVLayoutSpace space);

// The single answer to "where is this control, how big, and is it there": the table, then the
// override on top, then clamped into the safe area. Both the live overlay and the editor call
// this, so what the editor shows is by construction what the game will draw.
FNVPlacement FNVLayoutResolve(const FNVControl *c, FNVLayoutSet set, FNVLayoutSpace space);

// The table's one FNVControlStick entry, or NULL if the table has none (a test says it has).
const FNVControl *FNVLayoutStickControl(void);

// The part of `bounds` (the whole view, not the safe area) in which a touch that is not on a
// button takes hold of the stick; every other touch turns the camera. Untouched it is the
// left FNV_STICK_ZONE_FRACTION of the view, top to bottom, which is what the overlay used
// before the stick could be moved. Moving the stick zone stores a separate override in
// FNVLayoutStore (independent of the stick ring's position or size) and places the same-sized
// rectangle around that centre, clipped to `bounds`.
CGRect FNVLayoutStickZone(const FNVControl *stick, FNVLayoutSet set, FNVLayoutSpace space, CGRect bounds);

@interface FNVLayoutStore : NSObject
+ (instancetype)shared;

- (FNVControlOverride)overrideForControl:(const FNVControl *)c inSet:(FNVLayoutSet)set;
// Stores the override, normalised: an override equal to the defaults deletes the entry, so
// "reset" and "set it back by hand" leave the same thing behind.
- (void)setOverride:(FNVControlOverride)o forControl:(const FNVControl *)c inSet:(FNVLayoutSet)set;
- (void)resetControl:(const FNVControl *)c inSet:(FNVLayoutSet)set;   // this layout only

- (FNVStickZoneOverride)stickZoneOverrideInSet:(FNVLayoutSet)set;
- (void)setStickZoneOverride:(FNVStickZoneOverride)o inSet:(FNVLayoutSet)set;
- (void)resetStickZoneInSet:(FNVLayoutSet)set;
- (BOOL)isStickZoneModifiedInSet:(FNVLayoutSet)set;

// Opacity multiplier is independent of geometry and global opacity.
- (CGFloat)opacityForControl:(const FNVControl *)c inSet:(FNVLayoutSet)set;
- (void)setOpacity:(CGFloat)value forControl:(const FNVControl *)c inSet:(FNVLayoutSet)set;
// Versioned JSON snapshot of both layouts, including effective positions.
- (NSString *)exportLayoutInSpace:(FNVLayoutSpace)space;
- (BOOL)importLayoutJSON:(NSString *)json;
- (BOOL)applyGameplayPreset:(NSString *)name;
- (void)resetAll;                       // back to the table, for both sets
- (BOOL)hasAnyOverrides;
- (BOOL)isModifiedControl:(const FNVControl *)c inSet:(FNVLayoutSet)set;

// Changes are held in memory and written out shortly after the last one, so a drag that
// changes the position sixty times a second does not serialise a dictionary sixty times a
// second. -flush writes now; the editor calls it on Done and the app calls it when it resigns.
- (void)flush;

// The name of the built-in layout this device matched, or nil. The layout editor says it when
// it offers to reset, since on a device with a profile that is what "default" means.
@property (nonatomic, readonly) NSString *profileName;
@end
