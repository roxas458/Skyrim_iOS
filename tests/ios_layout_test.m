// Checks the pieces of the settings work that do not need a screen: the override layer, the
// resolver the overlay and the editor share, the settings model, the INI write that makes the
// render scale real, and the game-graphics layer (which preset SkyrimPrefs.ini is, merging a
// preset or a setting into it, the one-time backup). Built for Mac Catalyst (see ios_layout_test.py) because the store
// speaks CGRect/UIKit types, but it opens no window.
//
// It also builds the real overlay (FNVGameplayTouchView.m) and the real layout editor
// (FNVLayoutEditorController.m) and drives them without a window: touches are fake UITouch
// objects handed to the overlay's own touch methods, and the editor is laid out on a view whose
// size and safe-area insets are the test's. That is what stands in for the device here, and it
// is the whole of what can be checked without one.
#import <UIKit/UIKit.h>
#import "FNVLayoutStore.h"
#import "FNVLayoutProfiles.h"
#import "FNVLayoutEditorController.h"
#import "FNVGameplayTouchView.h"
#import "FNVSettings.h"
#import "FNVGameGraphics.h"
#import "FNVSettingsViewController.h"
#include "FNVDisplay.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

// FNVSettings asks whether a pad is connected. The real one lives in FNVPad.c, which drags in
// the whole input layer; the test only needs to say yes or no.
static int g_pad;
int fnv_pad_connected(void) { return g_pad; }

// What FNVGameplayTouchView.m reaches for. The pad calls are recorded; the game's own reads are
// the state before a guest is mapped (-1, "cannot read"), which is also what the overlay's
// onTick -- the only caller, and not run here -- treats as "change nothing".
static int g_padCalls; static uint16_t g_padMask; static int g_padDown;
void fnv_pad_button(uint16_t mask, int down) { g_padMask = mask; g_padDown = down; g_padCalls++; }
static int g_finishedTapCalls;
void fnv_pad_finish_button(uint16_t mask){g_finishedTapCalls++;fnv_pad_button(mask,0);}
void fnv_pad_cancel_taps(uint16_t mask){(void)mask;}
static int g_triggerRight, g_triggerDown;
void fnv_pad_trigger(int right, int down) { g_triggerRight=right; g_triggerDown=down; g_padCalls++; }
void fnv_pad_reset(void) {}
static int g_menuDepth = -1, g_worldLoaded = -1, g_journalOpen = -1, g_loadScreen = -1;
void input_key(int dik, int down) { (void)dik; (void)down; }
int fnv_menu_depth(void) { return g_menuDepth; }
int fnv_world_loaded(void) { return g_worldLoaded; }
static int g_weaponDrawn=-1;
int fnv_weapon_drawn(void) { return g_weaponDrawn; }
int fnv_journal_open(void) { return g_journalOpen; }
static int g_dialogueOpen=-1;
int fnv_dialogue_open(void) { return g_dialogueOpen; }
int fnv_text_input_wanted(void) { return -1; }
int fnv_load_screen(int depth, int world) { (void)depth; (void)world; return g_loadScreen; }

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL %s:%d  ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)
#define NEAR(a, b) (fabs((double)(a) - (double)(b)) < 0.01)

static NSString *const kV1 = @"fnv.layout.overrides.v1";
static NSString *const kV2 = @"fnv.layout.overrides.v2";

static const FNVControl *Find(const char *id) {
    for (NSUInteger i = 0; i < kFNVControlCount; i++)
        if (!strcmp(kFNVControls[i].id, id)) return &kFNVControls[i];
    return NULL;
}

// What FNVGameplayTouchView.layoutSubviews computed before the resolver existed, kept here
// verbatim as the reference the defaults must still match.
static CGPoint OldCenter(const FNVControl *c, CGRect bounds, UIEdgeInsets in, CGRect img, CGFloat s) {
    CGFloat right = bounds.size.width - in.right, bottom = bounds.size.height - in.bottom;
    return c->fx > 0 ? CGPointMake(CGRectGetMinX(img) + img.size.width * c->fx,
                                   CGRectGetMinY(img) + img.size.height * c->fy)
                     : CGPointMake(right - c->ax * s, bottom - c->ay * s);
}

static FNVLayoutSpace Space(CGRect bounds, UIEdgeInsets in, CGFloat s) {
    return (FNVLayoutSpace){ UIEdgeInsetsInsetRect(bounds, in), FNVLayoutImageRect(bounds), s };
}

static void TestDefaultsUnchanged(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    CGRect bounds = CGRectMake(0, 0, 1194, 834);          // 11-inch iPad, landscape
    UIEdgeInsets in = UIEdgeInsetsMake(24, 0, 20, 0);
    for (CGFloat s = 0.6; s <= 1.61; s += 0.5) {
        FNVLayoutSpace sp = Space(bounds, in, s);
        for (NSUInteger i = 0; i < kFNVControlCount; i++) {
            const FNVControl *c = &kFNVControls[i];
            if (c->kind == FNVControlStick) continue;     // not a button: TestStickDefaults has it
            FNVPlacement p = FNVLayoutResolve(c, FNVLayoutSetPlay, sp);
            CGPoint old = OldCenter(c, bounds, in, sp.image, s);
            CGFloat r = c->radius * s;
            BOOL oldInside = c->fx > 0 || (old.x - r >= sp.safe.origin.x && old.y - r >= sp.safe.origin.y &&
                                           old.x + r <= CGRectGetMaxX(sp.safe) && old.y + r <= CGRectGetMaxY(sp.safe));
            if (oldInside) {
                CHECK(NEAR(p.center.x, old.x) && NEAR(p.center.y, old.y),
                      "%s default moved at scale %.1f: %.1f,%.1f vs %.1f,%.1f", c->id, s,
                      p.center.x, p.center.y, old.x, old.y);
            } else {
                // The table's own offsets pushed it off the screen (pov, journal and menu are
                // 650 pt up: out of reach on an 11-inch iPad at 1.6x). The resolver keeps it in.
                CHECK(p.center.x - r >= sp.safe.origin.x - 0.01 && p.center.y - r >= sp.safe.origin.y - 0.01 &&
                      p.center.x + r <= CGRectGetMaxX(sp.safe) + 0.01 && p.center.y + r <= CGRectGetMaxY(sp.safe) + 0.01,
                      "%s still off screen at scale %.1f", c->id, s);
            }
            CHECK(NEAR(p.radius, c->radius * s), "%s radius", c->id);
            CHECK(!p.hidden, "%s hidden by default", c->id);
        }
    }
}

static void TestMoveSurvivesResize(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *jump = Find("jump");
    FNVControlOverride o = [st overrideForControl:jump inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = 0.25; o.fy = 0.75;
    [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];

    // iPad, a Mac window, and the iPad again rotated 180 degrees (insets swap sides).
    struct { CGRect b; UIEdgeInsets in; } cases[] = {
        { CGRectMake(0, 0, 1194, 834), UIEdgeInsetsMake(24, 0, 20, 0) },
        { CGRectMake(0, 0, 1024, 768), UIEdgeInsetsMake(28, 0, 0, 0) },
        { CGRectMake(0, 0, 1366, 1024), UIEdgeInsetsMake(0, 20, 20, 20) },
    };
    for (int k = 0; k < 3; k++) {
        FNVLayoutSpace sp = Space(cases[k].b, cases[k].in, 1.0);
        FNVPlacement p = FNVLayoutResolve(jump, FNVLayoutSetPlay, sp);
        CGFloat ex = CGRectGetMinX(sp.safe) + sp.safe.size.width * 0.25;
        CGFloat ey = CGRectGetMinY(sp.safe) + sp.safe.size.height * 0.75;
        CHECK(NEAR(p.center.x, ex) && NEAR(p.center.y, ey), "case %d: %.1f,%.1f want %.1f,%.1f",
              k, p.center.x, p.center.y, ex, ey);
    }
    // A very small window: the control must still be inside it, never outside.
    FNVLayoutSpace tiny = Space(CGRectMake(0, 0, 300, 200), UIEdgeInsetsZero, 1.0);
    o.fx = 1.0; o.fy = 1.0; [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];
    FNVPlacement p = FNVLayoutResolve(jump, FNVLayoutSetPlay, tiny);
    CHECK(p.center.x + p.radius <= 300.01 && p.center.y + p.radius <= 200.01 &&
          p.center.x - p.radius >= -0.01 && p.center.y - p.radius >= -0.01, "tiny window escape");
    // A control bigger than the area is centred, not flung out of range.
    FNVLayoutSpace micro = Space(CGRectMake(0, 0, 40, 40), UIEdgeInsetsZero, 1.0);
    p = FNVLayoutResolve(jump, FNVLayoutSetPlay, micro);
    CHECK(NEAR(p.center.x, 20) && NEAR(p.center.y, 20), "oversized control not centred");
    [st resetAll];
}

// The L and R buttons sit on the journal's own tab icons by default, and used to be nailed
// there: a drag in the editor did nothing, which is the bug this covers. They move like any
// other button now, and Reset puts them back on the icon.
static void TestAnchoredIsMovable(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *tabl = Find("tabl");
    FNVLayoutSpace sp = Space(CGRectMake(0, 0, 1194, 834), UIEdgeInsetsZero, 1.0);
    FNVPlacement glyph = FNVLayoutResolve(tabl, FNVLayoutSetMenu, sp);
    CHECK(NEAR(glyph.center.x, CGRectGetMinX(sp.image) + sp.image.size.width * tabl->fx),
          "default is not on the glyph");

    FNVControlOverride o = [st overrideForControl:tabl inSet:FNVLayoutSetMenu];
    o.hasPosition = YES; o.fx = 0.5; o.fy = 0.5; o.size = 1.8;
    [st setOverride:o forControl:tabl inSet:FNVLayoutSetMenu];
    FNVPlacement moved = FNVLayoutResolve(tabl, FNVLayoutSetMenu, sp);
    CHECK(NEAR(moved.center.x, CGRectGetMidX(sp.safe)) && NEAR(moved.center.y, CGRectGetMidY(sp.safe)),
          "anchored control did not move: %.1f,%.1f", moved.center.x, moved.center.y);
    CHECK(NEAR(moved.radius, tabl->radius * 1.8), "anchored size clamped: %.2f", moved.radius);
    CHECK([st overrideForControl:tabl inSet:FNVLayoutSetMenu].hasPosition, "position not stored");

    // A moved one is a safe-area fraction and is kept on screen like the rest.
    FNVLayoutSpace tiny = Space(CGRectMake(0, 0, 300, 200), UIEdgeInsetsZero, 1.0);
    o.fx = 1.0; o.fy = 1.0; [st setOverride:o forControl:tabl inSet:FNVLayoutSetMenu];
    FNVPlacement t = FNVLayoutResolve(tabl, FNVLayoutSetMenu, tiny);
    CHECK(t.center.x + t.radius <= 300.01 && t.center.y + t.radius <= 200.01, "moved anchor escaped");

    [st resetControl:tabl inSet:FNVLayoutSetMenu];
    FNVPlacement back = FNVLayoutResolve(tabl, FNVLayoutSetMenu, sp);
    CHECK(NEAR(back.center.x, glyph.center.x) && NEAR(back.center.y, glyph.center.y) &&
          NEAR(back.radius, glyph.radius), "reset did not put it back on the glyph");
    [st resetAll];
}

// Character creation cannot be finished without L, R and X -- LT and RT step the race menu's
// category strip and X is its Done (racesex_menu.gfx; see "menu only" in FNVTouchLayout.h) --
// and the overlay cannot tell that menu from another, so the three are in every menu. This pins
// what that does and does not mean: they are there in a plain menu and in the journal (whose
// mode carries the menu bit as well), and not in play, on the main menu or in a conversation,
// which is where a stray X would hurt most and where nothing wants them. It cannot say whether
// the race menu arrives as FNVModeMenu in the first place; that is a device log line.
static void TestCharacterCreationControls(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *tabl = Find("tabl"), *tabr = Find("tabr"), *x = Find("xbutton");
    CHECK(tabl && tabr && x, "L, R or X missing from the table");
    if (!(tabl && tabr && x)) return;

    // What each sends: the two triggers, and the pad's X, which is Ready Weapon in play and
    // Done in the race menu.
    CHECK(tabl->kind == FNVControlTriggerLeft && tabr->kind == FNVControlTriggerRight, "L/R are not LT/RT");
    CHECK(x->kind == FNVControlButton && x->mask == 0x4000, "X is not the pad's X: %#x", x->mask);

    struct { const char *name; uint8_t mode; BOOL want; } cases[] = {
        { "a menu",          FNVModeMenu,                    YES },
        { "the journal",     FNVModeMenu | FNVModeJournal,   YES },
        { "play, sheathed",  FNVModeSheathed,                NO  },
        { "play, drawn",     FNVModeDrawn,                   NO  },
        { "the main menu",   FNVModeFrontend,                NO  },
        { "a conversation",  FNVModeDialogue,                NO  },
    };
    const FNVControl *three[] = { tabl, tabr, x };
    for (size_t k = 0; k < sizeof cases / sizeof cases[0]; k++)
        for (int i = 0; i < 3; i++)
            CHECK(((three[i]->modes & cases[k].mode) != 0) == cases[k].want,
                  "%s in %s: want %s", three[i]->id, cases[k].name, cases[k].want ? "shown" : "hidden");

    // They belong to the Menus layout and only to it. X in particular must not also be a
    // gameplay control: the overlay names the 0x4000 button "Draw" or "Sheathe" only when it is
    // one, so a menu-only X keeps its own caption.
    for (int i = 0; i < 3; i++) {
        CHECK(FNVControlInSet(three[i], FNVLayoutSetMenu) && !FNVControlInSet(three[i], FNVLayoutSetPlay),
              "%s is not menu-only", three[i]->id);
        CHECK(!FNVControlIsEssential(three[i]), "%s cannot be hidden, and a player must be able to", three[i]->id);
    }
    CHECK(!(x->modes & FNVModePlay), "X would be captioned Draw/Sheathe");
    int drawButtons = 0;
    for (NSUInteger i = 0; i < kFNVControlCount; i++)
        if (kFNVControls[i].mask == 0x4000 && (kFNVControls[i].modes & FNVModePlay)) drawButtons++;
    CHECK(drawButtons == 1, "%d gameplay controls send X", drawButtons);

    // Hiding is per layout and works: the player who finds a dead L in the Tween menu can remove it.
    FNVLayoutSpace sp = Space(CGRectMake(0, 0, 1194, 834), UIEdgeInsetsMake(24, 0, 20, 0), 1.0);
    CHECK(!FNVLayoutResolve(x, FNVLayoutSetMenu, sp).hidden, "X hidden by default");
    FNVControlOverride o = [st overrideForControl:x inSet:FNVLayoutSetMenu];
    o.hidden = YES; [st setOverride:o forControl:x inSet:FNVLayoutSetMenu];
    CHECK(FNVLayoutResolve(x, FNVLayoutSetMenu, sp).hidden, "X could not be hidden in menus");
    [st resetAll];

    // Where the three land, against everything else the menu mode shows, at the sizes and
    // scales the table is tuned for. L and R are on the game's header and X is in the thumb's
    // reach, so a collision would mean one of them is under another button.
    struct { CGRect b; UIEdgeInsets in; } screens[] = {
        { CGRectMake(0, 0, 1194, 834),  UIEdgeInsetsMake(24, 0, 20, 0) },     // 11-inch iPad
        { CGRectMake(0, 0, 1366, 1024), UIEdgeInsetsMake(24, 0, 20, 0) },     // 13-inch
    };
    for (int sc = 0; sc < 2; sc++)
        for (CGFloat s = 0.6; s <= 1.61; s += 0.5) {
            FNVLayoutSpace space = Space(screens[sc].b, screens[sc].in, s);
            uint8_t mode = FNVModeMenu | FNVModeJournal;
            for (int i = 0; i < 3; i++) {
                FNVPlacement a = FNVLayoutResolve(three[i], FNVLayoutSetMenu, space);
                for (NSUInteger j = 0; j < kFNVControlCount; j++) {
                    const FNVControl *c = &kFNVControls[j];
                    if (c == three[i] || !(c->modes & mode)) continue;
                    FNVPlacement b = FNVLayoutResolve(c, FNVLayoutSetMenu, space);
                    CGFloat d = hypot(a.center.x - b.center.x, a.center.y - b.center.y);
                    CHECK(d >= a.radius + b.radius - 0.01, "%s overlaps %s at %.0fx%.0f scale %.1f (%.0f apart, need %.0f)",
                          three[i]->id, c->id, screens[sc].b.size.width, screens[sc].b.size.height, s,
                          d, a.radius + b.radius);
                }
            }
        }
}

static void TestEssentialCannotHide(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    FNVLayoutSpace sp = Space(CGRectMake(0, 0, 1194, 834), UIEdgeInsetsZero, 1.0);
    const FNVControl *essential[] = { Find("primary"), Find("stats") };
    for (int k = 0; k < 2; k++) {
        const FNVControl *c = essential[k];
        for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++) {
            FNVControlOverride e = [st overrideForControl:c inSet:set];
            e.hidden = YES;
            [st setOverride:e forControl:c inSet:set];
            CHECK(!FNVLayoutResolve(c, set, sp).hidden, "%s hidden in set %ld", c->id, (long)set);
        }
    }
    [st resetAll];
}

// The second editor bug: Back and Menu are one control in the table, shown in both layouts,
// and moving one used to move the other because position and size were stored once.
static void TestPlacementPerSet(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *stats = Find("stats");      // "Menu" in play, "Back" in menus
    CHECK(FNVControlInSet(stats, FNVLayoutSetPlay) && FNVControlInSet(stats, FNVLayoutSetMenu),
          "stats is not in both layouts");
    FNVLayoutSpace sp = Space(CGRectMake(0, 0, 1194, 834), UIEdgeInsetsZero, 1.0);
    FNVPlacement playBefore = FNVLayoutResolve(stats, FNVLayoutSetPlay, sp);

    FNVControlOverride o = [st overrideForControl:stats inSet:FNVLayoutSetMenu];
    o.hasPosition = YES; o.fx = 0.2; o.fy = 0.8; o.size = 1.5;
    [st setOverride:o forControl:stats inSet:FNVLayoutSetMenu];

    FNVPlacement play = FNVLayoutResolve(stats, FNVLayoutSetPlay, sp);
    FNVPlacement menu = FNVLayoutResolve(stats, FNVLayoutSetMenu, sp);
    CHECK(NEAR(play.center.x, playBefore.center.x) && NEAR(play.center.y, playBefore.center.y) &&
          NEAR(play.radius, playBefore.radius),
          "moving Back in menus moved Menu in play: %.1f,%.1f r%.1f", play.center.x, play.center.y, play.radius);
    CHECK(NEAR(menu.center.x, CGRectGetMinX(sp.safe) + sp.safe.size.width * 0.2) &&
          NEAR(menu.radius, stats->radius * 1.5), "menu copy not placed");
    CHECK(![st isModifiedControl:stats inSet:FNVLayoutSetPlay], "play entry created");
    CHECK([st isModifiedControl:stats inSet:FNVLayoutSetMenu], "menu entry missing");

    // Resetting one layout leaves the other alone.
    FNVControlOverride p = [st overrideForControl:stats inSet:FNVLayoutSetPlay];
    p.hasPosition = YES; p.fx = 0.9; p.fy = 0.1;
    [st setOverride:p forControl:stats inSet:FNVLayoutSetPlay];
    [st resetControl:stats inSet:FNVLayoutSetPlay];
    CHECK(![st isModifiedControl:stats inSet:FNVLayoutSetPlay], "play reset left an entry");
    CHECK([st overrideForControl:stats inSet:FNVLayoutSetMenu].hasPosition, "play reset took the menu copy");
    [st resetAll];
}

static void TestHiddenPerSet(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *journal = Find("journal");
    FNVLayoutSpace sp = Space(CGRectMake(0, 0, 1194, 834), UIEdgeInsetsZero, 1.0);
    FNVControlOverride o = [st overrideForControl:journal inSet:FNVLayoutSetPlay];
    o.hidden = YES;
    [st setOverride:o forControl:journal inSet:FNVLayoutSetPlay];
    CHECK(FNVLayoutResolve(journal, FNVLayoutSetPlay, sp).hidden, "journal not hidden in play");
    CHECK(!FNVLayoutResolve(journal, FNVLayoutSetMenu, sp).hidden, "journal hidden in menu too");
    [st resetAll];
}

static void TestSetMembership(void) {
    CHECK(FNVLayoutSetForMode(0) == FNVLayoutSetPlay, "play");
    CHECK(FNVLayoutSetForMode(FNVModeDrawn) == FNVLayoutSetPlay, "drawn");
    CHECK(FNVLayoutSetForMode(FNVModeMenu) == FNVLayoutSetMenu, "menu");
    CHECK(FNVLayoutSetForMode(FNVModeMenu | FNVModeJournal) == FNVLayoutSetMenu, "journal");
    CHECK(FNVLayoutSetForMode(FNVModeFrontend) == FNVLayoutSetMenu, "frontend");
    CHECK(FNVControlInSet(Find("jump"), FNVLayoutSetPlay) && !FNVControlInSet(Find("jump"), FNVLayoutSetMenu), "jump");
    CHECK(FNVControlInSet(Find("shout"), FNVLayoutSetPlay), "shout is a gameplay control");
    CHECK(FNVControlInSet(Find("tabl"), FNVLayoutSetMenu) && !FNVControlInSet(Find("tabl"), FNVLayoutSetPlay), "tabl");
    CHECK(FNVControlInSet(Find("primary"), FNVLayoutSetPlay) && FNVControlInSet(Find("primary"), FNVLayoutSetMenu), "primary");

    // A conversation is two buttons: pick a reply, end it. Every other button has to be out
    // of that set, which is the whole point of giving it one. The stick is not a button and is
    // there as it always was: the touch zone it replaced never looked at the mode.
    CHECK(FNVLayoutSetForMode(FNVModeDialogue) == FNVLayoutSetMenu, "dialogue is placed from the menu layout");
    for (NSUInteger i = 0; i < kFNVControlCount; i++) {
        const FNVControl *c = &kFNVControls[i];
        BOOL want = !strcmp(c->id, "primary") || !strcmp(c->id, "stats") || c->kind == FNVControlStick;
        CHECK(((c->modes & FNVModeDialogue) != 0) == want, "%s in a conversation", c->id);
        if (want) CHECK(FNVControlInSet(c, FNVLayoutSetMenu), "%s not in the menu layout", c->id);
    }
}

static void TestLayoutExchange(void) {
    FNVLayoutStore *st=FNVLayoutStore.shared;[st resetAll];
    const FNVControl *jump=Find("jump"),*primary=Find("primary");
    [st setOpacity:0.5 forControl:jump inSet:FNVLayoutSetPlay];
    FNVControlOverride o=[st overrideForControl:jump inSet:FNVLayoutSetPlay];
    o.hasPosition=YES;o.fx=0.32;o.fy=0.8;
    [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];
    CHECK(NEAR([st opacityForControl:jump inSet:FNVLayoutSetPlay],0.5),"geometry edit lost opacity");
    CHECK(NEAR([st opacityForControl:primary inSet:FNVLayoutSetMenu],1),"opacity leaked to menu");
    [st flush]; FNVLayoutStore *fresh=[FNVLayoutStore new];
    CHECK(NEAR([fresh opacityForControl:jump inSet:FNVLayoutSetPlay],0.5),"opacity persistence");
    FNVLayoutSpace sp=Space(CGRectMake(0,0,1194,834),UIEdgeInsetsZero,1);
    NSString *json=[st exportLayoutInSpace:sp];
    [st resetAll];
    CHECK([st importLayoutJSON:json],"round-trip layout import");
    CHECK(NEAR([st opacityForControl:jump inSet:FNVLayoutSetPlay],0.5),"round-trip opacity");
    CHECK(![st importLayoutJSON:@"{\"version\":1,\"layout\":{\"unknown\":{}}}"],"invalid control accepted");
    CHECK(NEAR([st opacityForControl:jump inSet:FNVLayoutSetPlay],0.5),"invalid import mutated layout");
    [st setOpacity:0.75 forControl:primary inSet:FNVLayoutSetMenu];
    CHECK([st applyGameplayPreset:@"Exploration"],"preset rejected");
    CHECK([st overrideForControl:Find("favorites") inSet:FNVLayoutSetPlay].hidden,"exploration preset");
    CHECK(NEAR([st opacityForControl:primary inSet:FNVLayoutSetMenu],0.75),"preset changed menu");
    [st resetAll];[st flush];
}

