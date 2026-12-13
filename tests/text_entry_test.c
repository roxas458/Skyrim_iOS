// Two things, both about the system keyboard for a text field.
//
//   * fnv_text_input_wanted() (host/input.c) against a fake guest image: the counter is read through
//     the InputManager pointer, and anything that is not that object reads as unreadable.
//   * ios/FNVTextEntry.h, the rule that turns the readings into raising and lowering the keyboard,
//     replayed against the readings the Mac build produced and against the cases it must not break.
//
// The recorded run is the [probe] lines of the Mac build driven by scripts/capture/racename.script
// (FNV_MENU_PROBE=0x01b38048, the dword whose low byte is the counter; the log is not kept, the
// script is): load the newest save, open the console, run showracemenu, press Done, answer
// "Finish and name your character?", type a name, press Enter. A tick is a frame:
// the overlay's display link and the guest's presents both run at 60 Hz, and a reading that holds for
// FNV_TEXT_ENTRY_HOLD of either is the same reading for as many of the other.
//
//   frame     counter   what the screen was doing
//   1         0         main menu
//   2662      1         the console opened (depth 0 -> 1)
//   2800      0         the console closed
//   3258      0         the race menu's own confirmation box (depth 2): still no field
//   3399      1         the confirmation answered: the name box is open, "Aria" is typed into it
//   3691      0         Enter: the name is accepted, ChangeName takes the count back off
//   3754      0         the race menu closes, the game is back in play
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "input.h"
#include "FNVTextEntry.h"

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

// ---- the host side -------------------------------------------------------------------------
// input.c reads the guest through these and drives the overlay's virtual pad through the others.
uint8_t *MEM;
uint32_t host_image_base;
void fnv_pad_button(uint16_t mask, int down) { (void)mask; (void)down; }
void fnv_pad_trigger(int right, int down) { (void)right; (void)down; }
void fnv_pad_look(float x, float y) { (void)x; (void)y; }
void fnv_move(float right, float forward) { (void)right; (void)forward; }
void gheap_report(void) {}    // input_script_tick calls it when the heap module is linked in

#define IMAGE_BASE 0x400000u
#define IMAGE_SIZE 0x01d90000u           // what the executable's header says, about (.reloc ends at 0x1d87ec2)
#define MGR_PTR    0x012e7458u           // the global that points at the InputManager
#define MGR        0x01b37fb0u           // where it pointed in the run
#define COUNTER    (MGR + 0x98u)         // 0x01b38048, the byte the probe watched

static void put32(uint32_t at, uint32_t v) { memcpy(MEM + at, &v, 4); }

static void fake_image(void) {
    MEM = calloc(1, IMAGE_BASE + IMAGE_SIZE);
    host_image_base = IMAGE_BASE;
    put32(IMAGE_BASE + 0x3c, 0x80);                         // e_lfanew
    put32(IMAGE_BASE + 0x80 + 24 + 56, IMAGE_SIZE);         // OptionalHeader.SizeOfImage
    put32(MGR_PTR, MGR);
}

static void check_unpublished(void) {
    CHECK(fnv_menu_depth() == -1 && fnv_world_loaded() == -1 && fnv_journal_open() == -1 &&
          fnv_dialogue_open() == -1 && fnv_weapon_drawn() == -1 && fnv_text_input_wanted() == -1,
          "overlay read an invalid or unpublished image");
}

static void host_bounds(void) {
    // The mapping already exists, but the loader may still fail and unmap it.
    check_unpublished();
    input_publish_image(IMAGE_BASE, UINT32_MAX);
    check_unpublished();
    input_publish_image(IMAGE_BASE, 4096);
    check_unpublished();
    const uint32_t menu = 0x01b3e428u;
    put32(menu, 3);
    input_publish_image(IMAGE_BASE, menu - IMAGE_BASE + 3);
    CHECK(fnv_menu_depth() == -1, "read partial menu dword");
    input_publish_image(IMAGE_BASE, menu - IMAGE_BASE + 4);
    CHECK(fnv_menu_depth() == 3, "dword ending at image boundary was rejected");
    input_publish_image(IMAGE_BASE, IMAGE_SIZE);
    // In-memory headers may change after validation. The overlay must
    // never chase e_lfanew while following a text field.
    put32(IMAGE_BASE + 0x3c, UINT32_MAX);
    CHECK(fnv_text_input_wanted() == 0, "guest header mutation invalidated loader bounds");
    put32(IMAGE_BASE + 0x3c, 0x80);
}

