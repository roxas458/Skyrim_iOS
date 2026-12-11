#pragma once
#include <stdint.h>

// Skyrim's own gamepad bindings, read from interface/controls/360/controlmap.txt inside
// Skyrim - Interface.bsa.
//
//   LT 0x0009 Left Attack/Block      RT 0x000a Right Attack/Block
//   A  0x1000 Activate / Accept      X  0x4000 Ready Weapon
//   B  0x2000 Tween Menu / Cancel    Y  0x8000 Jump
//   LB 0x0100 Sprint                 RB 0x0200 Shout
//   L3 0x0040 Sneak                  R3 0x0080 Toggle POV
//   Start 0x0010 Journal             Back 0x0020 Wait
//   D-pad up/down 0x0001/0x0002 Favorites, left/right 0x0004/0x0008 Hotkey 1/2
//
// The same file's Menu Mode section binds the LEFT STICK to menu navigation, with A as Accept
// and B as Cancel. Menus therefore need no d-pad on screen: the movement stick already drives
// them, and Interact and Stats double as Accept and Cancel.

typedef enum {
    FNVControlButton = 0,
    FNVControlTriggerLeft,
    FNVControlTriggerRight,
    FNVControlPrimary,        // Attack when the weapon is out, Interact when it is away
    FNVControlDPad,           // one disc, four directions, slide between them
    FNVControlStick,          // the movement stick: not a button, see its entry below
} FNVControlKind;

// A conversation gets a set of its own, and it is two buttons: the one that picks a reply and
// the one that ends it. Everything else -- jump, sneak, the weapon, the journal -- does nothing
// while an NPC is talking, and a row of dead buttons over somebody's face is worse than no
// buttons. The game agrees: its own prompt in that screen is "Exit" and nothing more.
//
// The overlay thins out when the weapon is away, which is most of the time spent exploring;
// that is driven by the Weapon button, which the overlay owns. Menu mode is driven by the
// game itself: fnv_menu_depth() reads Skyrim's own count of menus holding input, so the
// overlay swaps to the menu set on the exact frame a menu opens and back when it closes.
enum {
    FNVModeSheathed = 1,
    FNVModeDrawn    = 2,
    FNVModeMenu     = 4,   // a menu is open over a loaded game
    FNVModeFrontend = 8,   // intro videos, main menu, the load that follows: no world yet
    FNVModeJournal  = 16,  // that menu is the journal; always set together with FNVModeMenu, and
                           // no control is keyed to it alone any more (see "menu only" below)
    FNVModeDialogue = 32,  // talking to somebody: no menu is open, but nothing else works
    FNVModePlay     = FNVModeSheathed | FNVModeDrawn,   // any time a menu is not up
    FNVModeInGame   = FNVModePlay | FNVModeMenu,        // a world is loaded, menu or not
    FNVModeAlways   = FNVModeInGame | FNVModeFrontend,
};

typedef struct {
    const char *id;
    const char *label;
    FNVControlKind kind;
    uint16_t mask;
    float radius;
    float ax, ay;             // points from the bottom-right of the safe area (the stick: bottom-LEFT)
    int camera_drag;
    uint8_t modes;
    // Controls that have to line up with something the game itself draws are placed as a
    // fraction of the view instead, measured from the top-left, so they stay on their mark at
    // any resolution. Zero means "use ax/ay".
    float fx, fy;
    // Sprint latches: a tap turns it on and the next tap turns it off. Holding a finger on a
    // button for a long sprint costs a finger that the camera needs.
    uint8_t toggle;
} FNVControl;

// The movement stick floats. A touch that begins inside the stick's ZONE and not on a button
// puts the stick down where the finger landed, and lifting the finger takes movement back to
// neutral; between touches the ring rests at the stick's home. Until the player moves it, the
// zone is the left 40% of the view, top to bottom, and the home is 150 pt in from the safe
// area's left edge and 170 pt up from its bottom -- what the overlay did before the stick was
// an entry here, and what a layout stored before then still gets.
//
// The zone and the home are one thing as far as the player is concerned: dragging the stick in
// the layout editor carries the zone with it (FNVLayoutStickZone, FNVLayoutStore.h), and the
// overlay and the editor both ask the same resolver, so the editor draws what a finger will do.
#define FNV_STICK_ZONE_FRACTION 0.40