static void TestResetAndPersistence(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll]; [st flush];
    CHECK([ud objectForKey:kV2] == nil, "reset left a key behind");

    const FNVControl *jump = Find("jump");
    FNVControlOverride o = [st overrideForControl:jump inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = 0.3; o.fy = 0.6; o.size = 1.5;
    [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay]; [st flush];
    NSDictionary *raw = [ud objectForKey:kV2];
    CHECK([raw[@"jump"][@"play"][@"size"] doubleValue] == 1.5, "size not written");
    CHECK(raw[@"jump"][@"play"][@"hide"] == nil, "default flag written");
    CHECK(raw[@"jump"][@"menu"] == nil, "the other layout was written too");

    // A second instance, as after a relaunch, reads the same thing back.
    FNVLayoutStore *again = [FNVLayoutStore new];
    FNVControlOverride r = [again overrideForControl:jump inSet:FNVLayoutSetPlay];
    CHECK(r.hasPosition && NEAR(r.fx, 0.3) && NEAR(r.fy, 0.6) && NEAR(r.size, 1.5), "round trip");

    // Setting everything back by hand leaves the same as reset: no entry.
    o.hasPosition = NO; o.size = 1.0; [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];
    CHECK(![st isModifiedControl:jump inSet:FNVLayoutSetPlay] && ![st hasAnyOverrides],
          "entry survived being set to defaults");

    // Hostile defaults: wrong types, out of range, an id the table does not have, a layout
    // name that is not one, and a control whose value is not a dictionary of layouts.
    [ud setObject:@{ @"jump": @{ @"play": @{ @"x": @5, @"y": @"no", @"size": @99, @"hide": @"yes" } },
                     @"sneak": @{ @"menu": @{ @"x": @-3, @"y": @0.5, @"size": @0.01 } },
                     @"pov": @{ @"nowhere": @{ @"x": @0.5, @"y": @0.5 } },
                     @"ghost": @{ @"play": @{ @"x": @0.5, @"y": @0.5 } },
                     @"shout": @"junk" }
           forKey:kV2];
    FNVLayoutStore *bad = [FNVLayoutStore new];
    FNVControlOverride j = [bad overrideForControl:jump inSet:FNVLayoutSetPlay];
    CHECK(!j.hasPosition, "half a position accepted");
    CHECK(NEAR(j.size, 2.0), "size not clamped: %.2f", j.size);
    FNVControlOverride sn = [bad overrideForControl:Find("sneak") inSet:FNVLayoutSetMenu];
    CHECK(sn.hasPosition && NEAR(sn.fx, 0) && NEAR(sn.size, 0.5), "sneak clamp");
    CHECK(![bad isModifiedControl:Find("sneak") inSet:FNVLayoutSetPlay], "other layout invented");
    CHECK(![bad isModifiedControl:Find("pov") inSet:FNVLayoutSetPlay] &&
          ![bad isModifiedControl:Find("pov") inSet:FNVLayoutSetMenu], "unknown layout accepted");
    CHECK(![bad isModifiedControl:Find("shout") inSet:FNVLayoutSetPlay], "junk entry accepted");
    [ud removeObjectForKey:kV2];
    [st resetAll];
}

// A player who had already moved things when position was shared keeps them, in both layouts,
// and can move each copy on its own from then on.
static void TestMigrationFromV1(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll]; [st flush];
    [ud removeObjectForKey:kV2];
    [ud setObject:@{ @"stats": @{ @"x": @0.4, @"y": @0.7, @"size": @1.25 },
                     @"journal": @{ @"hidePlay": @YES },
                     @"sneak": @{ @"x": @0.1, @"y": @0.2, @"hideMenu": @YES } }
           forKey:kV1];
    FNVLayoutStore *m = [FNVLayoutStore new];

    for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++) {
        FNVControlOverride o = [m overrideForControl:Find("stats") inSet:set];
        CHECK(o.hasPosition && NEAR(o.fx, 0.4) && NEAR(o.fy, 0.7) && NEAR(o.size, 1.25),
              "stats lost its place in set %ld", (long)set);
    }
    CHECK([m overrideForControl:Find("journal") inSet:FNVLayoutSetPlay].hidden &&
          ![m overrideForControl:Find("journal") inSet:FNVLayoutSetMenu].hidden, "journal hide");
    CHECK(![m overrideForControl:Find("journal") inSet:FNVLayoutSetMenu].hasPosition,
          "a position appeared out of a hide flag");
    CHECK([m overrideForControl:Find("sneak") inSet:FNVLayoutSetMenu].hidden &&
          ![m overrideForControl:Find("sneak") inSet:FNVLayoutSetPlay].hidden, "sneak hide");
    // The old key is read once and taken away, and v2 is written in its place.
    CHECK([ud objectForKey:kV1] == nil, "v1 key left behind");
    CHECK([[ud objectForKey:kV2][@"stats"][@"menu"][@"x"] doubleValue] == 0.4, "v2 not written");
    [ud removeObjectForKey:kV2];
    [st resetAll];
}

// A device profile is a layout compiled in for one model of iPad: the default underneath the
// player's own changes, not a set of changes itself. What has to hold is that it is a floor
// the player can always get out from under, in both directions -- including showing a button
// the profile hides, which needs a stored "no" rather than an absent key.
static void TestDeviceProfile(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:kV2];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ios_layout_test_profile.json"];
    NSDictionary *profile = @{
        @"models": @[@"iPadTest1,1"], @"name": @"test iPad",
        @"layout": @{ @"jump":    @{ @"play": @{ @"x": @0.15, @"y": @0.35, @"size": @1.4 } },
                      @"journal": @{ @"play": @{ @"hide": @YES } },
                      @"stats":   @{ @"menu": @{ @"x": @0.2,  @"y": @0.9 } } } };
    [[NSJSONSerialization dataWithJSONObject:profile options:0 error:NULL] writeToFile:path atomically:YES];
    setenv("FNV_LAYOUT_PROFILE", path.UTF8String, 1);

    const FNVControl *jump = Find("jump"), *journal = Find("journal"), *stats = Find("stats");
    FNVLayoutStore *st = [FNVLayoutStore new];
    CHECK([st.profileName isEqualToString:@"test iPad"], "profile name: %s", st.profileName.UTF8String);

    // Untouched controls follow it, in the layout it names and no other.
    FNVControlOverride o = [st overrideForControl:jump inSet:FNVLayoutSetPlay];
    CHECK(o.hasPosition && NEAR(o.fx, 0.15) && NEAR(o.fy, 0.35) && NEAR(o.size, 1.4), "profile not applied");
    CHECK(![st isModifiedControl:jump inSet:FNVLayoutSetPlay], "profile counted as a player change");
    CHECK([st overrideForControl:stats inSet:FNVLayoutSetMenu].hasPosition &&
          ![st overrideForControl:stats inSet:FNVLayoutSetPlay].hasPosition, "profile leaked across layouts");
    CHECK([st overrideForControl:journal inSet:FNVLayoutSetPlay].hidden, "profile hide not applied");

    // The player wins, field by field: a size change leaves the profile's position in place.
    o.size = 0.8;
    [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];
    FNVControlOverride r = [st overrideForControl:jump inSet:FNVLayoutSetPlay];
    CHECK(NEAR(r.size, 0.8) && NEAR(r.fx, 0.15), "player size lost the profile position");
    CHECK([st isModifiedControl:jump inSet:FNVLayoutSetPlay], "player change not recorded");

    // Reset is back to the profile, not back to the table.
    [st resetControl:jump inSet:FNVLayoutSetPlay];
    r = [st overrideForControl:jump inSet:FNVLayoutSetPlay];
    CHECK(NEAR(r.size, 1.4) && NEAR(r.fx, 0.15), "reset went past the profile");

    // Putting a control back exactly where the profile has it stops overriding it.
    o = [st overrideForControl:jump inSet:FNVLayoutSetPlay];
    o.fx = 0.6; [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];
    CHECK([st isModifiedControl:jump inSet:FNVLayoutSetPlay], "move not recorded");
    o.fx = 0.15; [st setOverride:o forControl:jump inSet:FNVLayoutSetPlay];
    CHECK(![st isModifiedControl:jump inSet:FNVLayoutSetPlay], "a move onto the profile stayed an override");

    // Showing what the profile hides: an absent flag would mean "no opinion" and lose.
    FNVControlOverride j = [st overrideForControl:journal inSet:FNVLayoutSetPlay];
    j.hidden = NO;
    [st setOverride:j forControl:journal inSet:FNVLayoutSetPlay];
    CHECK(![st overrideForControl:journal inSet:FNVLayoutSetPlay].hidden, "profile overruled the player");
    CHECK([st isModifiedControl:journal inSet:FNVLayoutSetPlay], "showing it was not recorded");
    [st resetControl:journal inSet:FNVLayoutSetPlay];
    CHECK([st overrideForControl:journal inSet:FNVLayoutSetPlay].hidden, "reset lost the profile hide");

    // Without the profile the same defaults are the table's again.
    unsetenv("FNV_LAYOUT_PROFILE");
    [ud removeObjectForKey:kV2];
    FNVLayoutStore *plain = [FNVLayoutStore new];
    CHECK(plain.profileName == nil && ![plain overrideForControl:jump inSet:FNVLayoutSetPlay].hasPosition,
          "profile outlived the environment");
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
    [FNVLayoutStore.shared resetAll];
}

// The profiles that ship are hand-written data in a source file, which is where a typo in a
// control id or a position outside 0..1 comes from. Nothing else checks them: a profile for a
// device nobody here owns is never seen until somebody with that device runs it.
static void TestShippedProfilesAreWellFormed(void) {
    unsetenv("FNV_LAYOUT_PROFILE");
    NSArray *models = @[@"iPad15,7", @"iPad15,8", @"iPhone15,4", @"iPhone17,1", @"Mac17,5", @""];
    for (NSString *model in models) {
        // Reached through the same lookup the app uses, so a profile keyed to a model that is
        // spelled wrong simply never appears here, which is the point of the loop.
        NSDictionary *layout = FNVLayoutProfileForModel(model);
        if (!layout) continue;
        CHECK(FNVLayoutProfileNameForModel(model).length, "%s: profile with no name", model.UTF8String);
        [layout enumerateKeysAndObjectsUsingBlock:^(NSString *cid, NSDictionary *sets, BOOL *stop) {
            if ([cid isEqualToString:@"stickZone"]) {
                [sets enumerateKeysAndObjectsUsingBlock:^(NSString *sk, NSDictionary *f, BOOL *s2) {
                    BOOL play = [sk isEqualToString:@"play"];
                    CHECK(play || [sk isEqualToString:@"menu"], "%s: stickZone has no layout called %s",
                          model.UTF8String, sk.UTF8String);
                    CHECK(f[@"x"] && f[@"y"], "%s: stickZone missing x/y", model.UTF8String);
                    for (NSString *k in f) {
                        CHECK(([@[@"x", @"y"] containsObject:k]),
                              "%s: stickZone has unknown field %s", model.UTF8String, k.UTF8String);
                        double v = [f[k] doubleValue];
                        CHECK(v >= 0 && v <= 1, "%s: stickZone %s is %.3f", model.UTF8String, k.UTF8String, v);
                    }
                }];
                return;
            }
            const FNVControl *c = Find(cid.UTF8String);
            CHECK(c != NULL, "%s: no control called %s", model.UTF8String, cid.UTF8String);
            if (!c) return;
            [sets enumerateKeysAndObjectsUsingBlock:^(NSString *sk, NSDictionary *f, BOOL *s2) {
                BOOL play = [sk isEqualToString:@"play"];
                CHECK(play || [sk isEqualToString:@"menu"], "%s: %s has no layout called %s",
                      model.UTF8String, cid.UTF8String, sk.UTF8String);
                FNVLayoutSet set = play ? FNVLayoutSetPlay : FNVLayoutSetMenu;
                CHECK(FNVControlInSet(c, set), "%s: %s is not in the %s layout",
                      model.UTF8String, cid.UTF8String, sk.UTF8String);
                if (f[@"x"] || f[@"y"]) {
                    CHECK(f[@"x"] && f[@"y"], "%s: %s has half a position", model.UTF8String, cid.UTF8String);
                    for (NSString *k in @[@"x", @"y"]) {
                        double v = [f[k] doubleValue];
                        CHECK(v >= 0 && v <= 1, "%s: %s %s is %.3f", model.UTF8String, cid.UTF8String, k.UTF8String, v);
                    }
                }
                if (f[@"size"]) {
                    CGFloat lo, hi; FNVControlSizeRange(c, &lo, &hi);
                    double v = [f[@"size"] doubleValue];
                    CHECK(v >= lo && v <= hi, "%s: %s size is %.2f", model.UTF8String, cid.UTF8String, v);
                }
                if (f[@"hide"])
                    CHECK(!FNVControlIsEssential(c), "%s: %s cannot be hidden", model.UTF8String, cid.UTF8String);
                // The parentheses are load-bearing: the commas inside an array literal would
                // otherwise be read as more arguments to the macro.
                for (NSString *k in f)
                    CHECK(([@[@"x", @"y", @"size", @"hide"] containsObject:k]),
                          "%s: %s has an unknown field %s", model.UTF8String, cid.UTF8String, k.UTF8String);
            }];
        }];
    }
    // The profiles that ship today, reached the way a device reaches them.
    NSDictionary *a16 = FNVLayoutProfileForModel(@"iPad15,7");
    CHECK(a16 != nil, "the iPad (A16) profile is not reachable");
    CHECK(a16[@"tabl"][@"menu"][@"x"] != nil, "the A16 profile lost the moved journal tabs");
    NSDictionary *iphone15 = FNVLayoutProfileForModel(@"iPhone15,4");
    NSDictionary *iphone16p = FNVLayoutProfileForModel(@"iPhone17,1");
    CHECK(iphone15 != nil && [FNVLayoutProfileNameForModel(@"iPhone15,4") isEqualToString:@"iPhone"],
          "the default iPhone profile did not match iPhone15,4");
    CHECK([iphone16p isEqualToDictionary:iphone15],
          "prefix matching did not apply default iPhone profile to iPhone17,1");
    CHECK(iphone15[@"stick"] && iphone15[@"stickZone"] && iphone15[@"tabl"] &&
          iphone15[@"tabr"] && iphone15[@"journal"] && iphone15[@"stats"],
          "default iPhone profile missing expected controls");
    CHECK(FNVLayoutProfileForModel(@"iPad99,9") == nil, "an unknown model matched a profile");
}

static void TestRenderSizeMatchesDisplay(void) {
    // renderSizeForScale duplicates fnv_display_configure_scaled's rounding because the real
    // one cannot be called for a preview; this is what keeps the two from drifting.
    unsigned natives[][2] = { {2360, 1640}, {2732, 2048}, {2388, 1668}, {1600, 900}, {1024, 768}, {641, 481} };
    for (unsigned n = 0; n < 6; n++)
        for (unsigned pct = 50; pct <= 100; pct += 5) {
            fnv_display_configure_scaled(natives[n][0], natives[n][1], pct);
            CGSize want = CGSizeMake(fnv_display_width(), fnv_display_height());
            CGSize got = [FNVSettings renderSizeForScale:pct
                                                  output:CGSizeMake(fnv_output_width(), fnv_output_height())];
            CHECK(got.width == want.width && got.height == want.height,
                  "%ux%u @%u%%: preview %.0fx%.0f, real %.0fx%.0f", natives[n][0], natives[n][1], pct,
                  got.width, got.height, want.width, want.height);
        }
}

// ---- the movement stick ---------------------------------------------------------------------
// The stick used to be a zone in the overlay's touch handling and not an entry in the control
// table, which is why the layout editor had nothing to pick up. These pin three things: that
// untouched it is exactly what the overlay did before, that it moves and persists like the
// buttons, and that a layout stored before it was an entry is read whole.

// What the overlay did before, kept as the reference the untouched stick must still match: the
// ring rests 150 pt in from the safe area's left edge and 170 pt up from its bottom, and a touch
// that is not on a button takes hold of it if it begins in the left 40% of the view.
static CGPoint OldStickHome(CGRect bounds, UIEdgeInsets in) {
    return CGPointMake(in.left + 150, bounds.size.height - in.bottom - 170);
}
static BOOL OldInStickZone(CGRect bounds, CGPoint p) { return p.x < bounds.size.width * 0.40; }

static FNVLayoutSpace StickSpace(CGRect b, UIEdgeInsets in, CGFloat controlScale, CGFloat radius) {
    FNVLayoutSpace sp = Space(b, in, controlScale);
    sp.stickRadius = radius;
    return sp;
}

static const struct { const char *name; CGRect b; UIEdgeInsets in; } kScreens[] = {
    { "11-inch iPad",   { { 0, 0 }, { 1194, 834 } },  { 24, 0, 20, 0 } },
    { "13-inch iPad",   { { 0, 0 }, { 1366, 1024 } }, { 24, 0, 20, 0 } },
    { "Mac window",     { { 0, 0 }, { 1024, 768 } },  { 28, 0, 0, 0 } },
    { "phone, sideways",{ { 0, 0 }, { 852, 393 } },   { 0, 59, 21, 59 } },
    { "small phone",    { { 0, 0 }, { 667, 375 } },   { 0, 0, 0, 0 } },
};
#define kScreenCount (sizeof kScreens / sizeof kScreens[0])

static void TestStickDefaults(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    int sticks = 0;
    for (NSUInteger i = 0; i < kFNVControlCount; i++) if (kFNVControls[i].kind == FNVControlStick) sticks++;
    CHECK(sticks == 1, "%d stick entries in the table, want exactly one", sticks);
    const FNVControl *stick = FNVLayoutStickControl();
    // (By content: the table is a `static const` array in a header, so each file has its own copy
    // and the store's pointer is not this file's.)
    CHECK(stick && !strcmp(stick->id, "stick") && stick->kind == FNVControlStick, "the stick is not the control called \"stick\"");
    CHECK(kFNVControls[0].kind == FNVControlStick, "the stick is not first in the table: the editor draws in table order, and it is the layer every button has to stay over");
    if (!stick) return;

    // In both layouts, in every mode, and not hideable: the zone it replaces never looked at
    // the mode, and a player who hid it would have no way to walk or to move through a menu.
    CHECK(FNVControlInSet(stick, FNVLayoutSetPlay) && FNVControlInSet(stick, FNVLayoutSetMenu), "stick is not in both layouts");
    CHECK(FNVControlIsEssential(stick) && !FNVControlIsAnchored(stick), "stick essential/anchored: %d/%d",
          FNVControlIsEssential(stick), FNVControlIsAnchored(stick));
    uint8_t modes[] = { FNVModeSheathed, FNVModeDrawn, FNVModeMenu, FNVModeMenu | FNVModeJournal, FNVModeFrontend, FNVModeDialogue };
    for (size_t k = 0; k < sizeof modes; k++) CHECK(stick->modes & modes[k], "stick missing in mode %#x", modes[k]);

    // Untouched, on every screen, at every control size and every Movement stick radius: the
    // ring where the overlay put it, as big as the setting says (and not as big as the control
    // size says), and the zone the left 40% of the view and nothing else.
    CGFloat radii[] = { 40, 62, 110 };
    for (size_t sc = 0; sc < kScreenCount; sc++)
        for (CGFloat s = 0.6; s <= 1.61; s += 0.5)
            for (int r = 0; r < 3; r++)
                for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++) {
                    FNVLayoutSpace sp = StickSpace(kScreens[sc].b, kScreens[sc].in, s, radii[r]);
                    FNVPlacement p = FNVLayoutResolve(stick, set, sp);
                    CGPoint old = OldStickHome(kScreens[sc].b, kScreens[sc].in);
                    CHECK(NEAR(p.center.x, old.x) && NEAR(p.center.y, old.y),
                          "%s, scale %.1f, radius %.0f: ring at %.1f,%.1f, was %.1f,%.1f", kScreens[sc].name, s, radii[r],
                          p.center.x, p.center.y, old.x, old.y);
                    CHECK(NEAR(p.radius, radii[r]), "%s: ring radius %.1f at scale %.1f, setting %.0f", kScreens[sc].name, p.radius, s, radii[r]);
                    CHECK(!p.hidden, "stick hidden by default");
                    CGRect b = kScreens[sc].b, zone = FNVLayoutStickZone(stick, set, sp, b);
                    CHECK(NEAR(zone.origin.x, 0) && NEAR(zone.origin.y, 0) && NEAR(zone.size.width, b.size.width * 0.40) &&
                          NEAR(zone.size.height, b.size.height), "%s: untouched zone is %.1f,%.1f %.1fx%.1f", kScreens[sc].name,
                          zone.origin.x, zone.origin.y, zone.size.width, zone.size.height);
                    // The question the touch handling asks, against the one it used to: every
                    // point of the view, a pixel apart, and the seam at 40% to a tenth of one.
                    int disagree = 0;
                    for (CGFloat x = 0; x < b.size.width; x += 1) for (CGFloat y = 0; y < b.size.height; y += 7)
                        if (CGRectContainsPoint(zone, CGPointMake(x, y)) != OldInStickZone(b, CGPointMake(x, y))) disagree++;
                    CGFloat seam = b.size.width * 0.40;
                    for (CGFloat x = seam - 1; x <= seam + 1; x += 0.1)
                        if (CGRectContainsPoint(zone, CGPointMake(x, 100)) != OldInStickZone(b, CGPointMake(x, 100))) disagree++;
                    CHECK(disagree == 0, "%s: zone and the old 40%% test disagree at %d points", kScreens[sc].name, disagree);
                }
    // With no setting passed in the ring is the table's own radius.
    FNVLayoutSpace none = StickSpace(kScreens[0].b, kScreens[0].in, 1.0, 0);
    CHECK(NEAR(FNVLayoutResolve(stick, FNVLayoutSetPlay, none).radius, 62), "no setting: ring is not the table's 62");
    CGFloat lo, hi; FNVControlSizeRange(stick, &lo, &hi);
    CHECK(NEAR(lo, 0.7) && NEAR(hi, 1.6), "stick size range is %.2f..%.2f", lo, hi);
    // ...and that range keeps the product with the Settings slider (40..110 pt) between a ring
    // the thumb dot (23 pt radius) fits in and one that is not most of a phone's height.
    CHECK(40 * lo > 23 && 110 * hi < 180, "stick size range gives rings of %.0f..%.0f pt", 40 * lo, 110 * hi);
    [st resetAll];
}