static void host_reads(int use_override) {
    if (use_override) {
        // FNV_TEXT_FLAG names the byte itself; the manager pointer is not consulted at all.
        put32(MGR_PTR, 0);
        MEM[0x01234567] = 0;
        CHECK(fnv_text_input_wanted() == 0, "override, byte 0, gave %d", fnv_text_input_wanted());
        MEM[0x01234567] = 1;
        CHECK(fnv_text_input_wanted() == 1, "override, byte 1, gave %d", fnv_text_input_wanted());
        return;
    }
    MEM[COUNTER] = 0;
    CHECK(fnv_text_input_wanted() == 0, "counter 0 gave %d, expected 0", fnv_text_input_wanted());
    MEM[COUNTER] = 1;
    CHECK(fnv_text_input_wanted() == 1, "counter 1 gave %d, expected 1", fnv_text_input_wanted());
    // The console open over the name box: two fields, still one answer.
    MEM[COUNTER] = 2;
    CHECK(fnv_text_input_wanted() == 1, "counter 2 gave %d, expected 1", fnv_text_input_wanted());
    // The three bytes after it belong to other flags and must not leak in: the dword read 256 on
    // the main menu, with 0x99 set and the counter clear.
    MEM[COUNTER] = 0; MEM[COUNTER + 1] = 1; MEM[COUNTER + 2] = 0xff; MEM[COUNTER + 3] = 0xff;
    CHECK(fnv_text_input_wanted() == 0, "neighbouring flag bytes changed the reading to %d", fnv_text_input_wanted());
    MEM[COUNTER + 1] = MEM[COUNTER + 2] = MEM[COUNTER + 3] = 0;
    // A count no stack of text fields makes is not a count.
    MEM[COUNTER] = 17;
    CHECK(fnv_text_input_wanted() == -1, "counter 17 gave %d, expected unreadable", fnv_text_input_wanted());
    MEM[COUNTER] = 0xff;
    CHECK(fnv_text_input_wanted() == -1, "counter 255 gave %d, expected unreadable", fnv_text_input_wanted());
    MEM[COUNTER] = 1;
    // The pointer not set yet (the guest has not got that far), or pointing out of the image: this is
    // not the InputManager, so nothing about it is read -- including a byte that happens to be 1.
    put32(MGR_PTR, 0);
    CHECK(fnv_text_input_wanted() == -1, "no manager yet gave %d, expected unreadable", fnv_text_input_wanted());
    put32(MGR_PTR, 0x00010000u);
    CHECK(fnv_text_input_wanted() == -1, "manager below the image gave %d, expected unreadable", fnv_text_input_wanted());
    put32(MGR_PTR, IMAGE_BASE + IMAGE_SIZE - 0x10u);
    CHECK(fnv_text_input_wanted() == -1, "counter past the end of the image gave %d, expected unreadable", fnv_text_input_wanted());
    put32(MGR_PTR, 0x70000000u);
    CHECK(fnv_text_input_wanted() == -1, "manager out in the heap gave %d, expected unreadable", fnv_text_input_wanted());
    put32(MGR_PTR, MGR);
    CHECK(fnv_text_input_wanted() == 1, "pointer restored gave %d, expected 1", fnv_text_input_wanted());
    // No guest at all, as before the host has mapped one.
    uint8_t *saved = MEM; MEM = NULL;
    CHECK(fnv_text_input_wanted() == -1, "no guest gave %d, expected unreadable", fnv_text_input_wanted());
    MEM = saved;
    uint32_t base = host_image_base; host_image_base = 0;
    input_publish_image(host_image_base, IMAGE_SIZE);
    CHECK(fnv_text_input_wanted() == -1, "no image base gave %d, expected unreadable", fnv_text_input_wanted());
    host_image_base = base;
    input_publish_image(host_image_base, IMAGE_SIZE);
}