static const FNVControl kFNVControls[] = {
    // --- the stick ----------------------------------------------------------------------------
    // First, so that in the editor it is the lowest layer and every button over it stays
    // pickable. `radius` is the radius the Movement stick radius setting starts at, and that
    // setting, not this number and not the global control size, is what the ring is drawn at
    // and what full speed is measured over; the stick's own size in the editor multiplies it.
    // ax/ay are points from the bottom-LEFT of the safe area, unscaled. It is in every mode:
    // the touch zone it replaces never looked at the mode, so the stick has always worked on
    // the main menu and in a conversation as well as in play, and the editor cannot hide it
    // (the table's `modes` include the frontend, which is what makes a control essential).
    { "stick",   "Stick",    FNVControlStick,        0,      62, 150, 170, 0, FNVModeAlways | FNVModeDialogue },

    // --- the primary action, everywhere -------------------------------------------------------
    // Right hand: attack with the weapon out, Interact with it away, Accept inside a menu.
    // Skyrim's own Menu Mode bindings make A the Accept key, so this is the same button
    // throughout. It is the frontend's Accept too: on the main menu the stick moves the
    // selection and this takes it, and during the intro videos it skips them. Journal and the
    // tab arrows have nothing to act on before a world is loaded, so those two are the only
    // things hidden there.
    { "primary", "Interact", FNVControlPrimary,      0,      58, 190, 150, 1, FNVModeAlways | FNVModeDialogue },

    // --- left hand, always out ------------------------------------------------------------------
    // LT is not "block": it is whatever is in the left hand. A shield or a two-hander blocks,
    // a spell casts, a one-hander swings. So the label follows the hand, and the button is up
    // the whole time rather than only with a weapon drawn -- a spell in the left hand is just
    // as useful with the right hand empty. It takes the slot the Draw button used to have,
    // which is the easiest reach after the primary.
    { "lhand",   "LHand",    FNVControlTriggerLeft,  0,      44, 326, 120, 1, FNVModePlay },

    // --- gameplay only ----------------------------------------------------------------------
    { "weapon",  "Draw",     FNVControlButton, 0x4000,       36, 438, 212, 0, FNVModePlay },
    { "jump",    "Jump",     FNVControlButton, 0x8000,       36, 190, 300, 0, FNVModePlay },
    { "sneak",   "Sneak",    FNVControlButton, 0x0040,       36, 326, 262, 0, FNVModePlay },
    { "pov",     "View",     FNVControlButton, 0x0080,       26, 356, 650, 0, FNVModePlay },

    // --- combat only --------------------------------------------------------------------------
    { "shout",   "Shout",    FNVControlButton, 0x0200,       36, 452,  80, 0, FNVModeDrawn },
    { "sprint",  "Sprint",   FNVControlButton, 0x0100,       30, 560,  80, 0, FNVModePlay, 0, 0, 1 },

    // --- menu only ----------------------------------------------------------------------------
    // L, R and X, in every menu. L and R used to be keyed to the journal alone -- the one menu
    // known to have top-level tabs -- on the argument that the Tween menu and the skill tree
    // have nothing for LT and RT to switch, and a button that does nothing is worse than no
    // button. They moved, and X joined them, because character creation cannot be finished
    // without them and the overlay cannot yet say that it is that menu which is open.
    //
    // What the race menu binds, read out of racesex_menu.gfx's ActionScript rather than
    // guessed. (Update.bsa's copy is the one that overrides the one in Skyrim - Interface.bsa,
    // as a later archive does; the two differ by an easter-egg handler on the root timeline
    // and nothing that touches a button.) LT and RT step the category strip along the top -- Race, Body, Head
    // and the rest -- as GAMEPAD_L2 and GAMEPAD_R2 in RaceSexPanels.handleInput, the same two
    // triggers as the journal's TabSwitch. X is Done: the bottom bar's one live button is an
    // instance called XButtonInstance, which the menu registers as DoneButton and which sends
    // ConfirmDone when clicked. The ActionScript never reads GAMEPAD_X, so whatever turns a
    // pad's X into that click is the engine's and is not in the file; that it does is
    // inferred, not seen. controlmap.txt says nothing about this menu: "Menu Mode" is Accept,
    // Cancel, the d-pad and the left stick, and 0x4000 is Ready Weapon in play, XButton under
    // "Item menus" and "Journal", and Local Map in the map -- no context for a menu with its
    // own tabs and its own Done, which is why this table had neither.
    //
    // Why every menu and not just that one. Nothing the overlay reads is known to tell the
    // race menu from another: the menu counter says a menu is open, the journal bit that it
    // is the journal, the dialogue byte that someone is talking, and none has been shown to
    // move for character creation. A flag that does needs a .data address found by diffing
    // states on the device. The narrower gate that suggests itself, "only while no world is
    // loaded", is wrong about this menu in principle: it opens in the world, over the opening
    // scene (TriggerRaceMenuScript in Skyrim - Misc.bsa is an object in that cell with an
    // OnLoad that reaches Game.ShowRaceMenu, read off its string table, not decompiled), so
    // the overlay should read it as a menu, not as the frontend. "Should": the world flag has
    // only ever been watched rising for a save load, not a new game, and that is the first
    // thing to look at in the log. A blocker that stops anyone starting a new game is a
    // stronger argument than a dead button, and that is the trade made here.
    //
    // The cost, named. L and R do nothing in the Tween menu and the skill tree. X is bound by
    // other menus too and does their X there -- on the console, Drop in an inventory and Delete
    // on the save list behind a confirmation (from how the console plays, not checked in these
    // files). So X sits where Draw does in play, away from Accept, and none of the three is in
    // the frontend or a conversation, where nothing wants them. The editor's Menus layout can
    // hide any of them. To narrow this again: a probe that reads the race menu's own flag, and
    // these `modes` going back to FNVModeJournal plus the bit that probe sets; onTick already
    // computes the journal's.
    //
    // Placement. Menus switch their top-level tabs with LT and RT, and a menu header draws
    // those two glyphs itself at the far ends of the tab row, so each button sits just outside
    // its own glyph and the pair reads as one control. The fractions are of the game's
    // picture, not of the view -- the picture is letterboxed inside the view when the two
    // differ in shape -- and they were measured off a journal capture: the glyphs land at
    // 15.4% and 85.1% across and 9.4% down. The race menu draws the same pair. Worked out from
    // its movie (a 1280x720 stage; the strip is centred on 640 at y=66, the two hints sit -428
    // and +454 from that, and 26 px of art is drawn to the left of each) they land at about
    // 15.6% and 84.5% across and 9.3% down: the same marks to within a point, so the same
    // fractions serve both. That is arithmetic on the movie, not a capture of the race menu;
    // the right-hand glyph is 0.6% inboard of the journal's, which only puts that button a
    // little farther from it. They say L and R rather than arrows, to match the glyphs they
    // stand next to. X is not tied to the race menu's own X glyph: that sits in the
    // bottom-left corner, under the resting left thumb. The left stick already drives list
    // and sub-tab navigation, so there is no d-pad: it would only duplicate the stick.
    { "tabl",    "L",        FNVControlTriggerLeft,  0,      28, 0, 0, 0, FNVModeMenu, 0.106f, 0.094f },
    { "tabr",    "R",        FNVControlTriggerRight, 0,      28, 0, 0, 0, FNVModeMenu, 0.899f, 0.094f },
    { "xbutton", "X",        FNVControlButton, 0x4000,       36, 438, 212, 0, FNVModeMenu },

    // --- both: open a menu, and close it again ------------------------------------------------
    // Journal is Start, which both opens and closes the journal; it needs a loaded game, so it
    // is hidden on the main menu. Menu is B: Skyrim's Tween menu in play, its Cancel key inside
    // a menu, and the way back out of the main menu's own sub-screens -- Load, Credits, the
    // quit confirmation -- so it has to be there in the frontend too, reading "Back".
    { "journal", "Journal",  FNVControlButton, 0x0010,       30, 180, 650, 0, FNVModeInGame },
    { "stats",   "Menu",     FNVControlButton, 0x2000,       30, 268, 650, 0, FNVModeAlways | FNVModeDialogue },
    // Separate Activate while the primary action is a right-hand trigger.
    { "interact", "Use",     FNVControlButton, 0x1000,       30,  80, 220, 0, FNVModeDrawn },
    { "favorites", "Fav",    FNVControlButton, 0x0001,       25, 440, 650, 0, FNVModePlay },
};
#define kFNVControlCount (sizeof(kFNVControls) / sizeof(kFNVControls[0]))