static void TestStickMoves(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *stick = FNVLayoutStickControl();
    CGRect bounds = kScreens[0].b; UIEdgeInsets in = kScreens[0].in;
    FNVLayoutSpace sp = StickSpace(bounds, in, 1.0, 62);
    CGRect defZone = CGRectMake(0, 0, bounds.size.width * 0.40, bounds.size.height);

    // Moving the stick ring moves only the ring; the touch zone stays where it is.
    FNVControlOverride o = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = 0.80; o.fy = 0.65;
    [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    FNVPlacement p = FNVLayoutResolve(stick, FNVLayoutSetPlay, sp);
    CGFloat ex = CGRectGetMinX(sp.safe) + sp.safe.size.width * 0.80, ey = CGRectGetMinY(sp.safe) + sp.safe.size.height * 0.65;
    CHECK(NEAR(p.center.x, ex) && NEAR(p.center.y, ey), "stick ring at %.1f,%.1f, want %.1f,%.1f", p.center.x, p.center.y, ex, ey);
    CHECK([st isModifiedControl:stick inSet:FNVLayoutSetPlay] && ![st isModifiedControl:stick inSet:FNVLayoutSetMenu],
          "moving the stick in Gameplay touched Menus");
    CHECK(![st isStickZoneModifiedInSet:FNVLayoutSetPlay], "moving the stick marked the stick zone modified");
    CGRect zone = FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, bounds);
    CHECK(CGRectEqualToRect(zone, defZone), "moving the stick ring moved its zone (got %.1f,%.1f %.1fx%.1f)",
          zone.origin.x, zone.origin.y, zone.size.width, zone.size.height);

    // Moving the stick zone moves only the zone (per layout); the stick ring does not follow it.
    CGPoint old = OldStickHome(bounds, in);
    [st setStickZoneOverride:(FNVStickZoneOverride){ YES, 0.80, 0.50 } inSet:FNVLayoutSetPlay];
    CHECK([st isStickZoneModifiedInSet:FNVLayoutSetPlay] && ![st isStickZoneModifiedInSet:FNVLayoutSetMenu],
          "moving Gameplay stick zone touched Menus");
    CGRect movedZone = FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, bounds);
    CGFloat zw = bounds.size.width * 0.40;
    CGRect want = CGRectMake(bounds.size.width * 0.80 - zw * 0.5, 0, zw, bounds.size.height);
    CHECK(NEAR(movedZone.origin.x, want.origin.x) && NEAR(movedZone.origin.y, want.origin.y) &&
          NEAR(movedZone.size.width, want.size.width) && NEAR(movedZone.size.height, want.size.height),
          "moved zone %.1f,%.1f %.1fx%.1f, want %.1f,%.1f %.1fx%.1f", movedZone.origin.x, movedZone.origin.y,
          movedZone.size.width, movedZone.size.height, want.origin.x, want.origin.y, want.size.width, want.size.height);
    CHECK(!CGRectContainsPoint(movedZone, CGPointMake(100, 400)), "the old zone still takes touches after being moved away");
    CHECK(CGRectContainsPoint(movedZone, CGPointMake(ex, ey)), "a touch in the moved zone did not hit");
    // The other layout's stick and zone stay untouched.
    FNVPlacement menu = FNVLayoutResolve(stick, FNVLayoutSetMenu, sp);
    CHECK(NEAR(menu.center.x, old.x) && NEAR(menu.center.y, old.y), "Menus' stick moved with Gameplay's");
    CGRect mzone = FNVLayoutStickZone(stick, FNVLayoutSetMenu, sp, bounds);
    CHECK(CGRectEqualToRect(mzone, defZone), "Menus' zone moved with Gameplay's");

    // Size is the ring's, not the zone's, and multiplies the Movement stick radius.
    o.size = 1.5; [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    p = FNVLayoutResolve(stick, FNVLayoutSetPlay, sp);
    CHECK(NEAR(p.radius, 93), "size 1.5 of radius 62 is %.1f", p.radius);
    CHECK(CGRectEqualToRect(FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, bounds), movedZone), "resizing the stick moved its zone");
    o.size = 9; [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    CHECK(NEAR(FNVLayoutResolve(stick, FNVLayoutSetPlay, sp).radius, 62 * 1.6), "size not held to the stick's range (high)");
    o.size = 0.1; [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    CHECK(NEAR(FNVLayoutResolve(stick, FNVLayoutSetPlay, sp).radius, 62 * 0.7), "size not held to the stick's range (low)");
    // Hiding is not offered for it, and not honoured if something asks.
    o.size = 1; o.hidden = YES; [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    CHECK(!FNVLayoutResolve(stick, FNVLayoutSetPlay, sp).hidden, "the stick can be hidden");

    // Anywhere the stick or zone is put, on any screen: ring stays in safe area, zone stays non-empty inside bounds.
    for (size_t sc = 0; sc < kScreenCount; sc++) {
        FNVLayoutSpace s2 = StickSpace(kScreens[sc].b, kScreens[sc].in, 1.0, 62);
        for (double fx = 0; fx <= 1.001; fx += 0.125) for (double fy = 0; fy <= 1.001; fy += 0.125) {
            FNVControlOverride m = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
            m.hasPosition = YES; m.fx = fx; m.fy = fy; m.size = 1; m.hidden = NO;
            [st setOverride:m forControl:stick inSet:FNVLayoutSetPlay];
            [st setStickZoneOverride:(FNVStickZoneOverride){ YES, fx, fy } inSet:FNVLayoutSetPlay];
            FNVPlacement q = FNVLayoutResolve(stick, FNVLayoutSetPlay, s2);
            CGRect z = FNVLayoutStickZone(stick, FNVLayoutSetPlay, s2, kScreens[sc].b);
            CHECK(q.center.x - q.radius >= s2.safe.origin.x - 0.01 && q.center.x + q.radius <= CGRectGetMaxX(s2.safe) + 0.01 &&
                  q.center.y - q.radius >= s2.safe.origin.y - 0.01 && q.center.y + q.radius <= CGRectGetMaxY(s2.safe) + 0.01,
                  "%s: ring off the safe area at %.3f,%.3f", kScreens[sc].name, fx, fy);
            CHECK(!CGRectIsNull(z) && !CGRectIsEmpty(z) && CGRectContainsRect(kScreens[sc].b, z),
                  "%s: zone %.0f,%.0f %.0fx%.0f out of bounds at %.3f,%.3f", kScreens[sc].name,
                  z.origin.x, z.origin.y, z.size.width, z.size.height, fx, fy);
        }
    }
    [st resetAll];
}

static void TestStickPersistence(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll]; [st flush];
    const FNVControl *stick = FNVLayoutStickControl();
    CHECK([ud objectForKey:kV2] == nil, "reset left a key behind");

    FNVControlOverride o = [st overrideForControl:stick inSet:FNVLayoutSetMenu];
    o.hasPosition = YES; o.fx = 0.7; o.fy = 0.4; o.size = 1.3;
    [st setOverride:o forControl:stick inSet:FNVLayoutSetMenu];
    o = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = 0.85; o.fy = 0.6;
    [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    [st setStickZoneOverride:(FNVStickZoneOverride){ YES, 0.75, 0.5 } inSet:FNVLayoutSetPlay];
    [st setStickZoneOverride:(FNVStickZoneOverride){ YES, 0.35, 0.5 } inSet:FNVLayoutSetMenu];
    [st flush];

    // On disk it is in the key that was already there: nothing to migrate for a newer build.
    NSDictionary *raw = [ud objectForKey:kV2];
    CHECK([raw[@"stick"][@"menu"][@"x"] doubleValue] == 0.7 && [raw[@"stick"][@"menu"][@"size"] doubleValue] == 1.3, "menu entry not written");
    CHECK([raw[@"stick"][@"play"][@"y"] doubleValue] == 0.6 && raw[@"stick"][@"play"][@"size"] == nil, "play entry written wrong");
    CHECK([raw[@"stickZone"][@"play"][@"x"] doubleValue] == 0.75 && [raw[@"stickZone"][@"menu"][@"x"] doubleValue] == 0.35, "stickZone not written");
    CHECK(raw[@"stick"][@"play"][@"hide"] == nil && raw[@"stick"][@"menu"][@"hide"] == nil, "a hide flag was written for the stick");
    CHECK([ud objectForKey:@"fnv.layout.overrides.v3"] == nil, "a new key appeared");

    // A relaunch reads the same placement and the same independent zones.
    FNVLayoutStore *again = [FNVLayoutStore new];
    CGRect b = kScreens[0].b; FNVLayoutSpace sp = StickSpace(b, kScreens[0].in, 1.0, 62);
    for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++) {
        FNVControlOverride r = [again overrideForControl:stick inSet:set];
        FNVControlOverride w = [st overrideForControl:stick inSet:set];
        CHECK(r.hasPosition && NEAR(r.fx, w.fx) && NEAR(r.fy, w.fy) && NEAR(r.size, w.size), "set %ld did not round trip", (long)set);
        FNVStickZoneOverride zr = [again stickZoneOverrideInSet:set];
        FNVStickZoneOverride zw = [st stickZoneOverrideInSet:set];
        CHECK(zr.hasPosition && NEAR(zr.fx, zw.fx) && NEAR(zr.fy, zw.fy), "zone set %ld did not round trip", (long)set);
    }
    CHECK(NEAR([again overrideForControl:stick inSet:FNVLayoutSetMenu].size, 1.3), "size did not round trip");
    CGRect z1 = FNVLayoutStickZone(stick, FNVLayoutSetMenu, sp, b);
    CGRect z2 = FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, b);
    CHECK(!CGRectEqualToRect(z1, z2), "both layouts have the same zone after being moved to different places");

    // Resetting the zone leaves the stick and the other layout's zone untouched.
    [st resetStickZoneInSet:FNVLayoutSetMenu]; [st flush];
    CHECK([ud objectForKey:kV2][@"stickZone"][@"menu"] == nil && [ud objectForKey:kV2][@"stickZone"][@"play"] != nil, "reset one zone took both");
    CHECK([ud objectForKey:kV2][@"stick"][@"menu"] != nil, "resetting zone removed stick ring");
    CGRect mz = FNVLayoutStickZone(stick, FNVLayoutSetMenu, sp, b);
    CHECK(NEAR(mz.origin.x, 0) && NEAR(mz.size.width, b.size.width * 0.40), "reset did not bring the zone home");
    // Putting everything back removes all overrides.
    [st resetControl:stick inSet:FNVLayoutSetMenu];
    o = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
    o.hasPosition = NO; o.size = 1.0; [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    [st setStickZoneOverride:(FNVStickZoneOverride){ NO, 0, 0 } inSet:FNVLayoutSetPlay];
    CHECK(![st isModifiedControl:stick inSet:FNVLayoutSetPlay] && ![st isStickZoneModifiedInSet:FNVLayoutSetPlay] && ![st hasAnyOverrides],
          "entry survived being set to defaults");

    // Hostile or hand-edited: half a position, out of range, a hide flag, the wrong layout name.
    [ud setObject:@{ @"stick": @{ @"play": @{ @"x": @7, @"y": @-2, @"size": @9, @"hide": @YES },
                                  @"menu": @{ @"x": @0.5 },
                                  @"nowhere": @{ @"x": @0.1, @"y": @0.1 } },
                     @"stickZone": @{ @"play": @{ @"x": @-3, @"y": @5 }, @"menu": @{ @"x": @0.5 } } } forKey:kV2];
    FNVLayoutStore *bad = [FNVLayoutStore new];
    FNVControlOverride pb = [bad overrideForControl:stick inSet:FNVLayoutSetPlay];
    CHECK(pb.hasPosition && NEAR(pb.fx, 1) && NEAR(pb.fy, 0), "position not clamped: %.2f,%.2f", pb.fx, pb.fy);
    CHECK(![bad overrideForControl:stick inSet:FNVLayoutSetMenu].hasPosition, "half a position was completed with a guess");
    FNVStickZoneOverride zb = [bad stickZoneOverrideInSet:FNVLayoutSetPlay];
    CHECK(zb.hasPosition && NEAR(zb.fx, 0) && NEAR(zb.fy, 1), "zone not clamped: %.2f,%.2f", zb.fx, zb.fy);
    CHECK(![bad stickZoneOverrideInSet:FNVLayoutSetMenu].hasPosition, "half a zone position was completed with a guess");
    [ud removeObjectForKey:kV2];
    [st resetAll];
}

// A layout the build before this one wrote -- the shape on the owner's iPad -- must come out of
// this build whole, the stick at its table default, and must go back to the same bytes once the
// stick has been moved and put back. Nothing is thrown away and nothing is half-read.
static void TestStickMigration(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll]; [st flush];
    const FNVControl *stick = FNVLayoutStickControl();
    NSDictionary *before = @{
        @"jump":    @{ @"play": @{ @"x": @0.7784, @"y": @0.6055 } },
        @"sneak":   @{ @"play": @{ @"x": @0.7169, @"y": @0.6986, @"size": @1.2 }, @"menu": @{ @"hide": @YES } },
        @"tabl":    @{ @"menu": @{ @"x": @0.1467, @"y": @0.144, @"size": @0.9 } },
        @"stats":   @{ @"menu": @{ @"x": @0.9208, @"y": @0.7044 }, @"play": @{ @"x": @0.3, @"y": @0.2, @"size": @1.4, @"hide": @NO } },
        @"journal": @{ @"play": @{ @"hide": @YES } },
    };
    [ud setObject:before forKey:kV2];
    FNVLayoutStore *m = [FNVLayoutStore new];

    // Every field of every entry reads as it was written.
    CHECK([m hasAnyOverrides], "a stored layout read as empty");
    FNVControlOverride j = [m overrideForControl:Find("jump") inSet:FNVLayoutSetPlay];
    CHECK(j.hasPosition && NEAR(j.fx, 0.7784) && NEAR(j.fy, 0.6055) && NEAR(j.size, 1), "jump changed");
    FNVControlOverride sn = [m overrideForControl:Find("sneak") inSet:FNVLayoutSetPlay];
    CHECK(sn.hasPosition && NEAR(sn.fx, 0.7169) && NEAR(sn.size, 1.2) && !sn.hidden, "sneak (play) changed");
    CHECK([m overrideForControl:Find("sneak") inSet:FNVLayoutSetMenu].hidden, "sneak hide (menu) lost");
    FNVControlOverride tl = [m overrideForControl:Find("tabl") inSet:FNVLayoutSetMenu];
    CHECK(tl.hasPosition && NEAR(tl.fx, 0.1467) && NEAR(tl.fy, 0.144) && NEAR(tl.size, 0.9), "tabl changed");
    FNVControlOverride sp1 = [m overrideForControl:Find("stats") inSet:FNVLayoutSetPlay];
    CHECK(sp1.hasPosition && NEAR(sp1.size, 1.4) && !sp1.hidden, "stats (play) changed");
    CHECK([m overrideForControl:Find("journal") inSet:FNVLayoutSetPlay].hidden, "journal hide lost");

    // The stick has no entry, so it is the table's.
    for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++)
        CHECK(![m isModifiedControl:stick inSet:set] && ![m overrideForControl:stick inSet:set].hasPosition,
              "the stick was given an entry out of nothing");

    // Moving it adds one key and leaves everything else on the device as it was.
    FNVControlOverride o = [m overrideForControl:stick inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = 0.8; o.fy = 0.7; [m setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    [m flush];
    NSMutableDictionary *rest = [[ud objectForKey:kV2] mutableCopy];
    CHECK(rest[@"stick"] != nil, "the stick was not written");
    [rest removeObjectForKey:@"stick"];
    CHECK([rest isEqualToDictionary:before], "moving the stick changed other entries: %s", rest.description.UTF8String);
    // ...and putting it back leaves exactly what was there to begin with.
    [m resetControl:stick inSet:FNVLayoutSetPlay]; [m flush];
    CHECK([[ud objectForKey:kV2] isEqualToDictionary:before], "putting the stick back did not restore the stored layout");

    // A layout older than v2: still folded into both layouts, the key still taken away, the
    // stick still the table's.
    [ud removeObjectForKey:kV2];
    [ud setObject:@{ @"stats": @{ @"x": @0.4, @"y": @0.7, @"size": @1.25 }, @"journal": @{ @"hidePlay": @YES } } forKey:kV1];
    FNVLayoutStore *old = [FNVLayoutStore new];
    for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++) {
        FNVControlOverride s = [old overrideForControl:Find("stats") inSet:set];
        CHECK(s.hasPosition && NEAR(s.fx, 0.4) && NEAR(s.size, 1.25), "v1 stats lost its place in set %ld", (long)set);
        CHECK(![old isModifiedControl:stick inSet:set], "v1 migration gave the stick an entry");
    }
    CHECK([ud objectForKey:kV1] == nil && [ud objectForKey:kV2][@"stats"] != nil && [ud objectForKey:kV2][@"stick"] == nil,
          "v1 migration left the keys wrong");
    [ud removeObjectForKey:kV2];
    [st resetAll];
}

// A device profile can place the stick like any control, and Reset lands on it.
static void TestStickInProfile(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:kV2];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ios_layout_test_stick_profile.json"];
    NSDictionary *profile = @{ @"models": @[@"iPadTest1,1"], @"name": @"test iPad with a stick",
        @"layout": @{ @"stick": @{ @"play": @{ @"x": @0.78, @"y": @0.62, @"size": @1.2 } } } };
    [[NSJSONSerialization dataWithJSONObject:profile options:0 error:NULL] writeToFile:path atomically:YES];
    setenv("FNV_LAYOUT_PROFILE", path.UTF8String, 1);
    const FNVControl *stick = FNVLayoutStickControl();
    FNVLayoutStore *st = [FNVLayoutStore new];
    FNVControlOverride o = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
    CHECK(o.hasPosition && NEAR(o.fx, 0.78) && NEAR(o.fy, 0.62) && NEAR(o.size, 1.2), "the profile's stick was not applied");
    CHECK(![st overrideForControl:stick inSet:FNVLayoutSetMenu].hasPosition, "the profile's stick leaked into Menus");
    CHECK(![st isModifiedControl:stick inSet:FNVLayoutSetPlay], "the profile's stick counts as a player change");
    // The player moves it, then resets: back on the profile, not the table.
    o.fx = 0.3; [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    CHECK(NEAR([st overrideForControl:stick inSet:FNVLayoutSetPlay].fx, 0.3) && NEAR([st overrideForControl:stick inSet:FNVLayoutSetPlay].fy, 0.62),
          "the player's x did not win over the profile's");
    [st resetControl:stick inSet:FNVLayoutSetPlay];
    CHECK(NEAR([st overrideForControl:stick inSet:FNVLayoutSetPlay].fx, 0.78), "reset went past the profile");
    unsetenv("FNV_LAYOUT_PROFILE");
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
    [ud removeObjectForKey:kV2];

    // The profile that ships says nothing about the stick, so on that iPad it is the table's.
    NSDictionary *a16 = FNVLayoutProfileForModel(@"iPad15,7");
    CHECK(a16 != nil && a16[@"stick"] == nil, "the iPad (A16) profile unexpectedly places the stick");
    [FNVLayoutStore.shared resetAll];
}

// ---- the overlay's touch handling --------------------------------------------------------------
// FNVGameplayTouchView.m, the real one, handed fake touches. The overlay's own touch methods are
// what the finger reaches; nothing here calls into its internals except to read which touch holds
// the stick and where the ring is.
@interface FakeTouch : UITouch @property (nonatomic) CGPoint at; @end
@implementation FakeTouch - (CGPoint)locationInView:(UIView *)view { return self.at; } @end

static int gBecameFirstResponder;
@interface TestOverlay : FNVGameplayTouchView @property (nonatomic) UIEdgeInsets insets; @end
@implementation TestOverlay
- (UIEdgeInsets)safeAreaInsets { return self.insets; }
// The keyboard is raised by taking focus; a view with no window refuses it, so what is counted is the asking.
- (BOOL)becomeFirstResponder { gBecameFirstResponder++; return [super becomeFirstResponder]; }
@end
@interface FakeEvent : UIEvent @property (nonatomic, copy) NSSet<UITouch *> *all; @end
@implementation FakeEvent - (NSSet<UITouch *> *)allTouches { return self.all; } @end

static float gMoveX, gMoveY;
static TestOverlay *OpenOverlay(CGRect bounds, UIEdgeInsets in, CGFloat radius) {
    TestOverlay *v = [[TestOverlay alloc] initWithFrame:bounds];
    v.insets = in; v.movementRadius = radius; v.controlScale = 1.0;
    v.movementDeadZone = 0; // legacy geometry assertions; dead-zone behavior tested separately
    gMoveX = gMoveY = 0;
    v.movementChanged = ^(float x, float y) { gMoveX = x; gMoveY = y; };
    [v setNeedsLayout]; [v layoutIfNeeded];
    return v;
}
static FakeTouch *Down(UIView *v, CGFloat x, CGFloat y) {
    FakeTouch *t = [FakeTouch new]; t.at = CGPointMake(x, y);
    [(FNVGameplayTouchView *)v touchesBegan:[NSSet setWithObject:t] withEvent:nil];
    return t;
}
static void Move(UIView *v, FakeTouch *t, CGFloat x, CGFloat y) {
    t.at = CGPointMake(x, y);
    [(FNVGameplayTouchView *)v touchesMoved:[NSSet setWithObject:t] withEvent:nil];
}
static void Up(UIView *v, FakeTouch *t) { [(FNVGameplayTouchView *)v touchesEnded:[NSSet setWithObject:t] withEvent:nil]; }
static id Peek(UIView *v, NSString *ivar) { return [v valueForKey:ivar]; }
static CGPoint Ring(UIView *v) { return [[v valueForKey:@"_stickRing"] center]; }

static void TestStickTouchHandling(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *stick = FNVLayoutStickControl();
    CGRect b = kScreens[0].b; UIEdgeInsets in = kScreens[0].in;
    TestOverlay *v = OpenOverlay(b, in, 62);

    // As it always was. A touch in the left 40% takes the stick, anywhere in it, and the ring
    // jumps under the finger; moving the finger a ring's radius is full speed; lifting it puts
    // movement back to neutral and the ring back at its resting place.
    CGPoint home = OldStickHome(b, in);
    CHECK(NEAR(Ring(v).x, home.x) && NEAR(Ring(v).y, home.y), "ring rests at %.1f,%.1f, was %.1f,%.1f", Ring(v).x, Ring(v).y, home.x, home.y);
    FakeTouch *a = Down(v, 100, 400);
    CHECK(Peek(v, @"_moveTouch") == a && Peek(v, @"_lookTouch") == nil, "a touch at 100,400 did not take the stick");
    CHECK(NEAR(Ring(v).x, 100) && NEAR(Ring(v).y, 400), "ring did not come to the finger: %.1f,%.1f", Ring(v).x, Ring(v).y);
    Move(v, a, 162, 400);
    CHECK(NEAR(gMoveX, 1) && NEAR(gMoveY, 0), "a radius to the right is %.2f,%.2f", gMoveX, gMoveY);
    Move(v, a, 100, 369);
    CHECK(NEAR(gMoveX, 0) && NEAR(gMoveY, 0.5), "half a radius up is %.2f,%.2f", gMoveX, gMoveY);
    Move(v, a, 100, 100);
    CHECK(NEAR(gMoveX, 0) && NEAR(gMoveY, 1), "far past a radius up is %.2f,%.2f, want it held at 1", gMoveX, gMoveY);
    gMoveX = gMoveY = 9;
    Up(v, a);
    CHECK(NEAR(gMoveX, 0) && NEAR(gMoveY, 0), "lifting the finger left movement at %.2f,%.2f", gMoveX, gMoveY);
    CHECK(Peek(v, @"_moveTouch") == nil, "the stick still held after the finger lifted");
    [v layoutIfNeeded];
    CHECK(NEAR(Ring(v).x, home.x) && NEAR(Ring(v).y, home.y), "ring did not return home: %.1f,%.1f", Ring(v).x, Ring(v).y);

    // A new touch sets a new origin: the next one lands somewhere else and the ring follows.
    FakeTouch *c = Down(v, 300, 200);
    CHECK(Peek(v, @"_moveTouch") == c && NEAR(Ring(v).x, 300) && NEAR(Ring(v).y, 200), "a second touch did not set a new origin");
    // A second finger in the zone while the first holds the stick is not a second stick, and
    // not the camera either: it was dropped, and still is.
    FakeTouch *d = Down(v, 200, 600);
    CHECK(Peek(v, @"_moveTouch") == c && Peek(v, @"_lookTouch") == nil, "a second finger in the zone was given a job");
    Up(v, d); Up(v, c);

    // The seam. 40% of 1194 is 477.6: a touch on one side is the stick, on the other the camera.
    FakeTouch *e = Down(v, 477.5, 300);
    CHECK(Peek(v, @"_moveTouch") == e, "477.5 is not the stick");
    Up(v, e);
    FakeTouch *f = Down(v, 477.7, 300);
    CHECK(Peek(v, @"_moveTouch") == nil && Peek(v, @"_lookTouch") == f, "477.7 is not the camera");
    Up(v, f);

    // Moved the ring alone: the zone stays at the left 40% while the resting ring moves.
    FNVControlOverride o = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = 0.80; o.fy = 0.65; o.size = 1.5;
    [st setOverride:o forControl:stick inSet:FNVLayoutSetPlay];
    [v setNeedsLayout]; [v layoutIfNeeded];
    FNVLayoutSpace sp = StickSpace(b, in, 1.0, 62);
    FNVPlacement p = FNVLayoutResolve(stick, FNVLayoutSetPlay, sp);
    CHECK(NEAR(Ring(v).x, p.center.x) && NEAR(Ring(v).y, p.center.y), "the overlay's ring is not where the resolver puts it: %.1f,%.1f vs %.1f,%.1f",
          Ring(v).x, Ring(v).y, p.center.x, p.center.y);
    CHECK(NEAR([Peek(v, @"_stickRing") bounds].size.width / 2, 93), "the ring is not 1.5x the radius setting");
    FakeTouch *g1 = Down(v, 100, 400);
    CHECK(Peek(v, @"_moveTouch") == g1 && Peek(v, @"_lookTouch") == nil, "moving the ring moved the zone too");
    Up(v, g1);

    // Move the stick zone independently to the right side: now the old left zone is camera and the right side is stick.
    [st setStickZoneOverride:(FNVStickZoneOverride){ YES, 0.80, 0.50 } inSet:FNVLayoutSetPlay];
    [v setNeedsLayout]; [v layoutIfNeeded];
    FakeTouch *g = Down(v, 100, 400);
    CHECK(Peek(v, @"_moveTouch") == nil && Peek(v, @"_lookTouch") == g, "the old zone still takes the stick after the zone was moved away");
    Up(v, g);
    FakeTouch *h = Down(v, p.center.x + 10, p.center.y - 10);
    CHECK(Peek(v, @"_moveTouch") == h, "a touch inside the moved zone did not take the stick");
    // Full speed is a ring's radius -- the moved ring's, 93, not the setting's 62.
    Move(v, h, p.center.x + 10 + 93, p.center.y - 10);
    CHECK(NEAR(gMoveX, 1), "full speed at %.2f after one ring radius", gMoveX);
    Move(v, h, p.center.x + 10 + 46.5, p.center.y - 10);
    CHECK(NEAR(gMoveX, 0.5), "half a ring radius is %.2f, want 0.5", gMoveX);
    Up(v, h);
    CHECK(NEAR(gMoveX, 0) && NEAR(gMoveY, 0), "lifting a finger from the moved stick left movement at %.2f,%.2f", gMoveX, gMoveY);

    // A button inside the zone is still a button: controls are asked first.
    FNVControlOverride jo = [st overrideForControl:Find("jump") inSet:FNVLayoutSetPlay];
    jo.hasPosition = YES; jo.fx = 0.80; jo.fy = 0.65 - 0.2;
    [st setOverride:jo forControl:Find("jump") inSet:FNVLayoutSetPlay];
    [v setNeedsLayout]; [v layoutIfNeeded];
    FNVPlacement jp = FNVLayoutResolve(Find("jump"), FNVLayoutSetPlay, sp);
    CHECK(CGRectContainsPoint(FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, b), jp.center), "test set-up: Jump is not inside the zone");
    g_padCalls = 0;
    FakeTouch *k = Down(v, jp.center.x, jp.center.y);
    CHECK(Peek(v, @"_moveTouch") == nil && g_padCalls == 1 && g_padMask == 0x8000 && g_padDown == 1, "Jump inside the zone was not Jump");
    Up(v, k);
    CHECK(g_padDown == 0, "Jump stayed down");

    // Menus have their own stick and zone. Moved there and not in Gameplay, the overlay follows each.
    [st resetAll];
    FNVControlOverride mo = [st overrideForControl:stick inSet:FNVLayoutSetMenu];
    mo.hasPosition = YES; mo.fx = 0.5; mo.fy = 0.5;
    [st setOverride:mo forControl:stick inSet:FNVLayoutSetMenu];
    [st setStickZoneOverride:(FNVStickZoneOverride){ YES, 0.6, 0.5 } inSet:FNVLayoutSetMenu];
    [v setNeedsLayout]; [v layoutIfNeeded];
    CHECK(NEAR(Ring(v).x, home.x) && NEAR(Ring(v).y, home.y), "Menus' stick moved the ring in play");
    [v setValue:@(FNVModeMenu) forKey:@"_gameMode"];
    [v setNeedsLayout]; [v layoutIfNeeded];
    FNVPlacement mp = FNVLayoutResolve(stick, FNVLayoutSetMenu, sp);
    CHECK(NEAR(Ring(v).x, mp.center.x) && NEAR(Ring(v).y, mp.center.y), "in a menu the ring is not at Menus' place");
    FakeTouch *mt = Down(v, 100, 400);
    CHECK(Peek(v, @"_moveTouch") != mt, "in a menu the old zone still took the stick");
    Up(v, mt);
    [v setValue:@0 forKey:@"_gameMode"];
    [st resetAll];
    v.movementDeadZone=0.10;
    [v setNeedsLayout];[v layoutIfNeeded];
    FakeTouch *small=Down(v,100,400);
    Move(v,small,103,400);
    CHECK(NEAR(gMoveX,0) && NEAR(gMoveY,0), "dead zone emitted movement");
    Move(v,small,162,400);
    CHECK(NEAR(gMoveX,1), "dead zone lost full speed");
    Up(v,small);
}