// ---- the rule ------------------------------------------------------------------------------
typedef struct { int frame, counter; } Row;
static const Row race1[] = { {1, 0}, {2662, 1}, {2800, 0}, {3258, 0}, {3399, 1}, {3691, 0}, {3754, 0} };

typedef struct { int raised, lowered, first_raise, first_lower, up; } Tally;

// One tick of the view: read, step, and do what the step says to the keyboard, which is what
// -followTextField does. `up` is the view's isFirstResponder.
static FNVTextAction tick(FNVTextEntry *s, int reading, int *up, Tally *t, int frame) {
    FNVTextAction a = fnv_text_entry_step(s, reading, *up);
    if (a == FNVTextRaise) { *up = 1; if (!t->raised++) t->first_raise = frame; }
    if (a == FNVTextLower) { *up = 0; if (!t->lowered++) t->first_lower = frame; }
    return a;
}

static void recorded(void) {
    FNVTextEntry s; memset(&s, 0, sizeof s);
    int up = 0, r = 0;
    int raises[4] = {0}, lowers[4] = {0}, nr = 0, nl = 0, up_with_no_field = 0;
    for (int f = 1; f <= 3800; f++) {
        while (r + 1 < (int)(sizeof race1 / sizeof *race1) && race1[r + 1].frame <= f) r++;
        FNVTextAction a = fnv_text_entry_step(&s, race1[r].counter, up);
        if (a == FNVTextRaise) { up = 1; if (nr < 4) raises[nr] = f; nr++; }
        if (a == FNVTextLower) { up = 0; if (nl < 4) lowers[nl] = f; nl++; }
        // The keyboard is never up in play: not before the console, not between the two fields,
        // not after the name is accepted. The only ticks it may be up with the counter at 0 are
        // the hold's own, just after a field closes.
        int lag = FNV_TEXT_ENTRY_HOLD - 1;
        int in_console = f >= 2662 && f < 2800 + lag, in_name = f >= 3399 && f < 3691 + lag;
        if (up && !in_console && !in_name) up_with_no_field++;
    }
    CHECK(nr == 2 && nl == 2, "recorded run: %d raises and %d lowers, expected 2 and 2", nr, nl);
    // The reading has to hold for HOLD ticks, so the keyboard follows the third tick of it.
    CHECK(raises[0] == 2662 + FNV_TEXT_ENTRY_HOLD - 1, "console: raised at %d, expected %d", raises[0], 2662 + FNV_TEXT_ENTRY_HOLD - 1);
    CHECK(lowers[0] == 2800 + FNV_TEXT_ENTRY_HOLD - 1, "console: lowered at %d, expected %d", lowers[0], 2800 + FNV_TEXT_ENTRY_HOLD - 1);
    CHECK(raises[1] == 3399 + FNV_TEXT_ENTRY_HOLD - 1, "name box: raised at %d, expected %d", raises[1], 3399 + FNV_TEXT_ENTRY_HOLD - 1);
    CHECK(lowers[1] == 3691 + FNV_TEXT_ENTRY_HOLD - 1, "name box: lowered at %d, expected %d", lowers[1], 3691 + FNV_TEXT_ENTRY_HOLD - 1);
    CHECK(!up, "recorded run: the keyboard was left up in play");
    CHECK(!up_with_no_field, "recorded run: the keyboard was up on %d frames with no field open", up_with_no_field);

    // The same run with the keyboard already up when the first field opens -- the view held focus
    // before the rule did anything, which the rule is told as a fact and has no business arguing
    // with -- and up again before the second, after the first one's close had taken it down. The
    // fields' own edges must not fight that: no second raise over a keyboard that is already up,
    // and a lower when each field closes, which is what "goes away when the field does" means.
    // Between the fields, with no field open and the reading steady at 0, it is left alone.
    memset(&s, 0, sizeof s);
    up = 1; r = 0; nr = nl = 0;
    for (int f = 1; f <= 3800; f++) {
        while (r + 1 < (int)(sizeof race1 / sizeof *race1) && race1[r + 1].frame <= f) r++;
        FNVTextAction a = fnv_text_entry_step(&s, race1[r].counter, up);
        if (a == FNVTextRaise) { up = 1; nr++; }
        if (a == FNVTextLower) { up = 0; nl++; }
        if (f == 2700 || f == 3500) CHECK(up, "already up: keyboard gone at frame %d, inside a field", f);
        if (f == 2900) { CHECK(!up, "already up: kept the keyboard past the console closing"); up = 1; }  // focus given back, no field open
        if (f == 3300) CHECK(up, "already up: taken down at frame 3300 with no field open and nothing changed");
    }
    CHECK(nr == 0, "already up: %d automatic raises over a keyboard that was already up", nr);
    CHECK(nl == 2, "already up: %d lowers, expected 2 (one when each field closed)", nl);
}

static void must_not_appear(void) {
    FNVTextEntry s; Tally t; int up;

    // A one- or two-tick blip of the counter, in play: not a field, and the keyboard over a fight
    // is worse than no keyboard.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 0;
    for (int f = 0; f < 600; f++) {
        int reading = (f == 100) || (f == 200 || f == 201) ? 1 : 0;
        tick(&s, reading, &up, &t, f);
    }
    CHECK(t.raised == 0 && !up, "a blip of %d ticks or fewer raised the keyboard", FNV_TEXT_ENTRY_HOLD - 1);

    // Flicker, 1 0 1 0 ...: never holds.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 0;
    for (int f = 0; f < 600; f++) tick(&s, f & 1, &up, &t, f);
    CHECK(t.raised == 0, "a flickering counter raised the keyboard %d times", t.raised);

    // Unreadable, for as long as you like: nothing happens, and a keyboard that is up stays up.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 1;
    for (int f = 0; f < 600; f++) tick(&s, -1, &up, &t, f);
    CHECK(t.raised == 0 && t.lowered == 0 && up, "an unreadable counter moved the keyboard");

    // A field open while the reading drops out for a few ticks must still raise it: -1 neither
    // counts towards the hold nor restarts it.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 0;
    int seq[] = {1, 1, -1, -1, 1};
    int n_at = -1;
    for (int i = 0; i < 5; i++) if (tick(&s, seq[i], &up, &t, i) == FNVTextRaise) n_at = i;
    CHECK(n_at == 4, "1 1 -1 -1 1 raised at index %d, expected 4", n_at);
}