// The overlay has no gestures. The one it had counted the touches in the event and, on the third,
// raised or lowered the keyboard and swallowed that touch -- so in a fight, with the stick, the
// camera and a button, the button was dropped and the keyboard came up. Three fingers are now three
// fingers: each does what it lands on, and nothing asks for the keyboard.
static void TestNoGestures(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    CGRect b = kScreens[0].b; UIEdgeInsets in = kScreens[0].in;
    TestOverlay *v = OpenOverlay(b, in, 62);
    FNVPlacement pp = FNVLayoutResolve(Find("primary"), FNVLayoutSetPlay, StickSpace(b, in, 1.0, 62));
    gBecameFirstResponder = 0; g_padCalls = 0;

    // Landing one at a time, as they do: the event each time has everything that is down so far.
    FakeEvent *ev = [FakeEvent new];
    FakeTouch *t1 = [FakeTouch new], *t2 = [FakeTouch new], *t3 = [FakeTouch new];
    t1.at = CGPointMake(120, 420); t2.at = CGPointMake(800, 250); t3.at = pp.center;
    ev.all = [NSSet setWithObject:t1]; [v touchesBegan:[NSSet setWithObject:t1] withEvent:ev];
    ev.all = [NSSet setWithObjects:t1, t2, nil]; [v touchesBegan:[NSSet setWithObject:t2] withEvent:ev];
    ev.all = [NSSet setWithObjects:t1, t2, t3, nil]; [v touchesBegan:[NSSet setWithObject:t3] withEvent:ev];
    CHECK(gBecameFirstResponder == 0, "the keyboard was asked for by %d fingers on the glass", 3);
    CHECK(Peek(v, @"_moveTouch") == t1 && Peek(v, @"_lookTouch") == t2, "stick and camera did not keep their fingers");
    CHECK(g_padCalls == 1 && g_padMask == 0x1000 && g_padDown == 1, "the third finger, on Interact, was not Interact (%d calls, %#x)", g_padCalls, g_padMask);
    [v touchesEnded:[NSSet setWithObject:t3] withEvent:ev];
    CHECK(g_padDown == 0, "Interact stayed down");
    [v touchesEnded:[NSSet setWithObjects:t1, t2, nil] withEvent:ev];
    CHECK(Peek(v, @"_moveTouch") == nil && Peek(v, @"_lookTouch") == nil, "the stick or the camera stayed held");

    // And all three in one event, the way a three-finger tap would land.
    FakeTouch *u1 = [FakeTouch new], *u2 = [FakeTouch new], *u3 = [FakeTouch new];
    u1.at = CGPointMake(200, 300); u2.at = CGPointMake(700, 300); u3.at = CGPointMake(900, 500);
    NSSet *all = [NSSet setWithObjects:u1, u2, u3, nil];
    ev.all = all; [v touchesBegan:all withEvent:ev];
    CHECK(gBecameFirstResponder == 0, "a three-finger landing asked for the keyboard");
    CHECK(Peek(v, @"_moveTouch") == u1 && Peek(v, @"_lookTouch") != nil, "a three-finger landing was swallowed");
    [v touchesEnded:all withEvent:ev];
    // Multiple fingers on one button must not release the first owner's action.
    g_padCalls=0;
    FakeTouch *owner=Down(v,pp.center.x,pp.center.y);
    FakeTouch *duplicate=Down(v,pp.center.x,pp.center.y);
    CHECK(g_padCalls==1 && g_padDown==1, "duplicate press changed binding");
    Up(v,duplicate);
    CHECK(g_padCalls==1 && g_padDown==1, "duplicate release cancelled owner's action");
    int tapsBefore=g_finishedTapCalls;
    Up(v,owner);
    CHECK(g_padCalls==2 && !g_padDown && g_finishedTapCalls==tapsBefore+1, "owner release did not complete tap");
    FakeTouch *cancelled=Down(v,pp.center.x,pp.center.y);
    tapsBefore=g_finishedTapCalls;
    [v touchesCancelled:[NSSet setWithObject:cancelled] withEvent:nil];
    CHECK(!g_padDown && g_finishedTapCalls==tapsBefore,"cancelled touch was buffered");
    [v setValue:@YES forKey:@"_weaponDrawn"];
    [v setNeedsLayout];[v layoutIfNeeded];
    FakeTouch *attack=Down(v,pp.center.x,pp.center.y);
    CHECK(g_triggerRight && g_triggerDown, "drawn primary did not use right trigger");
    [v setValue:@NO forKey:@"_weaponDrawn"];
    Up(v,attack);
    CHECK(g_triggerRight && !g_triggerDown, "weapon state change released wrong binding");
    CHECK((Find("sprint")->modes & FNVModePlay)==FNVModePlay, "sprint unavailable during exploration");
    CHECK(Find("interact")->mask==0x1000 && Find("interact")->modes==FNVModeDrawn, "separate interaction mapping");
    CHECK(Find("favorites")->mask==0x0001, "favorites mapping");
    [v setNeedsLayout]; [v layoutIfNeeded];
    FNVPlacement sprint = FNVLayoutResolve(Find("sprint"), FNVLayoutSetPlay, StickSpace(b, in, 1.0, 62));
    FakeTouch *toggle = Down(v, sprint.center.x, sprint.center.y);
    CHECK(g_padMask == 0x0100 && g_padDown, "sprint did not latch");
    [v touchesCancelled:[NSSet setWithObject:toggle] withEvent:nil];
    CHECK(g_padMask == 0x0100 && !g_padDown, "cancelled sprint stayed latched");
    toggle = Down(v, sprint.center.x, sprint.center.y);
    Up(v, toggle);
    CHECK(g_padMask == 0x0100 && g_padDown, "normal sprint lift lost latch");
    [v resetTouches];
    CHECK(!g_padDown, "reset did not clear sprint latch");

    __block float lookX = 0, lookY = 0;
    v.lookChanged = ^(float x, float y) { lookX = x; lookY = y; };
    for (int swipe = 0; swipe < 2; ++swipe) {
        v.swipeCamera = swipe;
        CGFloat x = pp.center.x + 15, y = pp.center.y;
        FakeTouch *held = Down(v, x, y);
        Move(v, held, x+2, y);
        CHECK(!lookX && !lookY, "off-centre action jitter turned camera");
        Move(v, held, x+30, y);
        CHECK(lookX > 0 && !lookY, "deliberate action drag did not turn");
        FakeTouch *freeLook = Down(v, 800, 250);
        CHECK(!lookX && !lookY, "free look inherited a drag");
        Move(v, held, x-40, y);
        Up(v, freeLook);
        Move(v, held, x-41, y);
        CHECK(!lookX && !lookY, "handoff replayed travel from the other contact");
        Move(v, held, x-55, y);
        CHECK(lookX < 0 && !lookY, "action could not regain camera");
        Up(v, held);
        CHECK(!lookX && !lookY, "released drag failed to centre");
    }
    [v setValue:@(FNVModeMenu) forKey:@"_gameMode"];
    [v setNeedsLayout]; [v layoutIfNeeded];
    FNVPlacement accept = FNVLayoutResolve(Find("primary"), FNVLayoutSetMenu, StickSpace(b, in, 1.0, 62));
    FakeTouch *menu = Down(v, accept.center.x, accept.center.y);
    Move(v, menu, accept.center.x + 30, accept.center.y);
    CHECK(g_padMask == 0x1000 && g_padDown && !lookX && !lookY, "menu Accept steered the camera");
    Up(v, menu);
    [st resetAll];
}

// ---- the layout editor -------------------------------------------------------------------------
// FNVLayoutEditorController.m, the real one, on a view of the test's size and safe area, no
// window. The bar and the inspector are read through key-value coding like the settings screen's
// cells are; the controls are in the editor's `_discs`, in table order.
@interface PhoneView : UIView @property (nonatomic) UIEdgeInsets insets; @end
@implementation PhoneView - (UIEdgeInsets)safeAreaInsets { return self.insets; } @end
@interface TestEditor : FNVLayoutEditorController @property (nonatomic) UIEdgeInsets insets; @end
@implementation TestEditor - (void)loadView { PhoneView *v = [PhoneView new]; v.insets = self.insets; self.view = v; } @end
@interface FakePan : UIPanGestureRecognizer
@property (nonatomic) UIGestureRecognizerState fakeState; @property (nonatomic) CGPoint fakeTranslation;
@end
@implementation FakePan
- (UIGestureRecognizerState)state { return self.fakeState; }
- (CGPoint)translationInView:(UIView *)v { return self.fakeTranslation; }
@end

static TestEditor *OpenEditor(CGRect bounds, UIEdgeInsets in, FNVLayoutSet set) {
    TestEditor *ed = [TestEditor new]; ed.insets = in; ed.layoutSet = set;
    ed.view.frame = bounds;
    [ed.view setNeedsLayout]; [ed.view layoutIfNeeded];
    return ed;
}
static NSArray<UIView *> *Discs(UIViewController *ed) { return [ed valueForKey:@"_discs"]; }
static void Call1(id obj, NSString *selector, id arg) {
    SEL sel = NSSelectorFromString(selector);
    CHECK([obj respondsToSelector:sel], "%s has no %s", object_getClassName(obj), selector.UTF8String);
    ((void (*)(id, SEL, id))[obj methodForSelector:sel])(obj, sel, arg);
}
static NSString *Caption(UIView *disc) { return [[disc valueForKey:@"caption"] text]; }
// A frame read back from a view is rebuilt from its centre and size, so it can differ from what
// was set in the last bit; a place a pixel out is a different place, a bit out is not.
static BOOL RectNear(CGRect a, CGRect b) {
    return fabs(a.origin.x - b.origin.x) < 0.01 && fabs(a.origin.y - b.origin.y) < 0.01 &&
           fabs(a.size.width - b.size.width) < 0.01 && fabs(a.size.height - b.size.height) < 0.01;
}

static void TestEditorChrome(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    CGFloat savedScale = FNVSettings.shared.controlScale;
    FNVSettings.shared.controlScale = 1.0;

    // The defect, first: the bar and the sentence under it used to sit across the top of the
    // screen, a fixed 560 x 54 bar and a hint as wide as the screen, and on a phone held sideways
    // the table's own top-row buttons (View, Menu, Journal are clamped to the top edge) were
    // under them. If this stops being true the rest of this test is not showing anything.
    {
        TestEditor *ed = OpenEditor(kScreens[3].b, kScreens[3].in, FNVLayoutSetPlay);
        CGRect safe = UIEdgeInsetsInsetRect(kScreens[3].b, kScreens[3].in);
        CGFloat bw = MIN(safe.size.width - 32, 560);
        CGRect oldBar = CGRectMake(CGRectGetMidX(safe) - bw / 2, safe.origin.y + 10, bw, 54);
        CGRect oldHint = CGRectMake(safe.origin.x, CGRectGetMaxY(oldBar) + 6, safe.size.width, 20);
        int covered = 0;
        for (UIView *d in Discs(ed)) if (!d.hidden && (CGRectIntersectsRect(d.frame, oldBar) || CGRectIntersectsRect(d.frame, oldHint))) covered++;
        CHECK(covered >= 3, "the old bar covered %d controls on the phone, expected the three top-row buttons", covered);
    }

    for (size_t sc = 0; sc < kScreenCount; sc++)
        for (FNVLayoutSet set = FNVLayoutSetPlay; set <= FNVLayoutSetMenu; set++) {
            const char *where = kScreens[sc].name;
            TestEditor *ed = OpenEditor(kScreens[sc].b, kScreens[sc].in, set);
            NSArray<UIView *> *discs = Discs(ed);
            UIView *bar = [ed valueForKey:@"_bar"], *insp = [ed valueForKey:@"_inspector"], *zone = [ed valueForKey:@"_zone"];
            CGRect view = kScreens[sc].b;
            CHECK(CGRectContainsRect(view, bar.frame), "%s/%ld: the bar is off the screen", where, (long)set);
            int shown = 0;
            for (NSUInteger i = 0; i < discs.count; i++) {
                UIView *d = discs[i];
                if (d.hidden) { CHECK(!FNVControlInSet(&kFNVControls[i], set), "%s/%ld: %s missing from its layout", where, (long)set, kFNVControls[i].id); continue; }
                shown++;
                CHECK(!CGRectIntersectsRect(bar.frame, d.frame), "%s/%ld: the bar covers %s", where, (long)set, kFNVControls[i].id);
                // The controls are above the panels, whatever else happens, and the stick's
                // zone is under all of it.
                CHECK([ed.view.subviews indexOfObject:d] > [ed.view.subviews indexOfObject:bar] &&
                      [ed.view.subviews indexOfObject:d] > [ed.view.subviews indexOfObject:insp], "%s: %s is under a panel", where, kFNVControls[i].id);
            }
            CHECK([ed.view.subviews indexOfObject:zone] < [ed.view.subviews indexOfObject:bar], "%s: the zone is over the bar", where);
            CHECK(shown >= 7, "%s/%ld: only %d controls on the canvas", where, (long)set, shown);
            // The sentence is inside the bar, not a strip of its own across the screen.
            UILabel *hint = [ed valueForKey:@"_hint"];
            if (!hint.hidden) {
                CGRect hr = [hint convertRect:hint.bounds toView:ed.view];
                CHECK(CGRectContainsRect(CGRectInset(bar.frame, -1, -1), hr), "%s/%ld: the hint is outside the bar", where, (long)set);
            }
            CHECK(insp.hidden, "%s: the inspector is up with nothing selected", where);
            CGRect first = bar.frame;
            [ed.view setNeedsLayout]; [ed.view layoutIfNeeded];
            CHECK(CGRectEqualToRect(first, bar.frame), "%s/%ld: the bar moved on a second layout of the same screen", where, (long)set);

            // Picking each control: the inspector is not over it and not over the bar, and on a
            // screen with room it is over nothing at all.
            BOOL roomy = kScreens[sc].b.size.height > 700;
            for (NSUInteger i = 0; i < discs.count; i++) {
                UIView *d = discs[i];
                if (d.hidden) continue;
                Call1(ed, @"select:", d);
                CHECK(!insp.hidden, "%s: no inspector for %s", where, kFNVControls[i].id);
                CHECK(!CGRectIntersectsRect(insp.frame, d.frame), "%s/%ld: the inspector covers %s, the control it edits", where, (long)set, kFNVControls[i].id);
                CHECK(!CGRectIntersectsRect(insp.frame, bar.frame), "%s/%ld: the inspector covers the bar (editing %s)", where, (long)set, kFNVControls[i].id);
                CHECK(CGRectContainsRect(view, insp.frame), "%s/%ld: the inspector is off the screen (editing %s)", where, (long)set, kFNVControls[i].id);
                CHECK(!CGRectIntersectsRect(bar.frame, d.frame), "%s/%ld: selecting %s put the bar over a control", where, (long)set, kFNVControls[i].id);
                if (roomy) for (NSUInteger j = 0; j < discs.count; j++)
                    CHECK(discs[j].hidden || j == i || !CGRectIntersectsRect(insp.frame, discs[j].frame),
                          "%s/%ld: with %s selected the inspector covers %s", where, (long)set, kFNVControls[i].id, kFNVControls[j].id);
            }
            Call1(ed, @"select:", nil);
            CHECK(insp.hidden, "%s: the inspector stayed up after deselecting", where);
        }
    FNVSettings.shared.controlScale = savedScale;
    [st resetAll];
}

// The player's own arrangement can put a control anywhere, the bar's usual place included: it
// moves rather than sitting on it, and the panels step out of the way of a drag.
static void TestEditorChromeFollowsTheLayout(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    CGRect b = kScreens[0].b; UIEdgeInsets in = kScreens[0].in;
    TestEditor *ed = OpenEditor(b, in, FNVLayoutSetPlay);
    UIView *bar = [ed valueForKey:@"_bar"];
    CGRect before = bar.frame;
    // Jump dropped in the middle of the strip the bar sits on.
    FNVControlOverride o = [st overrideForControl:Find("jump") inSet:FNVLayoutSetPlay];
    o.hasPosition = YES; o.fx = (CGRectGetMidX(before) - in.left) / (b.size.width - in.left - in.right);
    o.fy = (CGRectGetMidY(before) - in.top) / (b.size.height - in.top - in.bottom);
    [st setOverride:o forControl:Find("jump") inSet:FNVLayoutSetPlay];
    [ed.view setNeedsLayout]; [ed.view layoutIfNeeded];
    UIView *jump = nil;
    for (NSUInteger i = 0; i < kFNVControlCount; i++) if (!strcmp(kFNVControls[i].id, "jump")) jump = Discs(ed)[i];
    CHECK(CGRectIntersectsRect(jump.frame, before), "test set-up: Jump is not where the bar was");
    CHECK(!CGRectIntersectsRect(bar.frame, jump.frame), "the bar stayed on top of a control that was dropped onto it");
    // Every control, wherever it is, is still above the panels in the order the views are drawn.
    CHECK([ed.view.subviews indexOfObject:jump] > [ed.view.subviews indexOfObject:bar], "a control is under the bar");

    // A drag: the panels step aside for it and come back when it ends, around where it landed.
    // The pan is the editor's own method, handed a recogniser that says what a finger would.
    UIView *stickDisc = Discs(ed)[0];
    FakePan *pan = [FakePan new]; [stickDisc addGestureRecognizer:pan];
    pan.fakeState = UIGestureRecognizerStateBegan; pan.fakeTranslation = CGPointZero;
    Call1(ed, @"pan:", pan);
    CHECK([[ed valueForKey:@"_dragging"] boolValue], "the panels did not step aside for a drag");
    pan.fakeState = UIGestureRecognizerStateChanged; pan.fakeTranslation = CGPointMake(300, -100);
    Call1(ed, @"pan:", pan);
    CGRect during = bar.frame;
    [ed.view setNeedsLayout]; [ed.view layoutIfNeeded];
    CHECK(CGRectEqualToRect(during, bar.frame), "the bar was moved during a drag");
    pan.fakeState = UIGestureRecognizerStateEnded;
    Call1(ed, @"pan:", pan);
    CHECK(![[ed valueForKey:@"_dragging"] boolValue], "the panels did not come back after the drag");
    for (UIView *d in Discs(ed)) CHECK(d.hidden || !CGRectIntersectsRect(bar.frame, d.frame), "the bar came back over a control");
    [st resetAll];
}

// Pick the stick up in the editor, move it, and see where it lands: the end of "cannot be moved".
static void TestEditorMovesTheStick(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    const FNVControl *stick = FNVLayoutStickControl();
    CGRect b = kScreens[0].b; UIEdgeInsets in = kScreens[0].in;
    TestEditor *ed = OpenEditor(b, in, FNVLayoutSetPlay);
    UIView *disc = Discs(ed)[0], *zoneView = [ed valueForKey:@"_zone"];
    FNVLayoutSpace sp = StickSpace(b, in, 1.0, FNVSettings.shared.movementRadius);
    FNVPlacement home = FNVLayoutResolve(stick, FNVLayoutSetPlay, sp);

    CHECK(!disc.hidden && [Caption(disc) isEqualToString:@"Stick"], "the stick is not on the editor's canvas");
    CHECK(NEAR(disc.center.x, home.center.x) && NEAR(disc.center.y, home.center.y) && NEAR(disc.bounds.size.width / 2, home.radius),
          "the editor draws the stick at %.1f,%.1f r%.1f, the resolver says %.1f,%.1f r%.1f", disc.center.x, disc.center.y,
          disc.bounds.size.width / 2, home.center.x, home.center.y, home.radius);
    CGRect zone = FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, b);
    CHECK(!zoneView.hidden && RectNear(zoneView.frame, zone), "the shaded zone is not the zone the touch handling uses");
    CHECK(disc.gestureRecognizers.count >= 2, "the stick's disc cannot be dragged or tapped");

    // Tap it: the inspector says what it is, with a size and no switch to hide it.
    Call1(ed, @"select:", disc);
    UILabel *title = [ed valueForKey:@"_inspTitle"], *note = [ed valueForKey:@"_inspNote"];
    UISwitch *shown = [ed valueForKey:@"_shown"]; UISlider *size = [ed valueForKey:@"_sizeSlider"];
    CHECK([title.text isEqualToString:@"Stick"], "inspector title %s", title.text.UTF8String);
    CHECK(!shown.enabled && shown.on, "the stick's Show switch is live or off");
    CHECK(NEAR(size.minimumValue, 0.7) && NEAR(size.maximumValue, 1.6), "the size slider runs %.2f..%.2f", size.minimumValue, size.maximumValue);
    CHECK([note.text containsString:@"shaded"] && !note.hidden, "the inspector does not explain the shaded area");
    CHECK(![[ed valueForKey:@"_resetOne"] isEnabled], "Reset is live for a stick nobody moved");

    // Drag the stick disc 380 pt right and 120 up: the disc moves, while the shaded zone stays in place.
    FakePan *pan = [FakePan new]; [disc addGestureRecognizer:pan];
    pan.fakeState = UIGestureRecognizerStateBegan; pan.fakeTranslation = CGPointZero; Call1(ed, @"pan:", pan);
    pan.fakeState = UIGestureRecognizerStateChanged; pan.fakeTranslation = CGPointMake(380, -120); Call1(ed, @"pan:", pan);
    pan.fakeState = UIGestureRecognizerStateEnded; Call1(ed, @"pan:", pan);

    FNVControlOverride o = [st overrideForControl:stick inSet:FNVLayoutSetPlay];
    CGRect safe = UIEdgeInsetsInsetRect(b, in);
    CHECK(o.hasPosition && NEAR(o.fx, (home.center.x + 380 - safe.origin.x) / safe.size.width) && NEAR(o.fy, (home.center.y - 120 - safe.origin.y) / safe.size.height),
          "the drag stored %.3f,%.3f", o.fx, o.fy);
    CHECK(![st overrideForControl:stick inSet:FNVLayoutSetMenu].hasPosition, "dragging in Gameplay moved Menus' stick");
    FNVPlacement now = FNVLayoutResolve(stick, FNVLayoutSetPlay, sp);
    CHECK(NEAR(now.center.x, home.center.x + 380) && NEAR(now.center.y, home.center.y - 120), "the stick landed at %.1f,%.1f", now.center.x, now.center.y);
    CHECK(NEAR(disc.center.x, now.center.x) && NEAR(disc.center.y, now.center.y), "the disc is not where the stick is");
    CHECK(RectNear(zoneView.frame, zone), "moving the stick disc also moved its shaded zone");
    CHECK([[ed valueForKey:@"_resetOne"] isEnabled], "Reset stayed dead after the stick was moved");

    // Now tap and drag the Stick Zone separately: it moves on its own without moving the stick disc.
    Call1(ed, @"tapZone:", nil);
    CHECK([title.text isEqualToString:@"Stick Zone"], "zone inspector title %s", title.text.UTF8String);
    CHECK(!size.enabled && !shown.enabled, "size/show should be disabled for the stick zone");
    CHECK(![[ed valueForKey:@"_resetOne"] isEnabled], "Reset should be disabled before the zone is moved");

    FakePan *zpan = [FakePan new]; [zoneView addGestureRecognizer:zpan];
    zpan.fakeState = UIGestureRecognizerStateBegan; zpan.fakeTranslation = CGPointZero; Call1(ed, @"panZone:", zpan);
    zpan.fakeState = UIGestureRecognizerStateChanged; zpan.fakeTranslation = CGPointMake(450, 0); Call1(ed, @"panZone:", zpan);
    zpan.fakeState = UIGestureRecognizerStateEnded; Call1(ed, @"panZone:", zpan);
    CGRect movedZone = FNVLayoutStickZone(stick, FNVLayoutSetPlay, sp, b);
    CHECK(RectNear(zoneView.frame, movedZone) && !RectNear(movedZone, zone), "dragging the zone did not move it");
    CHECK(NEAR(disc.center.x, now.center.x) && NEAR(disc.center.y, now.center.y), "dragging the zone moved the stick disc");
    CHECK([[ed valueForKey:@"_resetOne"] isEnabled], "Reset stayed dead after the zone was moved");

    // Flushing persisted both independently; resetOne on zone resets only the zone.
    FNVLayoutStore *relaunch = [FNVLayoutStore new];
    FNVControlOverride r = [relaunch overrideForControl:stick inSet:FNVLayoutSetPlay];
    FNVStickZoneOverride zr = [relaunch stickZoneOverrideInSet:FNVLayoutSetPlay];
    CHECK(r.hasPosition && NEAR(r.fx, o.fx) && NEAR(r.fy, o.fy), "the stick move was not written when the drag ended");
    CHECK(zr.hasPosition && NEAR(zr.fx, (b.size.width * 0.20 + 450) / b.size.width), "the zone move was not written when the drag ended");
    Call1(ed, @"resetOne", nil);
    CHECK(![st isStickZoneModifiedInSet:FNVLayoutSetPlay] && RectNear(zoneView.frame, zone), "Reset did not return the zone home");
    CHECK([st isModifiedControl:stick inSet:FNVLayoutSetPlay] && NEAR(disc.center.x, now.center.x), "resetting zone also reset the stick disc");

    // Re-select the stick, resize it with the slider, then reset it.
    Call1(ed, @"select:", disc);
    size.value = 1.4; Call1(ed, @"sizeMoved", nil);
    FNVPlacement big = FNVLayoutResolve(stick, FNVLayoutSetPlay, sp);
    CHECK(NEAR(big.radius, home.radius * 1.4) && NEAR(disc.bounds.size.width / 2, big.radius), "size 1.4: ring %.1f, disc %.1f", big.radius, disc.bounds.size.width / 2);
    CHECK(RectNear(zoneView.frame, zone), "resizing the stick moved the zone");

    Call1(ed, @"resetOne", nil);
    CHECK(![st isModifiedControl:stick inSet:FNVLayoutSetPlay], "Reset left an override");
    CHECK(NEAR(disc.center.x, home.center.x) && NEAR(disc.center.y, home.center.y) && RectNear(zoneView.frame, zone), "Reset did not bring the stick home");

    // And the other layout has its own, picked from the same bar.
    UISegmentedControl *picker = [ed valueForKey:@"_setPicker"];
    picker.selectedSegmentIndex = 1; Call1(ed, @"setChanged", nil);
    CHECK(!disc.hidden && !zoneView.hidden, "the stick is missing from the Menus layout");
    [st resetAll];
}

// Pressing Journal in play switches to menu/journal controls immediately even when load_screen returns 1;
// without a button press, a doorway load hold still keeps gameplay controls unchanged.
static void TestJournalSwitchImmediate(void) {
    FNVLayoutStore *st = FNVLayoutStore.shared; [st resetAll];
    CGRect b = kScreens[0].b; UIEdgeInsets in = kScreens[0].in;
    TestOverlay *v = OpenOverlay(b, in, 62);
    FNVLayoutSpace sp = StickSpace(b, in, 1.0, 62);
    FNVPlacement jp = FNVLayoutResolve(Find("journal"), FNVLayoutSetPlay, sp);

    // 1. Without pressing Journal, load_screen == 1 holds gameplay mode across ticks (doorway load).
    g_worldLoaded = 1; g_menuDepth = 1; g_journalOpen = 0; g_loadScreen = 1;
    for (int t = 0; t < 20; t++) Call1(v, @"onTick", nil);
    CHECK([Peek(v, @"_gameMode") unsignedCharValue] == 0, "doorway load hold was bypassed without a button press");

    // Reset state back to gameplay.
    g_menuDepth = 0; g_loadScreen = 0;
    for (int t = 0; t < 6; t++) Call1(v, @"onTick", nil);
    CHECK([Peek(v, @"_gameMode") unsignedCharValue] == 0, "setup: failed to settle back to gameplay");

    // 2. Tap Journal while load_screen returns 1 (mirroring Journal's 49 draws/frame < 100): switches right away.
    FakeTouch *jt = Down(v, jp.center.x, jp.center.y);
    Up(v, jt);
    g_menuDepth = 1; g_journalOpen = 1; g_loadScreen = 1;
    for (int t = 0; t < 4; t++) Call1(v, @"onTick", nil);
    CHECK([Peek(v, @"_gameMode") unsignedCharValue] == (FNVModeMenu | FNVModeJournal),
          "pressing Journal did not switch to journal menu controls immediately (got %d)",
          [Peek(v, @"_gameMode") intValue]);

    g_menuDepth = -1; g_worldLoaded = -1; g_journalOpen = -1; g_loadScreen = -1;
}

static void TestContextTransitions(void) {
    FNVLayoutStore *st=FNVLayoutStore.shared;[st resetAll];
    CGRect b=kScreens[0].b; UIEdgeInsets in=kScreens[0].in;
    TestOverlay *v=OpenOverlay(b,in,62);
    FNVLayoutSpace sp=StickSpace(b,in,1.0,62);
    FNVPlacement primary=FNVLayoutResolve(Find("primary"),FNVLayoutSetPlay,sp);
    FakeTouch *move=Down(v,100,400);
    Move(v,move,162,400);
    FakeTouch *activate=Down(v,primary.center.x,primary.center.y);
    CHECK(g_padDown&&g_padMask==0x1000,"activate before weapon transition");
    g_weaponDrawn=1;Call1(v,@"onTick",nil);
    CHECK(!g_padDown&&Peek(v,@"_moveTouch")==move,"weapon transition did not release activate while preserving movement");
    Up(v,activate);Up(v,move);
    [v layoutIfNeeded];
    FakeTouch *attack=Down(v,primary.center.x,primary.center.y);
    CHECK(g_triggerDown,"drawn-state primary");
    g_weaponDrawn=0;Call1(v,@"onTick",nil);
    CHECK(!g_triggerDown,"weapon sheathe left trigger held");
    Up(v,attack);
    g_worldLoaded=1;g_menuDepth=0;g_loadScreen=0;g_dialogueOpen=1;
    for(int i=0;i<4;i++)Call1(v,@"onTick",nil);
    CHECK([Peek(v,@"_gameMode") intValue]==FNVModeDialogue,"dialogue mode not selected");
    [v layoutIfNeeded];
    FNVPlacement reply=FNVLayoutResolve(Find("primary"),FNVLayoutSetMenu,sp);
    FakeTouch *answer=Down(v,reply.center.x,reply.center.y);
    CHECK(g_padDown&&g_padMask==0x1000,"dialogue reply");
    g_dialogueOpen=0;
    for(int i=0;i<4;i++)Call1(v,@"onTick",nil);
    CHECK(!g_padDown&&[Peek(v,@"_gameMode") intValue]==0,"dialogue exit left a pressed action");
    Up(v,answer);
    g_worldLoaded=g_menuDepth=g_loadScreen=g_dialogueOpen=g_weaponDrawn=-1;
    [st resetAll];
}

static NSString *Slurp(NSString *p) {
    return [NSString stringWithContentsOfFile:p encoding:NSISOLatin1StringEncoding error:NULL];
}

static void TestSettingsAndIni(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    FNVSettings *s = FNVSettings.shared;
    // Defaults equal what FNVApp used to hard-code and what the overlay starts with.
    CHECK(s.renderScalePct == 65 && s.upscaler == 1 && s.antiAliasing == 0, "graphics defaults");
    CHECK(s.fpsLimit == 60, "FPS limit default");
    s.fpsLimit = 30;
    CHECK([FNVSettings new].fpsLimit == 30 && fnv_graphics_snapshot().fps_limit == 30, "FPS limit persistence/live");
    s.fpsLimit = 45;
    CHECK(s.fpsLimit == 30, "unsupported FPS limit accepted");
    [ud setObject:@120 forKey:@"fnv.settings.fpsLimit"];
    CHECK([FNVSettings new].fpsLimit == 60, "invalid saved FPS limit");
    CHECK(s.controlScale == 1.0 && s.controlOpacity == 1.0 && s.lookGain == 1.0 && s.movementRadius == 62.0, "control defaults");
    CHECK(s.swipeCamera && NEAR(s.movementDeadZone,0.08), "new camera defaults");
    CHECK(s.hapticLevel==1,"default haptics");
    s.hapticLevel=99;CHECK(s.hapticLevel==3,"haptics clamp");
    FNVSettings *hapticReload=[FNVSettings new];
    CHECK(hapticReload.hapticLevel==3,"haptic persistence");
    s.hapticLevel=0;CHECK(s.hapticLevel==0,"haptics off");
    s.movementDeadZone=0.9; CHECK(NEAR(s.movementDeadZone,0.30), "dead-zone clamp");
    s.swipeCamera=NO; FNVSettings *cameraReload=[FNVSettings new];
    CHECK(!cameraReload.swipeCamera && NEAR(cameraReload.movementDeadZone,0.30), "camera settings persistence");
    CHECK(s.controlsVisibility == FNVControlsAutomatic, "visibility default");

    // Visibility: Always/Never are absolute; Automatic follows the pad, and today the pad is 0.
    g_pad = 0;
    s.controlsVisibility = FNVControlsAlways;    CHECK([s overlayWanted], "always, no pad");
    s.controlsVisibility = FNVControlsNever;     CHECK(![s overlayWanted], "never, no pad");
    s.controlsVisibility = FNVControlsAutomatic; CHECK([s overlayWanted], "automatic, no pad");
    g_pad = 1;
    s.controlsVisibility = FNVControlsAlways;    CHECK([s overlayWanted], "always, pad");
    s.controlsVisibility = FNVControlsAutomatic; CHECK(![s overlayWanted], "automatic, pad");
    g_pad = 0;

    // Setters clamp and snap; persist under the prefix.
    s.renderScalePct = 63;  CHECK(s.renderScalePct == 65, "snap 63 -> %ld", (long)s.renderScalePct);
    s.renderScalePct = 10;  CHECK(s.renderScalePct == 50, "floor");
    s.renderScalePct = 500; CHECK(s.renderScalePct == 100, "ceiling");
    s.lookGain = 99;        CHECK(s.lookGain == FNVSettings.lookGainMax, "gain clamp");
    s.controlOpacity = 0;   CHECK(s.controlOpacity == FNVSettings.controlOpacityMin, "opacity floor");
    CHECK([[ud objectForKey:@"fnv.settings.renderScalePct"] integerValue] == 100, "not persisted");
    s.upscaler = 0; s.antiAliasing = 2;
    CHECK(fnv_graphics_upscaler() == 0 && fnv_graphics_aa() == 2, "graphics not applied live");
    s.antiAliasing = 7; CHECK(s.antiAliasing == 2, "bad AA accepted");

    // Restart tracking: the launch value is what ConfigureDisplay ran with.
    [s resetGraphicsSettings]; [s resetControlSettings];
    CHECK(s.fpsLimit == 60 && fnv_graphics_snapshot().fps_limit == 60, "FPS reset");
    NSString *dir = NSTemporaryDirectory();
    NSString *ini = [dir stringByAppendingPathComponent:@"ios_layout_test_prefs.ini"];
    NSString *bak = [ini stringByAppendingString:@".before-ios-settings"];
    [NSFileManager.defaultManager removeItemAtPath:bak error:NULL];
    NSString *crlf = @"[General]\r\nsLanguage=ENGLISH\r\n\r\n[Display]\r\nfGamma=1.0\r\niSize W=1600\r\niSize H=900\r\nbFull Screen=1\r\n\r\n[Grass]\r\nx=1\r\n";
    [crlf writeToFile:ini atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), ini, nil);
    CHECK(!s.renderScaleNeedsRestart && s.launchRenderScalePct == 65, "launch scale");
    NSString *out = Slurp(ini);
    NSString *wantW = [NSString stringWithFormat:@"iSize W=%u\r\n", fnv_display_width()];
    NSString *wantH = [NSString stringWithFormat:@"iSize H=%u\r\n", fnv_display_height()];
    CHECK([out containsString:wantW] && [out containsString:wantH], "iSize not written: %s", out.UTF8String);
    CHECK([out containsString:@"fGamma=1.0\r\n"] && [out containsString:@"bFull Screen=1\r\n"] &&
          [out containsString:@"[Grass]\r\nx=1\r\n"] && [out containsString:@"sLanguage=ENGLISH\r\n"],
          "neighbouring lines disturbed");
    CHECK(![out containsString:@"1600"] && ![out containsString:@"900"], "old size left behind");
    CHECK([Slurp(bak) isEqualToString:crlf], "backup missing or wrong");

    // Second run with nothing to change leaves the file byte-identical, backup untouched.
    NSString *first = Slurp(ini);
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), ini, nil);
    CHECK([Slurp(ini) isEqualToString:first], "idempotence");
    CHECK([Slurp(bak) isEqualToString:crlf], "backup overwritten");

    // Changing the scale mid-session is pending, not applied.
    s.renderScalePct = 80;
    CHECK(s.renderScaleNeedsRestart && s.launchRenderScalePct == 65, "restart not flagged");
    CHECK(fnv_display_width() == [FNVSettings renderSizeForScale:65 output:CGSizeMake(fnv_output_width(), fnv_output_height())].width,
          "display changed under the running guest");
    s.renderScalePct = 65; CHECK(!s.renderScaleNeedsRestart, "restart not cleared");

    // A file with no Display section, and one with no trailing newline, gain the keys.
    [@"[General]\nx=1" writeToFile:ini atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), ini, nil);
    out = Slurp(ini);
    CHECK([out containsString:@"[Display]"] && [out containsString:[wantW stringByReplacingOccurrencesOfString:@"\r" withString:@""]], "missing section: %s", out.UTF8String);
    // A Display section that has the section but not the keys.
    [@"[Display]\nfGamma=1\n[Grass]\nq=1\n" writeToFile:ini atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), ini, nil);
    out = Slurp(ini);
    NSRange disp = [out rangeOfString:@"iSize W="], grass = [out rangeOfString:@"[Grass]"];
    CHECK(disp.location != NSNotFound && disp.location < grass.location, "keys not inside [Display]: %s", out.UTF8String);
    // No file at all must not crash or create one.
    [NSFileManager.defaultManager removeItemAtPath:ini error:NULL];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), ini, nil);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:ini], "created a prefs file from nothing");

    [NSFileManager.defaultManager removeItemAtPath:bak error:NULL];
}


// ---- game graphics: the INI layer ----------------------------------------------------------
// Everything below runs on copies in a temporary directory. A real game root, if there is one
// (SKYRIM_ROOT, or ~/Downloads/Skyrim), is only READ, and only to copy its four preset files and
// its shipped default SkyrimPrefs.ini into that directory; nothing is ever written under it.