// The rule acts on edges of what the game reports and never on the keyboard's state alone, so it
// does not fight anyone else who has a say in where the keyboard is. There are two such, and one
// of them is real: the player's own dismiss key while a field is still open, and whatever leaves
// the view with focus when no field is open (nothing in the app does today; iPadOS has its own
// focus handling, and a rule that took a keyboard down on level would be one more thing to be
// wrong about it). A keyboard dismissed by hand must not be put straight back, and one that is up
// with no field open is left alone.
static void acts_on_edges_not_levels(void) {
    FNVTextEntry s; Tally t; int up;

    // The player puts the keyboard away with its own key while the field is still open. It must
    // stay away: following the level would put it straight back, within three ticks, every time,
    // and a keyboard that cannot be dismissed is worse than one that is asked for by the next field.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 0;
    for (int f = 0; f < 50; f++) tick(&s, 1, &up, &t, f);
    CHECK(t.raised == 1 && up, "field open: %d raises, up %d", t.raised, up);
    up = 0;                                           // dismissed by hand
    for (int f = 50; f < 3000; f++) tick(&s, 1, &up, &t, f);
    CHECK(t.raised == 1 && !up, "a dismissed keyboard came back over the open field (%d raises)", t.raised);
    for (int f = 3000; f < 3050; f++) tick(&s, 0, &up, &t, f);   // the field closes; nothing is up to put away
    CHECK(t.lowered == 0 && !up, "closing the field with the keyboard already away lowered it");
    for (int f = 3050; f < 3100; f++) tick(&s, 1, &up, &t, f);   // and the next one raises it again
    CHECK(t.raised == 2 && up, "the next field did not raise the keyboard (%d raises)", t.raised);

    // The signal is stuck at 1 (a counter that leaked): one raise, the player puts it away with
    // its own key, and it does not come back for as long as the leak lasts.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 0;
    for (int f = 0; f < 10; f++) tick(&s, 1, &up, &t, f);
    up = 0;
    for (int f = 10; f < 100000; f++) tick(&s, 1, &up, &t, f);
    CHECK(t.raised == 1 && !up, "a counter stuck at 1 raised the keyboard %d times", t.raised);

    // The signal is stuck at 0 (the pointer is wrong for this build, or a field the game does not
    // count) and the keyboard is up anyway, because something other than the rule gave the view
    // focus: with no edge to act on, nothing takes it down, for as long as you like.
    memset(&s, 0, sizeof s); memset(&t, 0, sizeof t); up = 0;
    for (int f = 0; f < 100; f++) tick(&s, 0, &up, &t, f);
    up = 1;
    for (int f = 100; f < 100000; f++) tick(&s, 0, &up, &t, f);
    CHECK(t.lowered == 0 && up, "a counter stuck at 0 took down a keyboard the rule had not raised");
}

static void raise_that_failed(void) {
    // The view could not take focus (hidden, with the controls set to Never): the keyboard did not
    // come up for a field that is still open, so the rule must ask again rather than believe it did.
    FNVTextEntry s; memset(&s, 0, sizeof s);
    int up = 0, asked = 0;
    for (int f = 0; f < 30; f++) {
        if (fnv_text_entry_step(&s, 1, up) == FNVTextRaise) { asked++; fnv_text_entry_raise_failed(&s); }
    }
    CHECK(asked >= 5, "a raise that failed was asked for %d times in 30 ticks, expected it to retry", asked);
    // ... and when the view can take it, it stops asking.
    int more = 0;
    for (int f = 30; f < 60; f++) {
        if (fnv_text_entry_step(&s, 1, up) == FNVTextRaise) { up = 1; more++; }
    }
    CHECK(more == 1, "after the view took focus it was asked %d more times, expected once", more);
    // A field that has closed since is not raised for.
    memset(&s, 0, sizeof s);
    for (int f = 0; f < 3; f++) if (fnv_text_entry_step(&s, 1, 0) == FNVTextRaise) fnv_text_entry_raise_failed(&s);
    int raised_after_close = 0;
    for (int f = 0; f < 60; f++) if (fnv_text_entry_step(&s, 0, 0) == FNVTextRaise) raised_after_close++;
    CHECK(raised_after_close == 0, "a closed field was raised for after a failed raise");
}

int main(int argc, char **argv) {
    fake_image();
    for (unsigned ch = 32; ch <= 126; ++ch) {
        int shift;
        int dik = input_char_to_dik(ch, &shift);
        CHECK(dik > 0 && input_vk_to_char(input_map_vk(dik, 1), shift) == (int)ch,
              "keyboard mapping lost ASCII %u", ch);
    }
    int shift;
    CHECK(input_char_to_dik(8, &shift) == 14 && !shift && input_char_to_dik(10, &shift) == 28 &&
          !input_char_to_dik(0x2026, &shift), "control characters and unsupported text");

    if (argc > 1 && !strcmp(argv[1], "override")) {
        input_publish_image(host_image_base, IMAGE_SIZE);
        host_reads(1);
    } else {
        host_bounds();
        host_reads(0);
        recorded();
        must_not_appear();
        acts_on_edges_not_levels();
        raise_that_failed();
    }
    free(MEM);
    if (failures) { printf("%d failure(s)\n", failures); return 1; }
    printf("PASS: text field counter read from the guest, keyboard follows its edges (%s)\n",
           argc > 1 ? argv[1] : "default");
    return 0;
}