static NSString *TempDir(void) {
    NSString *d = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"fnv-gfx-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:NULL];
    return d;
}
static void Put(NSString *path, NSString *text) {
    CHECK([text writeToFile:path atomically:YES encoding:NSISOLatin1StringEncoding error:NULL], "could not write %s", path.UTF8String);
}
static NSString *CRLF(NSString *s) { return [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"]; }
static NSString *ValueIn(NSString *text, NSString *ident) {
    for (FNVIniEntry *e in FNVIniParse(text)) if ([e.ident isEqualToString:ident]) return e.value;
    return nil;
}
// The whole of the line that sets `key` (case-insensitively), with its own spelling, spacing and
// line ending, or nil. "Byte-identical" for a setting means this string is unchanged.
static NSString *RawLine(NSString *text, NSString *key) {
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *t = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSRange eq = [t rangeOfString:@"="];
        if (eq.location != NSNotFound && ![t hasPrefix:@";"] &&
            [[[t substringToIndex:eq.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] caseInsensitiveCompare:key] == NSOrderedSame)
            return line;
    }
    return nil;
}
// `text` with every line that sets `key` removed.
static NSString *WithoutLine(NSString *text, NSString *key) {
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    NSString *drop = RawLine(text, key);
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) if (!drop || ![line isEqualToString:drop]) [kept addObject:line];
    return [kept componentsJoinedByString:@"\n"];
}
// The record that a prefs file has been given its starting graphics: a file beside it. Per
// fixture, so no test can leave a record behind for the next one.
static NSString *StartedPath(NSString *prefs) { return [prefs stringByAppendingString:FNVGameGraphics.startedSuffix]; }
static void SetStarted(NSString *prefs, BOOL yes) {
    if (yes) Put(StartedPath(prefs), @"started\n");
    else [NSFileManager.defaultManager removeItemAtPath:StartedPath(prefs) error:NULL];
}
static BOOL IsStarted(NSString *prefs) { return [NSFileManager.defaultManager fileExistsAtPath:StartedPath(prefs)]; }

// The four shipped preset files, as the keys they set: low.ini, medium.ini, high.ini, VeryHigh.ini.
// 43 settings each, the same 43 in every file. The suite below is also run against the real files
// when they are present, which is what keeps this table honest.
typedef struct { const char *section, *key, *v[4]; } PresetRow;
static const PresetRow kPresetRows[] = {
    {"Display", "iMultiSample",            {"1", "4", "8", "16"}},
    {"Display", "iWaterMultisamples",      {"1", "1", "4", "4"}},
    {"Display", "iMaxAnisotropy",          {"1", "1", "8", "16"}},
    {"Display", "iTexMipMapSkip",          {"1", "0", "0", "0"}},
    {"Display", "iTexMipMapMinimum",       {"4", "4", "4", "4"}},
    {"Display", "fDecalLOD1",              {"500.0000", "500.0000", "500.0000", "500.0000"}},
    {"Display", "fDecalLOD2",              {"1000.0000", "1000.0000", "1000.0000", "1000.0000"}},
    {"Display", "iActorShadowCountInt",    {"2", "4", "4", "6"}},
    {"Display", "iActorShadowCountExt",    {"2", "2", "2", "6"}},
    {"Display", "fSpecularLODStartFade",   {"200.0000", "500.0000", "1000.0000", "2000.0000"}},
    {"Display", "fLightLODStartFade",      {"200.0000", "1000.0000", "2500.0000", "3500.0000"}},
    {"Display", "iShadowMapResolution",    {"512", "1024", "2048", "4096"}},
    {"Display", "fShadowBiasScale",        {"0.5", "0.3", "0.25", "0.15"}},
    {"Display", "iShadowMaskQuarter",      {"3", "3", "4", "4"}},
    {"Display", "iBlurDeferredShadowMask", {"0", "1", "3", "3"}},
    {"Display", "bFXAAEnabled",            {"0", "1", "0", "0"}},
    {"Display", "fMeshLODLevel2FadeDist",  {"3072.0000", "3072.0000", "9999999.0000", "9999999.0000"}},
    {"Display", "fMeshLODLevel1FadeDist",  {"4096.0000", "4096.0000", "9999999.0000", "9999999.0000"}},
    {"Display", "fTreesMidLODSwitchDist",  {"3600.0000", "3600.0000", "5000.0000", "9999999.0000"}},
    {"Display", "fShadowDistance",         {"2000", "2500.0000", "4000.0000", "8000.0000"}},
    {"Display", "iMaxDecalsPerFrame",      {"0", "10", "30", "100"}},
    {"Display", "iMaxSkinDecalsPerFrame",  {"0", "3", "10", "25"}},
    {"LOD", "fLODFadeOutMultActors",       {"2.5", "3.0", "6.0", "15.0000"}},
    {"LOD", "fLODFadeOutMultObjects",      {"2.5", "2.5", "7.5", "15.0000"}},
    {"LOD", "fLODFadeOutMultItems",        {"1", "3.5", "4.5", "15.0000"}},
    {"TerrainManager", "fTreeLoadDistance",     {"12500.0000", "25000.0000", "40000.0000", "75000.0000"}},
    {"TerrainManager", "fBlockMaximumDistance", {"75000.0000", "100000.0000", "150000.0000", "250000.0000"}},
    {"TerrainManager", "fBlockLevel1Distance",  {"25000.0000", "32768.0000", "40000.0000", "70000.0000"}},
    {"TerrainManager", "fBlockLevel0Distance",  {"15000.0000", "20480.0000", "25000.0000", "35000.0000"}},
    {"TerrainManager", "fSplitDistanceMult",    {"0.4000", "0.7500", "1.1000", "1.5000"}},
    {"Grass", "b30GrassVS",                {"0", "0", "1", "1"}},
    {"Grass", "fGrassStartFadeDistance",   {"0.0000", "3000.0000", "5000.0000", "7000.0000"}},
    {"Imagespace", "iRadialBlurLevel",     {"0", "0", "1", "2"}},
    {"Water", "bReflectLODLand",           {"0", "1", "1", "1"}},
    {"Water", "bReflectLODObjects",        {"0", "0", "1", "1"}},
    {"Water", "bReflectLODTrees",          {"0", "0", "1", "1"}},
    {"Water", "bReflectSky",               {"1", "0", "0", "1"}},
    {"BlurShaderHDR", "bDoHighDynamicRange", {"0", "1", "1", "1"}},
    {"Decals", "bDecals",                  {"0", "1", "1", "1"}},
    {"Decals", "bSkinnedDecals",           {"0", "1", "1", "1"}},
    {"Decals", "uMaxDecals",               {"0", "100", "250", "1000"}},
    {"Decals", "uMaxSkinDecals",           {"0", "35", "50", "100"}},
    {"Decals", "uMaxSkinDecalPerActor",    {"0", "20", "40", "60"}},
};

// The 39 settings a preset applies: the 43 each file states, less anti-aliasing (three keys, the
// app's own setting) and texture detail (the player's alone).
static NSSet<NSString *> *AppliedPresetIDs(void) {
    NSSet<NSString *> *notApplied = [NSSet setWithArray:@[@"display/imultisample", @"display/iwatermultisamples",
                                                          @"display/bfxaaenabled", @"display/itexmipmapskip"]];
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    for (size_t i = 0; i < sizeof kPresetRows / sizeof kPresetRows[0]; i++) {
        NSString *ident = [[NSString stringWithFormat:@"%s/%s", kPresetRows[i].section, kPresetRows[i].key] lowercaseString];
        if (![notApplied containsObject:ident]) [ids addObject:ident];
    }
    return ids;
}

static NSString *PresetFileText(int p) {
    NSMutableString *t = [NSMutableString string]; const char *sec = "";
    for (size_t i = 0; i < sizeof kPresetRows / sizeof kPresetRows[0]; i++) {
        if (strcmp(sec, kPresetRows[i].section)) { sec = kPresetRows[i].section; [t appendFormat:@"%s[%s]\n", i ? "\n" : "", sec]; }
        [t appendFormat:@"%s=%s\n", kPresetRows[i].key, kPresetRows[i].v[p]];
    }
    return CRLF(t);
}

// The shipped default SkyrimPrefs.ini, less the parts that have nothing to do with graphics but
// enough of them ([MAIN], [Controls], [AudioMenu]) to prove a preset leaves them alone. It has
// no iShadowMapResolution, which is the very thing that crashed the Mac when it was used as is.
static NSString *DefaultPrefsText(void) {
    return CRLF(@"[General]\nfBrightLightColorB=1.0000\niStoryManagerLoggingEvent=-1\n[Imagespace]\nbDoDepthOfField=1\n"
        "[Display]\niBlurDeferredShadowMask=5\nfInteriorShadowDistance=3000.0000\nfShadowDistance=2500.0000\n"
        "iShadowMapResolutionSecondary=1024\niShadowMapResolutionPrimary=2048\niShadowSplitCount=2\niMaxAnisotropy=8\n"
        "fTreesMidLODSwitchDist=3600.0000\nfGamma=1.0000\nfDecalLOD2=1500.0000\nfDecalLOD1=1000.0000\n"
        "fSpecularLODStartFade=500.0000\nfLightLODStartFade=1000.0000\niTexMipMapMinimum=0\niTexMipMapSkip=0\n"
        "iWaterMultiSamples=0\niMultiSample=0\nbTreesReceiveShadows=0\nbFull Screen=0\niSize H=900\niSize W=1600\n"
        "fMeshLODLevel2FadeDist=3072.0000\nfMeshLODLevel1FadeDist=4096.0000\niMaxSkinDecalsPerFrame=3\niMaxDecalsPerFrame=10\n"
        "bFloatPointRenderTarget=0\n[Grass]\nb30GrassVS=0\nfGrassStartFadeDistance=3500.0000\nfGrassMaxStartFadeDistance=7000.0000\n"
        "[MAIN]\nbGamepadEnable=1\nbCrosshairEnabled=1\nfHUDOpacity=1.000\n[Controls]\nfMouseHeadingSensitivity=0.0125\n"
        "bAlwaysRunByDefault=1\nbMouseAcceleration=1\n[AudioMenu]\nfAudioMasterVolume=1.0000\nfVal0=0.8000\nuID0=1007612\n"
        "[TerrainManager]\nfTreeLoadDistance=25000.0000\nfBlockMaximumDistance=100000.0000\nfBlockLevel1Distance=32768.0000\n"
        "fBlockLevel0Distance=20480.0000\nfSplitDistanceMult=0.7500\n[Decals]\nuMaxDecals=100\n"
        "[LOD]\nfLODFadeOutMultObjects=5.0000\nfLODFadeOutMultItems=3.0000\nfLODFadeOutMultActors=6.0000\n[Launcher]\nbEnableFileSelection=1\n");
}

static NSString *RealGameRoot(void) {
    const char *env = getenv("SKYRIM_ROOT");
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    if (env && *env) [roots addObject:[NSString stringWithUTF8String:env]];
    [roots addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Downloads/Skyrim"]];
    for (NSString *r in roots)
        if ([NSFileManager.defaultManager fileExistsAtPath:[r stringByAppendingPathComponent:@"VeryHigh.ini"]] &&
            [NSFileManager.defaultManager fileExistsAtPath:[r stringByAppendingPathComponent:@"Skyrim/SkyrimPrefs.ini"]]) return r;
    return nil;
}

// A fixture directory with the four presets, and a prefs file next to them to be edited.
typedef struct { NSString *dir, *prefs; } Fixture;
static Fixture MakeFixture(NSString *realRoot, NSString *prefsText) {
    NSString *dir = TempDir();
    NSArray<NSString *> *names = @[@"low.ini", @"medium.ini", @"high.ini", @"VeryHigh.ini"];
    for (int p = 0; p < 4; p++) {
        NSString *dst = [dir stringByAppendingPathComponent:names[(NSUInteger)p]];
        if (realRoot) {
            NSData *d = [NSData dataWithContentsOfFile:[realRoot stringByAppendingPathComponent:names[(NSUInteger)p]]];
            CHECK(d != nil, "real preset %s unreadable", names[(NSUInteger)p].UTF8String);
            [d writeToFile:dst atomically:YES];
        } else Put(dst, PresetFileText(p));
    }
    NSString *prefs = [dir stringByAppendingPathComponent:@"SkyrimPrefs.ini"];
    Put(prefs, prefsText);
    return (Fixture){ dir, prefs };
}

// Every line of `before` that is not one of the settings in `touched` must still be in `after`,
// byte for byte (line ending included), in the same order. This is what "merge, do not replace"
// means as a test.
static BOOL OtherLinesPreserved(NSString *before, NSString *after, NSSet<NSString *> *touched) {
    NSArray<NSString *> *b = [before componentsSeparatedByString:@"\n"], *a = [after componentsSeparatedByString:@"\n"];
    NSUInteger j = 0; NSString *section = @"";
    for (NSString *line in b) {
        NSString *t = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([t hasPrefix:@"["]) section = [[t substringWithRange:NSMakeRange(1, [t rangeOfString:@"]"].location - 1)] lowercaseString];
        NSRange eq = [t rangeOfString:@"="];
        if (eq.location != NSNotFound && ![t hasPrefix:@";"] &&
            [touched containsObject:[NSString stringWithFormat:@"%@/%@", section, [[t substringToIndex:eq.location] lowercaseString]]]) continue;
        if (!line.length && j >= a.count) continue;       // the file's own final newline
        while (j < a.count && ![a[j] isEqualToString:line]) j++;
        if (j >= a.count) return NO;
        j++;
    }
    return YES;
}

static void TestIniPrimitives(void) {
    // Equality is numeric where both sides are numbers, so a preset's "2500.0000" is the
    // player's "2500".
    CHECK(FNVIniValuesEqual(@"2500", @"2500.0000") && FNVIniValuesEqual(@"2.5", @"2.5000") && FNVIniValuesEqual(@" 4 ", @"4"),
          "numeric equality");
    CHECK(!FNVIniValuesEqual(@"4", @"8") && !FNVIniValuesEqual(@"0", @"1") && !FNVIniValuesEqual(@"0", nil) && FNVIniValuesEqual(nil, nil),
          "inequality / nil");
    CHECK(FNVIniValuesEqual(@"NVIDIA GeForce", @"nvidia geforce") && !FNVIniValuesEqual(@"abc", @"0"), "string equality");

    NSString *crlf = CRLF(@"[Display]\nfGamma=1.0\n iMaxAnisotropy = 8 \n; iMaxAnisotropy=99\n\n[Controls]\nbMouseAcceleration=1\n\n");
    // One key changed in place: the spelling, the line ending and the neighbours are the player's.
    NSString *out = FNVIniApply(crlf, @[[FNVIniEntry section:@"display" key:@"IMAXANISOTROPY" value:@"16"]]);
    CHECK([out isEqualToString:CRLF(@"[Display]\nfGamma=1.0\niMaxAnisotropy=16\n; iMaxAnisotropy=99\n\n[Controls]\nbMouseAcceleration=1\n\n")],
          "in-place edit: %s", out.UTF8String);
    // Nothing to change returns the very same text, including when the value only differs in form.
    CHECK(FNVIniApply(crlf, @[[FNVIniEntry section:@"Display" key:@"fGamma" value:@"1.0000"]]) == crlf, "no-op not identical");
    // A new key goes at the end of its own section, before the blank lines that follow it.
    out = FNVIniApply(crlf, @[[FNVIniEntry section:@"Display" key:@"iTexMipMapSkip" value:@"1"]]);
    CHECK([out isEqualToString:CRLF(@"[Display]\nfGamma=1.0\n iMaxAnisotropy = 8 \n; iMaxAnisotropy=99\niTexMipMapSkip=1\n\n[Controls]\nbMouseAcceleration=1\n\n")],
          "insert: %s", out.UTF8String);
    // A section the file lacks is appended, in the file's own line ending, with a final newline.
    out = FNVIniApply(crlf, @[[FNVIniEntry section:@"Water" key:@"bReflectSky" value:@"1"]]);
    CHECK([out hasSuffix:@"[Water]\r\nbReflectSky=1\r\n"] && [out hasPrefix:crlf], "new section: %s", out.UTF8String);
    // A key repeated in a section is changed everywhere, so the first one cannot disagree.
    out = FNVIniApply(@"[A]\nk=1\nk=2\n", @[[FNVIniEntry section:@"A" key:@"k" value:@"3"]]);
    CHECK([out isEqualToString:@"[A]\nk=3\nk=3\n"], "duplicates: %s", out.UTF8String);
    // The same key in another section is somebody else's.
    out = FNVIniApply(@"[A]\nk=1\n[B]\nk=1\n", @[[FNVIniEntry section:@"B" key:@"k" value:@"2"]]);
    CHECK([out isEqualToString:@"[A]\nk=1\n[B]\nk=2\n"], "section scope: %s", out.UTF8String);
    // A file that stops without a final newline gets one when it is written, because the guest
    // appends its own keys without checking: on the Mac that glued bReflectSky=0 onto
    // iWaterReflectHeight=512.
    out = FNVIniApply(@"[Water]\nbReflectSky=0", @[[FNVIniEntry section:@"Water" key:@"bReflectSky" value:@"1"]]);
    CHECK([out isEqualToString:@"[Water]\nbReflectSky=1\n"], "terminator: %s", out.UTF8String);
    out = FNVIniApply(@"[Water]\nbReflectSky=0", @[[FNVIniEntry section:@"Water" key:@"bReflectLODLand" value:@"1"]]);
    CHECK([out isEqualToString:@"[Water]\nbReflectSky=0\nbReflectLODLand=1\n"], "terminator on insert: %s", out.UTF8String);
    // Applying twice is applying once.
    NSArray *edits = @[[FNVIniEntry section:@"Display" key:@"iTexMipMapSkip" value:@"1"],
                       [FNVIniEntry section:@"Water" key:@"bReflectSky" value:@"1"]];
    NSString *once = FNVIniApply(crlf, edits);
    CHECK(FNVIniApply(once, edits) == once, "second application changed something");
    // Latin-1 bytes outside ASCII survive a write.
    NSString *dir = TempDir(), *path = [dir stringByAppendingPathComponent:@"x.ini"];
    Put(path, @"[Display]\nsD3DDevice=Radeon\u00E9 HD\nk=1\n");
    CHECK(FNVIniMergeFile(path, @[[FNVIniEntry section:@"Display" key:@"k" value:@"2"]], nil) == FNVIniWriteChanged, "merge");
    CHECK([Slurp(path) isEqualToString:@"[Display]\nsD3DDevice=Radeon\u00E9 HD\nk=2\n"], "latin-1 not preserved");
    // A file that is not there is not created.
    NSString *none = [dir stringByAppendingPathComponent:@"absent.ini"];
    CHECK(FNVIniMergeFile(none, edits, @".bak") == FNVIniWriteFailed && ![NSFileManager.defaultManager fileExistsAtPath:none], "created a file");
    [NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
}

// Preset recognition, merge and backup, against `realRoot`'s own files or against the fixtures.
static void RunGraphicsSuite(NSString *label, NSString *realRoot) {
    NSString *defaults = realRoot
        ? [Slurp([realRoot stringByAppendingPathComponent:@"Skyrim/SkyrimPrefs.ini"]) copy] : DefaultPrefsText();
    NSArray<NSString *> *names = @[@"Low", @"Medium", @"High", @"Ultra"];

    // ---- the files are found, case-insensitively, and absence is said in words
    Fixture f = MakeFixture(realRoot, defaults);
    FNVGameGraphics *g = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
    CHECK(g.available && g.presetsAvailable, "%s: presets not found (%s)", label.UTF8String, g.presetProblem.UTF8String);
    // rename(2), because NSFileManager refuses a move that only changes case on a case-insensitive volume.
    CHECK(!rename([f.dir stringByAppendingPathComponent:@"VeryHigh.ini"].fileSystemRepresentation,
                  [f.dir stringByAppendingPathComponent:@"veryhigh.INI"].fileSystemRepresentation), "rename");
    [g reload];
    CHECK(g.presetsAvailable, "%s: preset file name case mattered", label.UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:[f.dir stringByAppendingPathComponent:@"medium.ini"] error:NULL];
    [g reload];
    CHECK(!g.presetsAvailable && [g.presetProblem containsString:@"medium.ini"], "%s: missing preset not reported: %s", label.UTF8String, g.presetProblem.UTF8String);
    CHECK([g matchAtLaunch:NO].preset == FNVPresetCustom && ![g applyPreset:FNVPresetLow],
          "%s: applied a preset with one missing", label.UTF8String);
    CHECK(![[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:nil].presetsAvailable, "%s: no directory", label.UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- the shipped default file is not any preset, and is nowhere near one
    f = MakeFixture(realRoot, defaults);
    g = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
    FNVPresetMatch *m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetCustom && !m.isNearClosest && m.compared == 39 && m.differences.count > 20 && m.missing > 0,
          "%s: default file: preset %ld near %d compared %lu differing %lu missing %lu", label.UTF8String, (long)m.preset,
          m.isNearClosest, (unsigned long)m.compared, (unsigned long)m.differences.count, (unsigned long)m.missing);

    // ---- the device's file, as WORK-PLAN item 3 describes it: the shipped default with the two
    // values someone chose by hand (iTexMipMapSkip 1, iMaxAnisotropy 4). Reconstructed, because
    // the file on the iPad cannot be read from here. It must read as Custom, not as the Low or
    // Medium it shares a value or two with.
    NSString *device = FNVIniApply(defaults, @[[FNVIniEntry section:@"Display" key:@"iTexMipMapSkip" value:@"1"],
                                               [FNVIniEntry section:@"Display" key:@"iMaxAnisotropy" value:@"4"],
                                               [FNVIniEntry section:@"Display" key:@"iSize W" value:@"1416"],
                                               [FNVIniEntry section:@"Display" key:@"iSize H" value:@"984"]]);
    Put(f.prefs, device);
    [g reload];
    m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetCustom && !m.isNearClosest, "%s: the device mixture reads as preset %ld", label.UTF8String, (long)m.preset);
    // The sentence the player reads. It must say Custom, and not name a preset as though it were one.
    CHECK([[g presetStatusText] hasPrefix:@"Custom: not one of the four presets."] && ![[g presetStatusText] containsString:@"holds exactly"] &&
          [[g presetStatusText] containsString:@"not in your file at all"], "%s: status for the device mixture: %s", label.UTF8String, [g presetStatusText].UTF8String);
    CHECK([g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == 1 && [g valueOfKnob:FNVKnobAnisotropy atLaunch:NO] == 4 &&
          [g valueOfKnob:FNVKnobShadowDistance atLaunch:NO] == 2500 && isnan([g valueOfKnob:FNVKnobShadowResolution atLaunch:NO]),
          "%s: knobs read the file wrongly (and the default has no iShadowMapResolution)", label.UTF8String);
    // The owner applied Low to that file from the screen and it read "custom, closest Low with 1 of
    // 40 settings differing", with texture detail 1 kept. Texture detail is no longer judged, so a
    // Low file whose texture detail is whatever it is reads as Low, and applying Low over the
    // device's file leaves its Half exactly as it was.
    CHECK([g applyPreset:FNVPresetLow], "%s: apply Low to the device mixture", label.UTF8String);
    m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetLow && m.differences.count == 0 && [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == 1 &&
          [g valueOfKnob:FNVKnobAnisotropy atLaunch:NO] == 1 && [ValueIn(Slurp(f.prefs), @"display/isize w") isEqualToString:@"1416"],
          "%s: the device mixture with Low applied reads as preset %ld (%lu differences)", label.UTF8String, (long)m.preset, (unsigned long)m.differences.count);
    Put(f.prefs, defaults);
    [g reload];

    // ---- a file that says nothing is the same distance from every preset; the tie goes to the
    // lowest, which is also the one that uses the least memory
    Put(f.prefs, @"[General]\nx=1\n"); [g reload];
    m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetCustom && m.closest == FNVPresetLow && m.differences.count == 39 && m.missing == 39,
          "%s: empty file: closest %ld with %lu differences", label.UTF8String, (long)m.closest, (unsigned long)m.differences.count);
    Put(f.prefs, defaults); [g reload];

    // ---- each preset, applied over the default file, is recognised, and nothing else moved
    NSMutableSet<NSString *> *touched = [NSMutableSet set];
    for (int p = 0; p < 4; p++) {
        Put(f.prefs, defaults); [g reload];
        [NSFileManager.defaultManager removeItemAtPath:g.backupPath error:NULL];
        CHECK([g applyPreset:(FNVPresetLow + p)], "%s: apply %s failed", label.UTF8String, names[(NSUInteger)p].UTF8String);
        FNVPresetMatch *got = [g matchAtLaunch:NO];
        CHECK(got.preset == (FNVQualityPreset)p && got.differences.count == 0 && got.closest == (FNVQualityPreset)p,
              "%s: %s read back as %ld with %lu differences", label.UTF8String, names[(NSUInteger)p].UTF8String, (long)got.preset, (unsigned long)got.differences.count);
        NSString *wantStatus = [NSString stringWithFormat:@"Your SkyrimPrefs.ini holds the %@ preset (%@). Texture detail is not part of a preset; it is set under Detail.",
                                names[(NSUInteger)p], FNVQualityPresetFileName((FNVQualityPreset)p)];
        CHECK([[g presetStatusText] isEqualToString:wantStatus], "%s: status for %s: %s", label.UTF8String,
              names[(NSUInteger)p].UTF8String, [g presetStatusText].UTF8String);
        NSString *after = Slurp(f.prefs);
        [touched removeAllObjects];
        // The preset files state 43 keys; a preset applies 39 of them. Anti-aliasing and texture
        // detail are left out of `touched` on purpose, so OtherLinesPreserved holds them to
        // "this very line, byte for byte" like every line that is not graphics.
        [touched addObjectsFromArray:AppliedPresetIDs().allObjects];
        CHECK(touched.count == 39, "%s: the table of preset keys has %lu applied settings, not 39", label.UTF8String, (unsigned long)touched.count);
        [touched addObjectsFromArray:@[@"display/ishadowmapresolutionprimary", @"display/ishadowmapresolutionsecondary"]];
        CHECK(OtherLinesPreserved(defaults, after, touched), "%s: %s disturbed a line that is not its own", label.UTF8String, names[(NSUInteger)p].UTF8String);
        CHECK([RawLine(after, @"iTexMipMapSkip") isEqualToString:RawLine(defaults, @"iTexMipMapSkip")],
              "%s: %s wrote texture detail: '%s' became '%s'", label.UTF8String, names[(NSUInteger)p].UTF8String,
              RawLine(defaults, @"iTexMipMapSkip").UTF8String, RawLine(after, @"iTexMipMapSkip").UTF8String);
        // The player's controls, volumes, gamepad switch and render size are untouched.
        CHECK([ValueIn(after, @"main/bgamepadenable") isEqualToString:@"1"] &&
              [ValueIn(after, @"controls/bmouseacceleration") isEqualToString:@"1"] && [ValueIn(after, @"audiomenu/fval0") isEqualToString:@"0.8000"] &&
              [ValueIn(after, @"display/isize w") isEqualToString:@"1600"], "%s: %s reset something that is not graphics", label.UTF8String, names[(NSUInteger)p].UTF8String);
        // The key whose absence crashed the Mac is there, and the three shadow keys agree.
        NSInteger res = [ValueIn(after, @"display/ishadowmapresolution") integerValue];
        CHECK(res == 512 << p && [ValueIn(after, @"display/ishadowmapresolutionprimary") integerValue] == res &&
              [ValueIn(after, @"display/ishadowmapresolutionsecondary") integerValue] == (res / 2 < 512 ? 512 : res / 2),
              "%s: %s shadow resolution keys %s/%s/%s", label.UTF8String, names[(NSUInteger)p].UTF8String,
              [ValueIn(after, @"display/ishadowmapresolution") UTF8String], [ValueIn(after, @"display/ishadowmapresolutionprimary") UTF8String],
              [ValueIn(after, @"display/ishadowmapresolutionsecondary") UTF8String]);
        // Anti-aliasing is not taken from a preset: Medium says 4x, and the file keeps its 0.
        CHECK([ValueIn(after, @"display/imultisample") isEqualToString:@"0"] && [ValueIn(after, @"display/iwatermultisamples") isEqualToString:@"0"] &&
              ValueIn(after, @"display/bfxaaenabled") == nil, "%s: %s took an anti-aliasing key", label.UTF8String, names[(NSUInteger)p].UTF8String);
        // Idempotent: the same preset again changes no byte and takes no new backup.
        NSData *bytes = [NSData dataWithContentsOfFile:f.prefs];
        CHECK([g applyPreset:(FNVPresetLow + p)] && [[NSData dataWithContentsOfFile:f.prefs] isEqualToData:bytes],
              "%s: %s applied twice is not the same file", label.UTF8String, names[(NSUInteger)p].UTF8String);
        CHECK([g changesForPreset:(FNVPresetLow + p)] == 0, "%s: plan says there is still something to do", label.UTF8String);
    }

    // ---- moving from one preset to another leaves exactly the other
    Put(f.prefs, defaults); [g reload];
    [g applyPreset:FNVPresetVeryHigh];
    [g applyPreset:FNVPresetLow];
    CHECK([g matchAtLaunch:NO].preset == FNVPresetLow, "%s: High then Low is not Low", label.UTF8String);

    // ---- a preset with one value moved by hand is Custom, and says which value
    [g applyPreset:FNVPresetHigh];
    CHECK([g setKnob:FNVKnobAnisotropy value:4], "%s: set anisotropy", label.UTF8String);
    m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetCustom && m.closest == FNVPresetHigh && m.isNearClosest && m.differences.count == 1 && m.missing == 0 &&
          [m.differences[0].key isEqualToString:@"iMaxAnisotropy"] && [m.differences[0].have isEqualToString:@"4"] && [m.differences[0].want isEqualToString:@"8"],
          "%s: High with anisotropy 4: preset %ld closest %ld, %lu differences", label.UTF8String, (long)m.preset, (long)m.closest, (unsigned long)m.differences.count);
    CHECK([[g presetStatusText] isEqualToString:@"Custom: none of the presets, but close to High. It differs in iMaxAnisotropy 4 (High: 8). Choosing High changes only that."],
          "%s: near-preset status: %s", label.UTF8String, [g presetStatusText].UTF8String);
    // A different spelling of the same number is not a difference: High says 4000.0000.
    NSString *spelled = [Slurp(f.prefs) stringByReplacingOccurrencesOfString:@"fShadowDistance=4000.0000" withString:@"fShadowDistance=4000"];
    CHECK(![spelled isEqualToString:Slurp(f.prefs)], "%s: fixture lost fShadowDistance", label.UTF8String);
    Put(f.prefs, FNVIniApply(spelled, @[[FNVIniEntry section:@"Display" key:@"iMaxAnisotropy" value:@"8"]]));
    [g reload];
    CHECK([g matchAtLaunch:NO].preset == FNVPresetHigh, "%s: 4000 is not 4000.0000", label.UTF8String);
    // A preset setting the file does not have is a difference, not a pass.
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *line in [Slurp(f.prefs) componentsSeparatedByString:@"\n"])
        if (![line hasPrefix:@"fSplitDistanceMult"]) [kept addObject:line];
    Put(f.prefs, [kept componentsJoinedByString:@"\n"]); [g reload];
    m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetCustom && m.missing == 1 && m.differences.count == 1 && m.differences[0].have == nil, "%s: a missing key passed", label.UTF8String);
    // The anti-aliasing keys are not judged: a file that says 8x MSAA is still the preset it matches.
    [g applyPreset:FNVPresetHigh];
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"Display" key:@"iMultiSample" value:@"8"]]));
    [g reload];
    CHECK([g matchAtLaunch:NO].preset == FNVPresetHigh, "%s: iMultiSample counted against the preset", label.UTF8String);

    // ---- texture detail is the player's alone: no preset writes it, and none judges it
    // Whatever the file holds -- every value the control offers, a spelling nobody would write, a
    // value off the scale, a duplicate, and no such key at all -- applying any preset leaves that
    // line byte-identical, and the file then reads as the preset applied.
    NSArray<NSString *> *skipLines = @[@"iTexMipMapSkip=0", @"iTexMipMapSkip=1", @"iTexMipMapSkip=2", @"iTexMipMapSkip=3",
                                       @"  iTexMipMapSkip = 1  ", @"iTexMipMapSkip=01", @"itexmipmapskip=0.0000", @"iTexMipMapSkip=banana", @""];
    for (NSString *skipLine in skipLines) {
        for (int p = 0; p < 4; p++) {
            NSString *seeded = [defaults stringByReplacingOccurrencesOfString:@"iTexMipMapSkip=0" withString:skipLine.length ? skipLine : @"; no texture detail here"];
            CHECK(![seeded isEqualToString:defaults] || [skipLine isEqualToString:@"iTexMipMapSkip=0"], "%s: fixture did not take '%s'", label.UTF8String, skipLine.UTF8String);
            Put(f.prefs, seeded); [g reload];
            NSString *was = RawLine(seeded, @"iTexMipMapSkip");
            CHECK([g applyPreset:(FNVPresetLow + p)], "%s: apply %s over '%s'", label.UTF8String, names[(NSUInteger)p].UTF8String, skipLine.UTF8String);
            NSString *now = RawLine(Slurp(f.prefs), @"iTexMipMapSkip");
            CHECK((was == nil && now == nil) || [was isEqualToString:now], "%s: %s over '%s' rewrote it as '%s'", label.UTF8String,
                  names[(NSUInteger)p].UTF8String, skipLine.UTF8String, now.UTF8String);
            CHECK([g matchAtLaunch:NO].preset == (FNVQualityPreset)p, "%s: %s over '%s' reads as preset %ld", label.UTF8String,
                  names[(NSUInteger)p].UTF8String, skipLine.UTF8String, (long)[g matchAtLaunch:NO].preset);
        }
    }
    // The preset files' own texture detail is irrelevant to which preset a file is: low.ini says
    // half and the others say full, and every combination reads as the preset it is.
    for (int p = 0; p < 4; p++)
        for (int skip = 0; skip <= 2; skip++) {
            Put(f.prefs, defaults); [g reload];
            [g applyPreset:(FNVPresetLow + p)]; [g setKnob:FNVKnobTextureSkip value:skip];
            m = [g matchAtLaunch:NO];
            CHECK(m.preset == (FNVQualityPreset)p && m.differences.count == 0 && [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == skip,
                  "%s: %s with texture detail %d reads as preset %ld (%lu differences)", label.UTF8String, names[(NSUInteger)p].UTF8String, skip,
                  (long)m.preset, (unsigned long)m.differences.count);
            CHECK(([[g presetStatusText] hasPrefix:[NSString stringWithFormat:@"Your SkyrimPrefs.ini holds the %@ preset", names[(NSUInteger)p]]]),
                  "%s: %s with texture detail %d does not say it holds the preset: %s", label.UTF8String, names[(NSUInteger)p].UTF8String, skip, [g presetStatusText].UTF8String);
        }
    // And the preset files themselves, used as the prefs file, read as what they are with any texture detail.
    for (int p = 0; p < 4; p++) {
        NSString *presetText = Slurp([f.dir stringByAppendingPathComponent:@[@"low.ini", @"medium.ini", @"high.ini", @"VeryHigh.ini"][(NSUInteger)p]]);
        for (NSString *skip in @[@"0", @"1", @"2"]) {
            Put(f.prefs, FNVIniApply(presetText, @[[FNVIniEntry section:@"Display" key:@"iTexMipMapSkip" value:skip]])); [g reload];
            CHECK([g matchAtLaunch:NO].preset == (FNVQualityPreset)p, "%s: %s.ini with texture detail %s reads as preset %ld", label.UTF8String,
                  names[(NSUInteger)p].UTF8String, skip.UTF8String, (long)[g matchAtLaunch:NO].preset);
        }
        Put(f.prefs, WithoutLine(presetText, @"iTexMipMapSkip")); [g reload];
        CHECK(RawLine(Slurp(f.prefs), @"iTexMipMapSkip") == nil && [g matchAtLaunch:NO].preset == (FNVQualityPreset)p,
              "%s: %s.ini without a texture detail key reads as preset %ld", label.UTF8String, names[(NSUInteger)p].UTF8String, (long)[g matchAtLaunch:NO].preset);
    }
    // A preset file need not state texture detail at all: it is not what the controls read from it.
    {
        Fixture bare = MakeFixture(realRoot, defaults);
        for (NSString *name in @[@"low.ini", @"medium.ini", @"high.ini", @"VeryHigh.ini"]) {
            NSString *path = [bare.dir stringByAppendingPathComponent:name];
            Put(path, WithoutLine(Slurp(path), @"iTexMipMapSkip"));
        }
        FNVGameGraphics *bareG = [[FNVGameGraphics alloc] initWithPrefsPath:bare.prefs presetDirectory:bare.dir];
        CHECK(bareG.presetsAvailable && [bareG applyPreset:FNVPresetHigh] && [bareG matchAtLaunch:NO].preset == FNVPresetHigh,
              "%s: presets that do not state texture detail were refused (%s)", label.UTF8String, bareG.presetProblem.UTF8String);
        [NSFileManager.defaultManager removeItemAtPath:bare.dir error:NULL];
    }
    // The preset sentence stays quiet about texture detail when it is the only thing that differs
    // from the preset, because it is not a difference: nothing in the "differs in" list is texture.
    Put(f.prefs, defaults); [g reload];
    [g applyPreset:FNVPresetHigh]; [g setKnob:FNVKnobTextureSkip value:2]; [g setKnob:FNVKnobAnisotropy value:4];
    CHECK([[g presetStatusText] containsString:@"It differs in iMaxAnisotropy 4 (High: 8)."] && ![[g presetStatusText] containsString:@"TexMip"],
          "%s: texture detail named as a difference: %s", label.UTF8String, [g presetStatusText].UTF8String);
    CHECK([g changesForPreset:FNVPresetHigh] == 1, "%s: High over anisotropy 4 and Quarter textures changes %lu settings", label.UTF8String,
          (unsigned long)[g changesForPreset:FNVPresetHigh]);

    // ---- groups move together, and read Custom when they match nothing
    Put(f.prefs, defaults); [g reload];
    [g applyPreset:FNVPresetLow];
    CHECK([g presetOfGroup:FNVGroupWater atLaunch:NO] == FNVPresetLow && [g presetOfGroup:FNVGroupGrass atLaunch:NO] == FNVPresetLow, "%s: groups after Low", label.UTF8String);
    CHECK([g setGroup:FNVGroupWater toPreset:FNVPresetHigh], "%s: set group", label.UTF8String);
    CHECK([g presetOfGroup:FNVGroupWater atLaunch:NO] == FNVPresetHigh && [g presetOfGroup:FNVGroupGrass atLaunch:NO] == FNVPresetLow &&
          [ValueIn(Slurp(f.prefs), @"water/breflectlodtrees") isEqualToString:@"1"], "%s: water group", label.UTF8String);
    m = [g matchAtLaunch:NO];
    CHECK(m.preset == FNVPresetCustom && m.closest == FNVPresetLow && m.isNearClosest && m.differences.count == 4, "%s: Low with High water: %lu differences", label.UTF8String, (unsigned long)m.differences.count);
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"TerrainManager" key:@"fBlockLevel0Distance" value:@"12345"]])); [g reload];
    CHECK([g presetOfGroup:FNVGroupDrawDistance atLaunch:NO] == FNVPresetCustom, "%s: a hand-set distance still reads as a preset", label.UTF8String);

    // ---- single settings: their scales, and refusal of a value off them
    Put(f.prefs, defaults); [g reload];
    NSString *before = Slurp(f.prefs);
    CHECK(![g setKnob:FNVKnobShadowResolution value:1000] && ![g setKnob:FNVKnobAnisotropy value:3] && ![g setKnob:FNVKnobTextureSkip value:3] &&
          ![g setKnob:FNVKnobTextureSkip value:NAN] && [Slurp(f.prefs) isEqualToString:before], "%s: accepted a value off the scale", label.UTF8String);
    long want[][4] = { {512, 512, 512, 0}, {1024, 1024, 512, 0}, {2048, 2048, 1024, 0}, {4096, 4096, 2048, 0} };
    for (int i = 0; i < 4; i++) {
        CHECK([g setKnob:FNVKnobShadowResolution value:(double)want[i][0]], "%s: shadow res", label.UTF8String);
        NSString *t = Slurp(f.prefs);
        CHECK([ValueIn(t, @"display/ishadowmapresolution") integerValue] == want[i][0] && [ValueIn(t, @"display/ishadowmapresolutionprimary") integerValue] == want[i][1] &&
              [ValueIn(t, @"display/ishadowmapresolutionsecondary") integerValue] == want[i][2], "%s: shadow keys for %ld", label.UTF8String, want[i][0]);
    }
    [g setKnob:FNVKnobAnisotropy value:0];
    CHECK([g valueOfKnob:FNVKnobAnisotropy atLaunch:NO] == 1 && [ValueIn(Slurp(f.prefs), @"display/imaxanisotropy") isEqualToString:@"1"], "%s: Off is written as 1", label.UTF8String);
    [g setKnob:FNVKnobShadowDistance value:99999];
    CHECK([g valueOfKnob:FNVKnobShadowDistance atLaunch:NO] == FNVGameGraphics.shadowDistanceMax, "%s: shadow distance not clamped", label.UTF8String);
    [g setKnob:FNVKnobShadowDistance value:3000];
    CHECK([ValueIn(Slurp(f.prefs), @"display/fshadowdistance") isEqualToString:@"3000.0000"], "%s: shadow distance spelling", label.UTF8String);
    CHECK(OtherLinesPreserved(defaults, Slurp(f.prefs), [NSSet setWithArray:@[@"display/ishadowmapresolutionprimary", @"display/ishadowmapresolutionsecondary",
        @"display/imaxanisotropy", @"display/fshadowdistance"]]), "%s: knobs disturbed other lines", label.UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- the backup: made once, before the first change, from the original bytes, never again
    f = MakeFixture(realRoot, defaults);
    g = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
    NSData *original = [NSData dataWithContentsOfFile:f.prefs];
    CHECK(!g.backupExists, "%s: backup before any change", label.UTF8String);
    CHECK([g setKnob:FNVKnobAnisotropy value:8] && [g valueOfKnob:FNVKnobAnisotropy atLaunch:NO] == 8, "%s: no-op set", label.UTF8String);
    if ([ValueIn(defaults, @"display/imaxanisotropy") isEqualToString:@"8"])
        CHECK(!g.backupExists, "%s: a change that changed nothing made a backup", label.UTF8String);
    CHECK([g applyPreset:FNVPresetMedium], "%s: apply", label.UTF8String);
    CHECK(g.backupExists && [[NSData dataWithContentsOfFile:g.backupPath] isEqualToData:original] &&
          [g.backupPath hasSuffix:@"SkyrimPrefs.ini.before-ios-graphics"], "%s: backup is not the original", label.UTF8String);
    // The player edits the file by hand, then changes something here: the backup stays the original.
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"Display" key:@"fGamma" value:@"1.2"]])); [g reload];
    [g applyPreset:FNVPresetHigh];
    CHECK([[NSData dataWithContentsOfFile:g.backupPath] isEqualToData:original], "%s: backup overwritten", label.UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- what the running game started with, and what has changed since
    f = MakeFixture(realRoot, defaults);
    g = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
    [g setKnob:FNVKnobAnisotropy value:4];
    [g captureLaunchState];
    CHECK(![g changedSinceLaunch] && [g valueOfKnob:FNVKnobAnisotropy atLaunch:YES] == 4, "%s: launch state", label.UTF8String);
    [g applyPreset:FNVPresetMedium];
    CHECK([g changedSinceLaunch] && [g knobChangedSinceLaunch:FNVKnobAnisotropy] && [g groupChangedSinceLaunch:FNVGroupWater],
          "%s: change not pending", label.UTF8String);
    CHECK([[g presetStatusText] hasSuffix:@"\nRestart the game to apply. It is running with Custom settings now."] &&
          [[g presetStatusText] hasPrefix:@"Your SkyrimPrefs.ini holds the Medium preset"], "%s: pending status: %s", label.UTF8String, [g presetStatusText].UTF8String);
    CHECK([g valueOfKnob:FNVKnobAnisotropy atLaunch:YES] == 4 && [g valueOfKnob:FNVKnobAnisotropy atLaunch:NO] == 1 &&
          [g matchAtLaunch:YES].preset == FNVPresetCustom && [g matchAtLaunch:NO].preset == FNVPresetMedium,
          "%s: 'running now' moved with the file", label.UTF8String);
    // Put one back to what the game started with, and that one is no longer pending.
    [g setKnob:FNVKnobAnisotropy value:4];
    CHECK(![g knobChangedSinceLaunch:FNVKnobAnisotropy] && [g changedSinceLaunch], "%s: reverted knob still pending", label.UTF8String);
    // The guest adds keys of its own (the Mac's file shows iShadowFilter, bDeferredShadows ...);
    // that is not a change made here.
    [g captureLaunchState];
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"Display" key:@"iShadowFilter" value:@"3"]])); [g reload];
    CHECK(![g changedSinceLaunch], "%s: the game's own key counted as ours", label.UTF8String);
    // The default file has no iShadowMapResolution (the crash on the Mac). If the game adds its
    // own while it runs, neither the shadow resolution nor anything grouped with it is "changed
    // since launch": nothing here wrote it.
    Put(f.prefs, defaults); [g reload]; [g captureLaunchState];
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"Display" key:@"iShadowMapResolution" value:@"1024"],
                                               [FNVIniEntry section:@"Water" key:@"bReflectSky" value:@"1"]])); [g reload];
    CHECK([g valueOfKnob:FNVKnobShadowResolution atLaunch:NO] == 1024 && isnan([g valueOfKnob:FNVKnobShadowResolution atLaunch:YES]) &&
          ![g knobChangedSinceLaunch:FNVKnobShadowResolution] && ![g groupChangedSinceLaunch:FNVGroupWater] && ![g changedSinceLaunch],
          "%s: a key the game added counted as a change made here", label.UTF8String);
    [g setKnob:FNVKnobShadowResolution value:2048];
    CHECK([g knobChangedSinceLaunch:FNVKnobShadowResolution], "%s: a change made here not pending", label.UTF8String);
    // And if the game wrote the old values back over a change, the screen reads the file, so it
    // shows the old values rather than the ones we meant.
    [g captureLaunchState];
    double started = [g valueOfKnob:FNVKnobAnisotropy atLaunch:YES];
    [g setKnob:FNVKnobAnisotropy value:started == 16 ? 8 : 16];
    CHECK([g knobChangedSinceLaunch:FNVKnobAnisotropy], "%s: change not pending", label.UTF8String);
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"Display" key:@"iMaxAnisotropy" value:[NSString stringWithFormat:@"%.0f", started]]])); [g reload];
    CHECK([g valueOfKnob:FNVKnobAnisotropy atLaunch:NO] == started && ![g knobChangedSinceLaunch:FNVKnobAnisotropy],
          "%s: a reverted file was not shown as reverted", label.UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- a change to texture detail alone is pending for the texture row, and not for the preset row
    // Texture detail is not part of the preset, so "restart, it is running with Low settings now"
    // under a row that says Low would be a sentence about nothing.
    f = MakeFixture(realRoot, defaults);
    g = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
    [g applyPreset:FNVPresetLow]; [g setKnob:FNVKnobTextureSkip value:1];
    [g captureLaunchState];
    [g setKnob:FNVKnobTextureSkip value:0];
    CHECK([g changedSinceLaunch] && [g knobChangedSinceLaunch:FNVKnobTextureSkip] && ![g presetChangedSinceLaunch],
          "%s: texture detail alone: changed %d, texture pending %d, preset pending %d", label.UTF8String, [g changedSinceLaunch],
          [g knobChangedSinceLaunch:FNVKnobTextureSkip], [g presetChangedSinceLaunch]);
    CHECK([g matchAtLaunch:NO].preset == FNVPresetLow && ![[g presetStatusText] containsString:@"Restart"],
          "%s: the preset row nags about a texture change: %s", label.UTF8String, [g presetStatusText].UTF8String);
    [g setKnob:FNVKnobAnisotropy value:8];
    CHECK([g presetChangedSinceLaunch] && [[g presetStatusText] hasSuffix:@"\nRestart the game to apply. It is running with Low settings now."],
          "%s: a change to a preset setting is not pending for the preset row: %s", label.UTF8String, [g presetStatusText].UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- the log line says which settings keep a file from being a preset, not only how many
    // ("custom, closest Low with 1 of 40 settings differing" could not say what that one was).
    f = MakeFixture(realRoot, defaults);
    g = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
    [g applyPreset:FNVPresetLow]; [g setKnob:FNVKnobAnisotropy value:4];
    CHECK([[g summaryAtLaunch:NO] hasPrefix:@"custom, closest Low with 1 of 39 settings differing or missing (iMaxAnisotropy 4 (Low: 1));"],
          "%s: log line: %s", label.UTF8String, [g summaryAtLaunch:NO].UTF8String);
    [g setKnob:FNVKnobAnisotropy value:1];
    CHECK([[g summaryAtLaunch:NO] hasPrefix:@"preset Low;"] && [[g summaryAtLaunch:NO] containsString:@"iTexMipMapSkip="],
          "%s: log line for a preset: %s", label.UTF8String, [g summaryAtLaunch:NO].UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];
}

// FNVSettingsConfigureDisplay hands over to the graphics layer: it is created from the file as
// the launch left it, and not at all when there is no file. It is also where a new install is
// given its starting point, once: the Low preset, and texture detail at its own default.
static NSArray<NSString *> *ChangeableByLaunch(void) {
    // Everything the first launch may write: Low's 39 settings, the shadow-resolution trio, texture detail and the render size.
    NSMutableSet<NSString *> *ids = [AppliedPresetIDs() mutableCopy];
    [ids addObjectsFromArray:@[@"display/ishadowmapresolutionprimary", @"display/ishadowmapresolutionsecondary",
                               @"display/itexmipmapskip", @"display/isize w", @"display/isize h"]];
    return ids.allObjects;
}

static void TestConfigureDisplayGraphics(NSString *label, NSString *realRoot) {
    const char *L = label.UTF8String;
    NSString *defaults = realRoot ? [Slurp([realRoot stringByAppendingPathComponent:@"Skyrim/SkyrimPrefs.ini"]) copy] : DefaultPrefsText();
    CGSize ipad = CGSizeMake(2360, 1640);

    // ---- a new install: no record, nothing the player has chosen. It starts at Low.
    Fixture f = MakeFixture(realRoot, defaults);
    NSData *original = [NSData dataWithContentsOfFile:f.prefs];
    NSString *originalText = Slurp(f.prefs);
    CHECK([ValueIn(originalText, @"display/itexmipmapskip") isEqualToString:@"0"], "%s: the shipped default's texture detail is not Full", L);
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    FNVGameGraphics *g = FNVSettings.shared.gameGraphics;
    CHECK(g != nil && g.available && g.presetsAvailable, "%s: graphics layer not built by ConfigureDisplay", L);
    CHECK([g matchAtLaunch:YES].preset == FNVPresetLow && [g matchAtLaunch:NO].preset == FNVPresetLow &&
          [g valueOfKnob:FNVKnobTextureSkip atLaunch:YES] == 1 && [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == 1,
          "%s: a new install does not start at Low with Half textures: %s", L, [g summaryAtLaunch:YES].UTF8String);
    CHECK(IsStarted(f.prefs), "%s: the first launch did not record that it started the install", L);
    // What the game is started with is what was written before it started, so none of it is "pending".
    CHECK(![g changedSinceLaunch] && ![g presetChangedSinceLaunch], "%s: the starting settings are shown as waiting for a restart", L);
    CHECK([[g summaryAtLaunch:YES] hasPrefix:@"preset Low;"] && [[g summaryAtLaunch:YES] containsString:@"iTexMipMapSkip=1"],
          "%s: log line: %s", L, [g summaryAtLaunch:YES].UTF8String);
    // The copy of the player's file is the file as it was, before the first change of any kind,
    // the render size included: the starting settings are written before iSize is.
    CHECK(g.backupExists && [[NSData dataWithContentsOfFile:g.backupPath] isEqualToData:original],
          "%s: the backup is not the file as it was", L);
    CHECK([NSFileManager.defaultManager fileExistsAtPath:[f.prefs stringByAppendingString:@".before-ios-settings"]],
          "%s: the iSize backup is missing", L);
    NSString *after = Slurp(f.prefs);
    NSMutableSet<NSString *> *mayChange = [NSMutableSet setWithArray:ChangeableByLaunch()];
    CHECK(OtherLinesPreserved(originalText, after, mayChange), "%s: the first launch disturbed a line that is not graphics", L);
    CHECK([ValueIn(after, @"display/isize w") integerValue] == (NSInteger)fnv_display_width() &&
          [ValueIn(after, @"main/bgamepadenable") isEqualToString:@"1"] && [ValueIn(after, @"audiomenu/fval0") isEqualToString:@"0.8000"] &&
          [ValueIn(after, @"display/imultisample") isEqualToString:ValueIn(originalText, @"display/imultisample")],
          "%s: the first launch changed the render size wrongly or reset something that is not graphics", L);
    // Texture detail's default and low.ini agree, as the owner asked: the same number, so a fresh install at Low has nothing to fight over.
    CHECK([ValueIn(Slurp([f.dir stringByAppendingPathComponent:@"low.ini"]), @"display/itexmipmapskip") integerValue] == FNVGameGraphics.defaultTextureSkip &&
          FNVGameGraphics.defaultTextureSkip == 1, "%s: the texture detail default and low.ini disagree", L);

    // ---- the next launch does nothing: the same bytes, the same backup
    NSData *firstBytes = [NSData dataWithContentsOfFile:f.prefs], *firstBackup = [NSData dataWithContentsOfFile:g.backupPath];
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    g = FNVSettings.shared.gameGraphics;
    CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:firstBytes] && [[NSData dataWithContentsOfFile:g.backupPath] isEqualToData:firstBackup] &&
          [g matchAtLaunch:YES].preset == FNVPresetLow, "%s: a second launch changed the file or its backup", L);

    // ---- a choice made since is never overwritten: High and Full textures, then a launch
    CHECK([g applyPreset:FNVPresetHigh] && [g setKnob:FNVKnobTextureSkip value:0], "%s: choosing", L);
    NSData *chosen = [NSData dataWithContentsOfFile:f.prefs];
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    g = FNVSettings.shared.gameGraphics;
    CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:chosen] && [g matchAtLaunch:YES].preset == FNVPresetHigh &&
          [g valueOfKnob:FNVKnobTextureSkip atLaunch:YES] == 0, "%s: a launch replaced what the player chose", L);
    // Not even if the record is lost: the backup is the evidence that the screen has already changed this file.
    SetStarted(f.prefs, NO);
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    g = FNVSettings.shared.gameGraphics;
    CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:chosen] && IsStarted(f.prefs),
          "%s: a launch without the record replaced what the player chose, or did not restore the record", L);
    // "Reset Settings to Defaults" is not a way to lose the record.
    [FNVSettings.shared resetGraphicsSettings]; [FNVSettings.shared resetControlSettings];
    CHECK(IsStarted(f.prefs), "%s: Reset Settings to Defaults cleared the record", L);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- an install that was changed from the screen before the record existed (the iPad, from the morning of 2 December)
    f = MakeFixture(realRoot, defaults);
    NSString *custom = FNVIniApply(defaults, @[[FNVIniEntry section:@"Display" key:@"iMaxAnisotropy" value:@"4"],
                                               [FNVIniEntry section:@"Display" key:@"iTexMipMapSkip" value:@"1"]]);
    Put(f.prefs, custom);
    [original writeToFile:[f.prefs stringByAppendingString:@".before-ios-graphics"] atomically:YES];
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    g = FNVSettings.shared.gameGraphics;
    CHECK([g matchAtLaunch:YES].preset == FNVPresetCustom && [g valueOfKnob:FNVKnobAnisotropy atLaunch:YES] == 4 && IsStarted(f.prefs) &&
          [[NSData dataWithContentsOfFile:g.backupPath] isEqualToData:original],
          "%s: an install the screen had already changed was given Low (%s)", L, [g summaryAtLaunch:YES].UTF8String);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- a file that already holds Low and Half is recorded without a copy of it being made
    f = MakeFixture(realRoot, defaults);
    {
        FNVGameGraphics *pre = [[FNVGameGraphics alloc] initWithPrefsPath:f.prefs presetDirectory:f.dir];
        CHECK([pre applyPreset:FNVPresetLow] && [pre setKnob:FNVKnobTextureSkip value:1], "%s: preparing a Low file", L);
        [NSFileManager.defaultManager removeItemAtPath:pre.backupPath error:NULL];
    }
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    g = FNVSettings.shared.gameGraphics;
    CHECK(IsStarted(f.prefs) && !g.backupExists && [g matchAtLaunch:YES].preset == FNVPresetLow,
          "%s: a file already at Low and Half was copied or not recorded", L);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- texture detail's own default, whatever the seed said: Full, Quarter, a spelling nobody would write, no such key
    for (NSString *seed in @[@"iTexMipMapSkip=0", @"iTexMipMapSkip=2", @"  iTexMipMapSkip = 2 ", @"; none"]) {
        f = MakeFixture(realRoot, [defaults stringByReplacingOccurrencesOfString:@"iTexMipMapSkip=0" withString:seed]);
        FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
        g = FNVSettings.shared.gameGraphics;
        CHECK([g valueOfKnob:FNVKnobTextureSkip atLaunch:YES] == 1 && [g matchAtLaunch:YES].preset == FNVPresetLow,
              "%s: texture detail seeded as '%s' did not start at Half and Low (%s)", L, seed.UTF8String, [g summaryAtLaunch:YES].UTF8String);
        [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];
    }

    // ---- a write that fails records nothing, and the next launch tries again
    if (geteuid() != 0) {
        f = MakeFixture(realRoot, defaults);
        CHECK(!chmod(f.dir.fileSystemRepresentation, 0555), "%s: chmod", L);       // no backup can be made, so nothing may be written
        FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
        g = FNVSettings.shared.gameGraphics;
        CHECK(!IsStarted(f.prefs) && [[NSData dataWithContentsOfFile:f.prefs] isEqualToData:original] && !g.backupExists,
              "%s: a launch that could not write recorded that it had, or wrote without a backup", L);
        chmod(f.dir.fileSystemRepresentation, 0755);
        FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
        g = FNVSettings.shared.gameGraphics;
        CHECK(IsStarted(f.prefs) && [g matchAtLaunch:YES].preset == FNVPresetLow, "%s: the launch after a failed one did not apply Low", L);
        [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];
    }

    // The copy is made before the write. If the write then fails, the copy of an unchanged file must not
    // stay behind to be read, at the next launch, as proof that the player had changed it.
    {
        f = MakeFixture(realRoot, defaults);
        CHECK(!chflags(f.prefs.fileSystemRepresentation, UF_IMMUTABLE), "%s: chflags", L);   // the directory takes a copy; the file refuses to be replaced
        FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
        g = FNVSettings.shared.gameGraphics;
        CHECK(!IsStarted(f.prefs) && !g.backupExists && [[NSData dataWithContentsOfFile:f.prefs] isEqualToData:original],
              "%s: a write that failed after the copy was made recorded the start, or left the copy behind", L);
        chflags(f.prefs.fileSystemRepresentation, 0);
        FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
        g = FNVSettings.shared.gameGraphics;
        CHECK(IsStarted(f.prefs) && [g matchAtLaunch:YES].preset == FNVPresetLow && [[NSData dataWithContentsOfFile:g.backupPath] isEqualToData:original],
              "%s: the launch after a write that failed late did not apply Low", L);
        [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];
    }

    // ---- no presets next to the game: nothing can be applied and nothing is recorded; when they are there, it happens
    f = MakeFixture(realRoot, defaults);
    FNVSettingsConfigureDisplay(ipad, f.prefs, nil);
    g = FNVSettings.shared.gameGraphics;
    CHECK(!IsStarted(f.prefs) && !g.presetsAvailable && !g.backupExists && [ValueIn(Slurp(f.prefs), @"display/itexmipmapskip") isEqualToString:@"0"],
          "%s: starting settings applied without presets, or recorded", L);
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    g = FNVSettings.shared.gameGraphics;
    CHECK(IsStarted(f.prefs) && [g matchAtLaunch:YES].preset == FNVPresetLow, "%s: Low not applied once the presets were found", L);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];

    // ---- no prefs file: nothing is created, no graphics layer, nothing recorded
    f = MakeFixture(realRoot, defaults);
    [NSFileManager.defaultManager removeItemAtPath:f.prefs error:NULL];
    FNVSettingsConfigureDisplay(ipad, f.prefs, f.dir);
    CHECK(FNVSettings.shared.gameGraphics == nil && !IsStarted(f.prefs) && ![NSFileManager.defaultManager fileExistsAtPath:f.prefs],
          "%s: a graphics layer, a record or a file for a file that is not there", L);
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];
}

// ---- the screen itself ---------------------------------------------------------------------
// Builds the real settings screen with no window and drives its controls the way a finger does
// (the cell classes are private to the screen, so they are read through key-value coding). This is
// what stands in for running it, which this environment cannot do on the device.
static UITableViewCell *CellTitled(UITableView *t, NSString *title) {
    for (NSInteger s = 0; s < [t.dataSource numberOfSectionsInTableView:t]; s++)
        for (NSInteger r = 0; r < [t.dataSource tableView:t numberOfRowsInSection:s]; r++) {
            UITableViewCell *c = [t.dataSource tableView:t cellForRowAtIndexPath:[NSIndexPath indexPathForRow:r inSection:s]];
            if (![c respondsToSelector:NSSelectorFromString(@"titleLabel")]) continue;
            if ([[[c valueForKey:@"titleLabel"] text] isEqualToString:title]) return c;
        }
    return nil;
}
static NSArray<NSString *> *SectionTitles(UITableView *t) {
    NSMutableArray *a = [NSMutableArray array];
    for (NSInteger s = 0; s < [t.dataSource numberOfSectionsInTableView:t]; s++)
        [a addObject:[t.dataSource tableView:t titleForHeaderInSection:s] ?: @""];
    return a;
}
static FNVSettingsViewController *gScreen;      // the table's data source is weak: something must own the screen
static UITableView *OpenScreen(FNVSettingsViewController *vc) {
    gScreen = vc;
    [vc loadViewIfNeeded];
    vc.view.frame = CGRectMake(0, 0, 540, 1400);
    [vc viewWillAppear:NO];
    return [vc valueForKey:@"_table"];
}
static NSString *Text(UITableViewCell *c, NSString *label) { return [[c valueForKey:label] text]; }
// UIControl routes actions through UIApplication, which does not exist in this windowless process,
// so sendActionsForControlEvents: would deliver nothing. The cell's own action methods are the
// wiring that matters, and they are what a real touch ends up calling.
static void Send(UITableViewCell *c, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    CHECK([c respondsToSelector:sel], "cell has no %s", selector.UTF8String);
    ((void (*)(id, SEL))[c methodForSelector:sel])(c, sel);
}
static void Tap(UITableViewCell *c, NSInteger index) {
    ((UISegmentedControl *)[c valueForKey:@"segments"]).selectedSegmentIndex = index;
    Send(c, @"segmentPicked");
}
static void Drag(UITableViewCell *c, double value) {
    ((UISlider *)[c valueForKey:@"slider"]).value = (float)value;
    Send(c, @"sliderMoved");
}
static void Lift(UITableViewCell *c) { Send(c, @"sliderReleased"); }

// Nothing can be presented without a window, so "asks first" and "says it could not save" would be
// untestable. This screen records the alert it was asked to present instead, which is what the real
// one would have put in front of the player, and its actions can be pressed by their titles.
static UIAlertController *gAlert;
@interface AlertCapturingScreen : FNVSettingsViewController @end
@implementation AlertCapturingScreen
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    gAlert = [vc isKindOfClass:UIAlertController.class] ? (UIAlertController *)vc : nil;
}
@end
static NSArray<NSString *> *ActionTitles(UIAlertController *a) {
    NSMutableArray *t = [NSMutableArray array];
    for (UIAlertAction *x in a.actions) [t addObject:x.title ?: @""];
    return t;
}
static void Press(UIAlertController *a, NSString *title) {
    for (UIAlertAction *x in a.actions)
        if ([x.title isEqualToString:title]) {
            void (^handler)(UIAlertAction *) = [x valueForKey:@"handler"];
            CHECK(handler != nil, "alert action '%s' has no handler", title.UTF8String);
            if (handler) handler(x);
            return;
        }
    CHECK(NO, "alert has no action '%s'", title.UTF8String);
}

// ---- what the player can read ---------------------------------------------------------------
// Every string the screen is showing, in the state it is in: section headers and footers, each
// row's title, value, note and segment titles, and the text of the rows that are only text.
static NSArray<NSString *> *AllStrings(UITableView *t) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSInteger s = 0; s < [t.dataSource numberOfSectionsInTableView:t]; s++) {
        NSString *h = [t.dataSource tableView:t titleForHeaderInSection:s], *ft = [t.dataSource tableView:t titleForFooterInSection:s];
        if (h) [out addObject:h];
        if (ft) [out addObject:ft];
        for (NSInteger r = 0; r < [t.dataSource tableView:t numberOfRowsInSection:s]; r++) {
            UITableViewCell *c = [t.dataSource tableView:t cellForRowAtIndexPath:[NSIndexPath indexPathForRow:r inSection:s]];
            if ([c respondsToSelector:NSSelectorFromString(@"titleLabel")]) {
                for (NSString *label in @[@"titleLabel", @"valueLabel", @"noteLabel"]) {
                    NSString *x = [[c valueForKey:label] text];
                    if (x) [out addObject:x];
                }
                UISegmentedControl *seg = [c valueForKey:@"segments"];
                for (NSUInteger i = 0; i < (NSUInteger)seg.numberOfSegments; i++) [out addObject:[seg titleForSegmentAtIndex:i] ?: @""];
            } else if ([c.contentConfiguration isKindOfClass:UIListContentConfiguration.class]) {
                NSString *x = [(UIListContentConfiguration *)c.contentConfiguration text];
                if (x) [out addObject:x];
            }
        }
    }
    return out;
}
// The reasoning about crashes and memory belongs in comments and documents. A player choosing a
// quality level is not told about the history of the port.
static void CheckNoCrashTalk(const char *where, NSArray<NSString *> *strings) {
    for (NSString *x in strings) {
        NSString *low = x.lowercaseString;
        CHECK(![low containsString:@"crash"] && ![low containsString:@"out-of-memory"] && ![low containsString:@"out of memory"],
              "player-facing text mentions crashes (%s): %s", where, x.UTF8String);
    }
}
static void CheckAlertNoCrashTalk(const char *where, UIAlertController *a) {
    CHECK(a != nil, "no alert to read (%s)", where);
    if (!a) return;
    CheckNoCrashTalk(where, [@[a.title ?: @"", a.message ?: @""] arrayByAddingObjectsFromArray:ActionTitles(a)]);
}

static void TestSettingsScreen(void) {
    // A new install: the first launch gives the file Low and Half textures, and the launcher screen opens on that.
    Fixture f = MakeFixture(nil, DefaultPrefsText());
    NSData *original = [NSData dataWithContentsOfFile:f.prefs];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), f.prefs, f.dir);
    FNVGameGraphics *g = FNVSettings.shared.gameGraphics;
    CHECK([g matchAtLaunch:YES].preset == FNVPresetLow && [g valueOfKnob:FNVKnobTextureSkip atLaunch:YES] == 1, "a new install does not start at Low");

    gAlert = nil;
    UITableView *t = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModeLauncher]);
    UITableViewCell *preset = CellTitled(t, @"Quality preset");
    CHECK([Text(preset, @"valueLabel") isEqualToString:@"Low"] && [[preset valueForKey:@"segments"] selectedSegmentIndex] == 0 &&
          [Text(preset, @"noteLabel") hasPrefix:@"Your SkyrimPrefs.ini holds the Low preset (low.ini)."] &&
          ![Text(preset, @"noteLabel") containsString:@"Restart"], "a new install's preset row: %s", Text(preset, @"noteLabel").UTF8String);
    UITableViewCell *tex = CellTitled(t, @"Texture detail");
    CHECK([Text(tex, @"valueLabel") isEqualToString:@"Half size"] && [[tex valueForKey:@"segments"] selectedSegmentIndex] == 1 &&
          [Text(tex, @"noteLabel") containsString:@"a new install starts at Half"] && [Text(tex, @"noteLabel") containsString:@"Quality presets leave this as you set it"] &&
          ![Text(tex, @"noteLabel") containsString:@"Restart"], "a new install's texture row: %s", Text(tex, @"noteLabel").UTF8String);
    CheckNoCrashTalk("new install", AllStrings(t));

    // Texture detail chosen by hand does not turn the preset into Custom. In launcher mode there is no
    // mid-game restart warning on the screen, while the model still tracks pending state when asked.
    Tap(tex, 0);
    tex = CellTitled(t, @"Texture detail"); preset = CellTitled(t, @"Quality preset");
    CHECK([g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == 0 && [g matchAtLaunch:NO].preset == FNVPresetLow, "Full textures made the file something other than Low");
    CHECK([Text(preset, @"valueLabel") isEqualToString:@"Low"] && [[preset valueForKey:@"segments"] selectedSegmentIndex] == 0 &&
          ![Text(preset, @"noteLabel") containsString:@"Restart"] && ![[[preset valueForKey:@"noteLabel"] textColor] isEqual:UIColor.systemOrangeColor],
          "the preset row reacts to a texture change: '%s' / %s", Text(preset, @"valueLabel").UTF8String, Text(preset, @"noteLabel").UTF8String);
    CHECK([Text(tex, @"valueLabel") isEqualToString:@"Full size"] &&
          ![Text(tex, @"noteLabel") containsString:@"Restart"] &&
          ![[[tex valueForKey:@"noteLabel"] textColor] isEqual:UIColor.systemOrangeColor] &&
          [g knobChangedSinceLaunch:FNVKnobTextureSkip],
          "launcher texture row note unexpected: %s", Text(tex, @"noteLabel").UTF8String);
    CheckNoCrashTalk("texture changed", AllStrings(t));
    Tap(tex, 1);                                                        // and back to what the game started with
    CHECK(![g knobChangedSinceLaunch:FNVKnobTextureSkip] && ![Text(CellTitled(t, @"Texture detail"), @"noteLabel") containsString:@"Restart"], "texture note stayed after putting it back");

    // The game started with High, and launcher Graphics Settings shows Game graphics, Detail, and Rendering without On-screen controls / Layout.
    [g applyPreset:FNVPresetHigh];
    [g captureLaunchState];
    t = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModeLauncher]);
    NSArray<NSString *> *titles = SectionTitles(t);
    CHECK([titles containsObject:@"Game graphics"] && [titles containsObject:@"Detail"] && [titles containsObject:@"Rendering"],
          "sections: %s", [titles componentsJoinedByString:@" | "].UTF8String);
    CHECK(![titles containsObject:@"On-screen controls"] && ![titles containsObject:@"Layout"],
          "launcher screen leaked in-game control sections: %s", [titles componentsJoinedByString:@" | "].UTF8String);
    CHECK(CellTitled(t, @"Edit Control Layout…") == nil, "launcher screen showed layout editor row");
    CHECK([titles indexOfObject:@"Game graphics"] < [titles indexOfObject:@"Detail"] &&
          [titles indexOfObject:@"Detail"] < [titles indexOfObject:@"Rendering"], "section order");

    // The preset row says which preset is in effect, in its value and in its note.
    preset = CellTitled(t, @"Quality preset");
    CHECK(preset != nil, "no preset row");
    UISegmentedControl *seg = [preset valueForKey:@"segments"];
    CHECK(seg.numberOfSegments == 4 && seg.selectedSegmentIndex == 2 && [Text(preset, @"valueLabel") isEqualToString:@"High"] &&
          [Text(preset, @"noteLabel") containsString:@"holds the High preset"] &&
          [Text(preset, @"noteLabel") containsString:@"Texture detail is not part of a preset; it is set under Detail."],
          "preset row: segment %ld, value '%s'", (long)seg.selectedSegmentIndex, Text(preset, @"valueLabel").UTF8String);
    // High did not touch texture detail, which is still Half, and it says so.
    CHECK([Text(CellTitled(t, @"Texture detail"), @"valueLabel") isEqualToString:@"Half size"], "High changed texture detail");
    // The rows the task asks for are there, and read the file.
    for (NSString *title in @[@"Texture detail", @"Anisotropic filtering", @"Shadow resolution", @"Shadow distance", @"Draw distance",
                              @"Trees", @"Grass", @"Water reflections", @"Render scale", @"Upscaler", @"Anti-aliasing"])
        CHECK(CellTitled(t, title) != nil, "no row '%s'", title.UTF8String);
    CHECK([Text(CellTitled(t, @"Anisotropic filtering"), @"valueLabel") isEqualToString:@"8×"], "anisotropy label");
    CHECK([Text(CellTitled(t, @"Draw distance"), @"valueLabel") isEqualToString:@"High"], "draw distance label");
    // At 65% the row should report both resolutions and explain when the choice takes effect.
    NSString *scaleNote = Text(CellTitled(t, @"Render scale"), @"noteLabel");
    CHECK([scaleNote hasPrefix:@"1534 × 1066, scaled to 2360 × 1640. "] &&
          [scaleNote containsString:@"Applies when you tap Play"] &&
          [scaleNote containsString:@"reduce pixel workload"] &&
          [scaleNote containsString:@"soften fine details"], "render scale note: %s", scaleNote.UTF8String);
    CheckNoCrashTalk("High", AllStrings(t));

    // A finger on Low while High is in effect: a clean switch, so it is applied at once, with nothing asked.
    gAlert = nil;
    Tap(preset, 0);
    CHECK(gAlert == nil, "a switch from one preset to another asked something: %s", gAlert.message.UTF8String);
    CHECK([g matchAtLaunch:NO].preset == FNVPresetLow && [g matchAtLaunch:YES].preset == FNVPresetHigh && [g changedSinceLaunch],
          "tapping Low did not write Low (file says %ld)", (long)[g matchAtLaunch:NO].preset);
    // Launcher mode shows the new INI preset cleanly without orange restart banners; model still reports pending state when showPending=YES.
    preset = CellTitled(t, @"Quality preset");
    NSString *note = Text(preset, @"noteLabel");
    CHECK([Text(preset, @"valueLabel") isEqualToString:@"Low"] && [note containsString:@"holds the Low preset"] &&
          ![note containsString:@"Restart"] &&
          [[g presetStatusTextShowingPending:YES] containsString:@"Restart the game to apply. It is running with High settings now."],
          "pending/launcher note: %s", note.UTF8String);
    // Texture detail was not part of that change, so it has nothing pending.
    CHECK(![Text(CellTitled(t, @"Texture detail"), @"noteLabel") containsString:@"Restart"] &&
          [Text(CellTitled(t, @"Texture detail"), @"valueLabel") isEqualToString:@"Half size"], "a preset made the texture row pending: %s",
          Text(CellTitled(t, @"Texture detail"), @"noteLabel").UTF8String);
    CHECK([g groupChangedSinceLaunch:FNVGroupWater], "water group model change");
    CheckNoCrashTalk("Low pending", AllStrings(t));

    // Every other clean switch asks nothing either, however the texture detail compares with the
    // preset's own file: Medium, High and Very High all say full-size textures, and the file says Half.
    for (NSInteger i = 1; i < 4; i++) {
        gAlert = nil;
        Tap(CellTitled(t, @"Quality preset"), i);
        CHECK(gAlert == nil && [g matchAtLaunch:NO].preset == (FNVQualityPreset)i && [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == 1,
              "choosing preset %ld from a clean preset: alert %s, file says %ld, texture %.0f", (long)i, gAlert.message.UTF8String,
              (long)[g matchAtLaunch:NO].preset, [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO]);
    }
    Tap(CellTitled(t, @"Quality preset"), 0);

    // A slider that is a file write: the thumb moving changes the label, only lifting the finger writes.
    UITableViewCell *dist = CellTitled(t, @"Shadow distance");
    double before = [g valueOfKnob:FNVKnobShadowDistance atLaunch:NO];
    Drag(dist, 5500);
    CHECK([Text(dist, @"valueLabel") isEqualToString:@"5500"] && [g valueOfKnob:FNVKnobShadowDistance atLaunch:NO] == before,
          "slider wrote while still being dragged");
    Lift(dist);
    CHECK([g valueOfKnob:FNVKnobShadowDistance atLaunch:NO] == 5500, "slider did not write on release");

    // A value that is not a preset's is not a segment: nothing is selected, and the label says Custom.
    Tap(CellTitled(t, @"Anisotropic filtering"), 3);                        // 8x; Low says off
    UITableViewCell *p2 = CellTitled(t, @"Quality preset");
    CHECK([Text(p2, @"valueLabel") isEqualToString:@"Custom"] && [[p2 valueForKey:@"segments"] selectedSegmentIndex] == UISegmentedControlNoSegment &&
          [Text(p2, @"noteLabel") hasPrefix:@"Custom: none of the presets, but close to Low. It differs in iMaxAnisotropy 8 (Low: 1)"] &&
          ![Text(p2, @"noteLabel") containsString:@"TexMip"],
          "custom row: '%s' / %s", Text(p2, @"valueLabel").UTF8String, Text(p2, @"noteLabel").UTF8String);
    CheckNoCrashTalk("custom", AllStrings(t));

    // From Custom, a tap on a preset asks first: it would replace values chosen one at a time. It asks
    // nothing about texture detail, which a preset does not touch, and says that it stays. Nothing is
    // written until the player confirms, and then texture detail is whatever it was.
    Tap(CellTitled(t, @"Texture detail"), 2);                               // Quarter, a value no preset states
    NSData *beforeTap = [NSData dataWithContentsOfFile:f.prefs];
    gAlert = nil;
    Tap(CellTitled(t, @"Quality preset"), 2);
    CHECK(gAlert != nil, "choosing High from Custom did not ask");
    if (gAlert) {
        CHECK([gAlert.title isEqualToString:@"Apply High?"] && [ActionTitles(gAlert) isEqualToArray:(@[@"Cancel", @"Apply"])],
              "alert: '%s' with %s", gAlert.title.UTF8String, [ActionTitles(gAlert) componentsJoinedByString:@"|"].UTF8String);
        CHECK([gAlert.message containsString:@"replacing any you chose yourself"] && [gAlert.message containsString:@"Texture detail stays as it is."] &&
              [gAlert.message containsString:@"kept as it is (SkyrimPrefs.ini.before-ios-graphics)"] && ![gAlert.message.lowercaseString containsString:@"memory"],
              "alert message: %s", gAlert.message.UTF8String);
        CheckAlertNoCrashTalk("apply from Custom", gAlert);
        CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:beforeTap], "a preset was written before the player confirmed it");
        UIAlertController *asked = gAlert;
        Press(asked, @"Cancel");
        CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:beforeTap], "Cancel wrote the preset");
        Press(asked, @"Apply");
        CHECK([g matchAtLaunch:NO].preset == FNVPresetHigh && [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO] == 2,
              "Apply did not write High and leave texture detail at 2 (preset %ld, texture %.0f)", (long)[g matchAtLaunch:NO].preset, [g valueOfKnob:FNVKnobTextureSkip atLaunch:NO]);
    }
    // If the copy of the player's file has gone, the alert says one will be made, not that one is kept.
    Tap(CellTitled(t, @"Anisotropic filtering"), 1);
    [NSFileManager.defaultManager removeItemAtPath:g.backupPath error:NULL];
    gAlert = nil;
    Tap(CellTitled(t, @"Quality preset"), 0);
    CHECK(gAlert != nil && [gAlert.message containsString:@"A copy of your file as it is now is kept first"], "alert without a backup: %s", gAlert.message.UTF8String);
    CheckAlertNoCrashTalk("apply, no backup yet", gAlert);
    Press(gAlert, @"Cancel");

    // Cells are reused between rows: a row whose value matches no segment must not inherit a selection.
    [g setGroup:FNVGroupGrass toPreset:FNVPresetHigh];
    UITableViewCell *grass = CellTitled(t, @"Grass");
    CHECK([[grass valueForKey:@"segments"] selectedSegmentIndex] == 2, "grass group after High");
    Put(f.prefs, FNVIniApply(Slurp(f.prefs), @[[FNVIniEntry section:@"Grass" key:@"fGrassStartFadeDistance" value:@"1234"]]));
    [g reload];
    grass = CellTitled(t, @"Grass");
    CHECK([[grass valueForKey:@"segments"] selectedSegmentIndex] == UISegmentedControlNoSegment && [Text(grass, @"valueLabel") isEqualToString:@"Custom"],
          "a custom grass value kept a segment selected");
    CheckNoCrashTalk("custom grass", AllStrings(t));

    // Reset Display Settings asks cleanly and leaves game graphics in SkyrimPrefs.ini and the record alone.
    NSData *graphicsNow = [NSData dataWithContentsOfFile:f.prefs];
    NSInteger resetSection = [t.dataSource numberOfSectionsInTableView:t] - 1;
    gAlert = nil;
    [t.delegate tableView:t didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:resetSection]];
    CHECK(gAlert != nil && [gAlert.title isEqualToString:@"Reset display settings?"], "launcher reset did not ask");
    CheckAlertNoCrashTalk("launcher reset", gAlert);
    Press(gAlert, @"Reset");
    CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:graphicsNow] && IsStarted(f.prefs), "Reset Display Settings touched the game graphics or lost the record");

    // In-game mode: live settings only (Upscaler, Anti-aliasing, On-screen controls, Layout, Reset Settings to Defaults).
    // Verify Reset Settings to Defaults resets live rendering and controls, leaving renderScalePct and SkyrimPrefs.ini untouched.
    FNVSettings *settings = FNVSettings.shared;
    UITableView *performance = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModePerformance]);
    CHECK([gScreen.title isEqualToString:@"Performance"] && CellTitled(performance, @"FPS limit") &&
          CellTitled(performance, @"Render scale") && !CellTitled(performance, @"Quality preset") &&
          ![SectionTitles(performance) containsObject:@"Steam Cloud"], "Performance screen");
    Tap(CellTitled(performance, @"FPS limit"), 0);
    CHECK(settings.fpsLimit == 30 && fnv_graphics_snapshot().fps_limit == 30, "Performance battery cap");
    CHECK([[NSData dataWithContentsOfFile:f.prefs] isEqualToData:graphicsNow], "Performance changed INI");
    settings.renderScalePct = 85;
    settings.upscaler = 0;
    settings.antiAliasing = 1;
    settings.controlScale = 1.4;
    UITableView *inGame = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModeInGame]);
    CHECK([[CellTitled(inGame, @"FPS limit") valueForKey:@"segments"] selectedSegmentIndex] == 0,
          "in-game settings did not pick up Battery");
    Tap(CellTitled(inGame, @"FPS limit"), 1);
    CHECK(settings.fpsLimit == 60 && fnv_graphics_snapshot().fps_limit == 60, "in-game performance cap");
    Tap(CellTitled(inGame, @"FPS limit"), 0);
    NSArray<NSString *> *inGameSections = SectionTitles(inGame);
    CHECK(([inGameSections containsObject:@"Rendering"] && [inGameSections containsObject:@"On-screen controls"] &&
           [inGameSections containsObject:@"Layout"]),
          "in-game sections: %s", [inGameSections componentsJoinedByString:@" | "].UTF8String);
    CHECK((![inGameSections containsObject:@"Game graphics"] && ![inGameSections containsObject:@"Detail"]),
          "in-game screen showed restart-required sections");
    CHECK(CellTitled(inGame, @"Upscaler") != nil && CellTitled(inGame, @"Anti-aliasing") != nil,
          "in-game screen missing live rendering controls");
    BOOL hasEditLayout = NO;
    for (NSString *str in AllStrings(inGame)) {
        if ([str isEqualToString:@"Edit Control Layout…"]) { hasEditLayout = YES; break; }
    }
    CHECK(hasEditLayout, "in-game screen missing Edit Control Layout action");
    CHECK(CellTitled(inGame, @"Quality preset") == nil && CellTitled(inGame, @"Texture detail") == nil &&
          CellTitled(inGame, @"Render scale") == nil, "in-game screen leaked restart-required rows");
    CheckNoCrashTalk("in-game mode", AllStrings(inGame));

    NSInteger inGameResetSec = [inGame.dataSource numberOfSectionsInTableView:inGame] - 1;
    gAlert = nil;
    [inGame.delegate tableView:inGame didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:inGameResetSec]];
    CHECK(gAlert != nil && [gAlert.title isEqualToString:@"Reset settings?"], "in-game reset did not ask");
    CheckAlertNoCrashTalk("in-game reset", gAlert);
    Press(gAlert, @"Reset");
    CHECK(settings.fpsLimit == 60 && settings.upscaler == 1 && settings.antiAliasing == 0 && NEAR(settings.controlScale, 1.0),
          "in-game reset did not reset live rendering and controls");
    CHECK(settings.renderScalePct == 85 && [[NSData dataWithContentsOfFile:f.prefs] isEqualToData:graphicsNow],
          "in-game reset touched render scale or SkyrimPrefs.ini");
    [settings resetGraphicsSettings];

    // The shipped default has no iShadowMapResolution. An install started already is left as it is.
    Fixture fresh = MakeFixture(nil, DefaultPrefsText());
    SetStarted(fresh.prefs, YES);
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), fresh.prefs, fresh.dir);
    t = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModeLauncher]);
    CHECK([Text(CellTitled(t, @"Shadow resolution"), @"valueLabel") isEqualToString:@"Not set"], "shadow resolution of a fresh file is not 'Not set'");
    CHECK([Text(CellTitled(t, @"Quality preset"), @"valueLabel") isEqualToString:@"Custom"] &&
          [Text(CellTitled(t, @"Quality preset"), @"noteLabel") hasPrefix:@"Custom: not one of the four presets."], "the shipped default does not read as Custom");
    CheckNoCrashTalk("shipped default", AllStrings(t));
    Tap(CellTitled(t, @"Shadow resolution"), 1);
    NSString *shNote = Text(CellTitled(t, @"Shadow resolution"), @"noteLabel");
    CHECK(![shNote.lowercaseString containsString:@"nan"] &&
          [Text(CellTitled(t, @"Shadow resolution"), @"valueLabel") isEqualToString:@"1024"],
          "fresh-file shadow note/value after tap: %s", shNote.UTF8String);
    // From the shipped default (Custom, nowhere near a preset) the confirmation says how much it replaces.
    FNVGameGraphics *freshG = FNVSettings.shared.gameGraphics;
    gAlert = nil;
    Tap(CellTitled(t, @"Quality preset"), 0);
    CHECK((gAlert != nil && [gAlert.message containsString:[NSString stringWithFormat:@"This sets %lu of them to Low's values", (unsigned long)[freshG changesForPreset:FNVPresetLow]]]),
          "alert over the shipped default: %s", gAlert.message.UTF8String);
    CheckAlertNoCrashTalk("apply over the shipped default", gAlert);
    Press(gAlert, @"Cancel");
    // A write that fails says so, in words that say nothing about crashes, and writes nothing.
    NSString *gone = fresh.prefs;
    [NSFileManager.defaultManager removeItemAtPath:gone error:NULL];
    gAlert = nil;
    Tap(CellTitled(t, @"Quality preset"), 3);
    CHECK(gAlert != nil && [gAlert.title isEqualToString:@"Apply Ultra?"], "choosing Ultra over the shipped default did not ask");
    Press(gAlert, @"Apply");                                               // the file is gone, so the write fails
    CHECK(gAlert != nil && [gAlert.title isEqualToString:@"Could not save"], "a failed write did not say so (alert %s)", gAlert.title.UTF8String);
    CheckAlertNoCrashTalk("could not save", gAlert);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:gone], "a failed write created a file");
    [NSFileManager.defaultManager removeItemAtPath:fresh.dir error:NULL];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), f.prefs, f.dir);       // back to the first fixture's file
    g = FNVSettings.shared.gameGraphics;

    // No presets next to the game: the preset and group rows are replaced by the reason, the rest stays.
    [NSFileManager.defaultManager removeItemAtPath:[f.dir stringByAppendingPathComponent:@"high.ini"] error:NULL];
    [g reload];
    t = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModeLauncher]);
    CHECK(CellTitled(t, @"Quality preset") == nil && CellTitled(t, @"Draw distance") == nil && CellTitled(t, @"Texture detail") != nil &&
          CellTitled(t, @"Shadow distance") != nil && CellTitled(t, @"Render scale") != nil, "screen without presets");
    CheckNoCrashTalk("no presets", [AllStrings(t) arrayByAddingObject:g.presetProblem ?: @""]);
    // No prefs file at all: the game graphics are not offered, rendering still is.
    [NSFileManager.defaultManager removeItemAtPath:f.prefs error:NULL];
    FNVSettingsConfigureDisplay(CGSizeMake(2360, 1640), f.prefs, f.dir);
    t = OpenScreen([[AlertCapturingScreen alloc] initWithMode:FNVSettingsModeLauncher]);
    CHECK(CellTitled(t, @"Texture detail") == nil && CellTitled(t, @"Render scale") != nil && CellTitled(t, @"Upscaler") != nil &&
          ![SectionTitles(t) containsObject:@"Detail"], "screen without a prefs file");
    CheckNoCrashTalk("no prefs file", AllStrings(t));
    CHECK(original.length > 0, "fixture");
    [NSFileManager.defaultManager removeItemAtPath:f.dir error:NULL];
}

static void TestGameGraphics(void) {
    TestIniPrimitives();
    RunGraphicsSuite(@"fixture", nil);
    NSString *real = RealGameRoot();
    if (real) { RunGraphicsSuite(@"real files", real); printf("game graphics: also checked against the preset files in %s (read only, copied)\n", real.UTF8String); }
    else printf("game graphics: no game root found, real preset files not checked\n");
    TestConfigureDisplayGraphics(@"fixture", nil);
    if (real) TestConfigureDisplayGraphics(@"real files", real);
    TestSettingsScreen();
}

int main(void) {
    @autoreleasepool {
        NSString *domain = NSProcessInfo.processInfo.processName;
        [NSUserDefaults.standardUserDefaults removePersistentDomainForName:domain];
        TestSetMembership();
        TestDefaultsUnchanged();
        TestMoveSurvivesResize();
        TestAnchoredIsMovable();
        TestCharacterCreationControls();
        TestEssentialCannotHide();
        TestPlacementPerSet();
        TestHiddenPerSet();
        TestResetAndPersistence();
        TestLayoutExchange();
        TestMigrationFromV1();
        TestDeviceProfile();
        TestShippedProfilesAreWellFormed();
        TestStickDefaults();
        TestStickMoves();
        TestStickPersistence();
        TestStickMigration();
        TestStickInProfile();
        TestStickTouchHandling();
        TestNoGestures();
        TestEditorChrome();
        TestEditorChromeFollowsTheLayout();
        TestEditorMovesTheStick();
        TestJournalSwitchImmediate();
        TestContextTransitions();
        TestRenderSizeMatchesDisplay();
        TestSettingsAndIni();
        TestGameGraphics();
        [NSUserDefaults.standardUserDefaults removePersistentDomainForName:domain];
    }
    if (failures) { printf("%d failure(s)\n", failures); return 1; }
    printf("ios layout/settings: all checks passed\n");
    return 0;
}
