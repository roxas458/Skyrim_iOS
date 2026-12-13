#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <time.h>
#include "input.h"
#include "world_state.h"
#include "load_screen.h"
#include <stdint.h>

extern uint8_t *MEM;
// Capture the loader's verified bounds, not mutable header fields. Until the
// release store, readers must not touch MEM: the host may still reject it.
static uint64_t image_bounds;
void input_publish_image(uint32_t base, uint32_t size) {
    uint64_t bounds = ((uint64_t)base << 32) | size;
    if (!base || !size || (uint64_t)base + size > 0x40000000ull) bounds = 0;
    __atomic_store_n(&image_bounds, bounds, __ATOMIC_RELEASE);
}

typedef struct { const uint8_t *bytes; uint32_t base, size; } InputImage;
static InputImage current_image(void) {
    uint64_t bounds = __atomic_load_n(&image_bounds, __ATOMIC_ACQUIRE);
    if (!bounds || !MEM) return (InputImage){0};
    uint32_t base = (uint32_t)(bounds >> 32);
    return (InputImage){ MEM + base, base, (uint32_t)bounds };
}
static const uint8_t *image_bytes(InputImage image, uint32_t offset, uint32_t count) {
    if (!image.bytes || offset > image.size || count > image.size - offset) return NULL;
    return image.bytes + offset;
}
static int read_flag(uint32_t va, void *result, uint32_t count) {
    if (va < 0x400000u) return 0;
    const uint8_t *src = image_bytes(current_image(), va - 0x400000u, count);
    if (!src) return 0;
    memcpy(result, src, count);
    return 1;
}

// --- debug: snapshot the guest's .data section -------------------------------------------------
// Reads the loaded PE's section table to find .data rather than hard-coding it.
static void guest_data_dump(int tag) {
    InputImage image = current_image();
    const uint8_t *img = image_bytes(image, 0, 64);
    if (!img) return;
    uint32_t pe; memcpy(&pe, img + 0x3c, 4);
    if (!image_bytes(image, pe, 24)) return;
    uint16_t nsec, optsz;
    memcpy(&nsec, img + pe + 6, 2);
    memcpy(&optsz, img + pe + 20, 2);
    const uint8_t *sec = image_bytes(image, pe + 24 + optsz, 40u * nsec);
    if (!sec) return;
    for (int i = 0; i < nsec; i++, sec += 40) {
        if (memcmp(sec, ".data", 5) != 0) continue;
        uint32_t vsz, rva;
        memcpy(&vsz, sec + 8, 4);
        memcpy(&rva, sec + 12, 4);
        const uint8_t *data = image_bytes(image, rva, vsz);
        if (!data) return;
        const char *dir = getenv("FNV_DUMP_DIR");
        char path[1024];
        snprintf(path, sizeof path, "%s/mem_%d.bin", dir && *dir ? dir : ".", tag);
        FILE *f = fopen(path, "wb");
        if (!f) { fprintf(stderr, "[memdump] cannot write %s\n", path); return; }
        size_t written = fwrite(data, 1, vsz, f);
        if (fclose(f) != 0 || written != vsz) {
            fprintf(stderr, "[memdump] incomplete write to %s\n", path);
            return;
        }
        fprintf(stderr, "[memdump] %s base=%#x rva=%#x size=%u\n", path, image.base, rva, vsz);
        return;
    }
    fprintf(stderr, "[memdump] no .data section found\n");
}

extern void fnv_pad_button(uint16_t mask, int down);
extern void fnv_pad_trigger(int right, int down);
extern void fnv_pad_look(float x, float y);
extern void fnv_move(float right, float forward);

static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
static uint8_t keys[256];
static int32_t mdx, mdy, mdz;
static uint8_t mbtn[8];
#define QN 1024
typedef struct { uint32_t ofs, data; } Ev;
static Ev q[2][QN];
static int qh[2], qt[2];

static void push(int dev, uint32_t ofs, uint32_t data) {
    int n = (qt[dev] + 1) % QN;
    if (n == qh[dev]) qh[dev] = (qh[dev] + 1) % QN;       // drop oldest on overflow
    q[dev][qt[dev]] = (Ev){ofs, data};
    qt[dev] = n;
}

// DIK scancode -> Windows virtual key + unshifted character (0 = none), for WM_KEYDOWN / WM_CHAR
static const struct { uint8_t vk; char ch; } dikmap[256] = {
    [0x01] = {0x1B, 27}, [0x0E] = {0x08, 8}, [0x0F] = {0x09, 9}, [0x1C] = {0x0D, 13}, [0x39] = {0x20, ' '},
    [0x29] = {0xC0, '`'}, [0x0C] = {0xBD, '-'}, [0x0D] = {0xBB, '='}, [0x1A] = {0xDB, '['}, [0x1B] = {0xDD, ']'},
    [0x27] = {0xBA, ';'}, [0x28] = {0xDE, '\''}, [0x2B] = {0xDC, '\\'}, [0x33] = {0xBC, ','}, [0x34] = {0xBE, '.'}, [0x35] = {0xBF, '/'},
    [0x02] = {'1', '1'}, [0x03] = {'2', '2'}, [0x04] = {'3', '3'}, [0x05] = {'4', '4'}, [0x06] = {'5', '5'},
    [0x07] = {'6', '6'}, [0x08] = {'7', '7'}, [0x09] = {'8', '8'}, [0x0A] = {'9', '9'}, [0x0B] = {'0', '0'},
    [0x10] = {'Q', 'q'}, [0x11] = {'W', 'w'}, [0x12] = {'E', 'e'}, [0x13] = {'R', 'r'}, [0x14] = {'T', 't'}, [0x15] = {'Y', 'y'},
    [0x16] = {'U', 'u'}, [0x17] = {'I', 'i'}, [0x18] = {'O', 'o'}, [0x19] = {'P', 'p'}, [0x1E] = {'A', 'a'}, [0x1F] = {'S', 's'},
    [0x20] = {'D', 'd'}, [0x21] = {'F', 'f'}, [0x22] = {'G', 'g'}, [0x23] = {'H', 'h'}, [0x24] = {'J', 'j'}, [0x25] = {'K', 'k'},
    [0x26] = {'L', 'l'}, [0x2C] = {'Z', 'z'}, [0x2D] = {'X', 'x'}, [0x2E] = {'C', 'c'}, [0x2F] = {'V', 'v'}, [0x30] = {'B', 'b'},
    [0x31] = {'N', 'n'}, [0x32] = {'M', 'm'}, [0x2A] = {0x10, 0}, [0x36] = {0x10, 0}, [0x1D] = {0x11, 0}, [0x38] = {0x12, 0},
    [0xC8] = {0x26, 0}, [0xD0] = {0x28, 0}, [0xCB] = {0x25, 0}, [0xCD] = {0x27, 0}, [0x3B] = {0x70, 0}, [0x3C] = {0x71, 0},
    [0x3D] = {0x72, 0}, [0x3E] = {0x73, 0}, [0x3F] = {0x74, 0}, [0x40] = {0x75, 0}, [0x41] = {0x76, 0}, [0x42] = {0x77, 0},
    [0x43] = {0x78, 0}, [0x44] = {0x79, 0}, [0x57] = {0x7A, 0}, [0x58] = {0x7B, 0}, [0xD3] = {0x2E, 0}, [0xC7] = {0x24, 0},
    [0xCF] = {0x23, 0}, [0xC9] = {0x21, 0}, [0xD1] = {0x22, 0}, [0x9C] = {0x0D, 13}, [0x3A] = {0x14, 0},
};
// Use the same US keyboard layout for UIKit -> DIK, ToUnicode and WM_CHAR.
static unsigned char key_character(int dik, int shift) {
    unsigned char ch = (unsigned char)dikmap[dik].ch;
    if (!shift || !ch) return ch;
    if (ch >= 'a' && ch <= 'z') return (unsigned char)(ch - 'a' + 'A');
    static const char plain[] = "1234567890-=[]\\;'`,./";
    static const char upper[] = "!@#$%^&*()_+{}|:\"~<>?";
    _Static_assert(sizeof plain == sizeof upper, "keyboard layout");
    const char *p = strchr(plain, ch);
    return p ? (unsigned char)upper[p - plain] : ch;
}

int input_char_to_dik(unsigned ch, int *shift) {
    *shift = 0;
    if (ch == '\n') ch = '\r';
    if (!ch || ch > 127 || ch == 27) return 0;
    for (int dik = 1; dik < 256; dik++) {
        if (!dikmap[dik].ch) continue;
        if (key_character(dik, 0) == ch) return dik;
        if (key_character(dik, 1) == ch) { *shift = 1; return dik; }
    }
    return 0;
}

void host_post_message(uint32_t msg, uint32_t wp, uint32_t lp) __attribute__((weak));
void host_post_message(uint32_t msg, uint32_t wp, uint32_t lp) { (void)msg; (void)wp; (void)lp; }
void input_key(int dik, int down) {
    if (dik <= 0 || dik > 255) return;
    pthread_mutex_lock(&lk);
    int changed = (keys[dik] != 0) != (down != 0);
    if (changed) { keys[dik] = down ? 0x80 : 0; push(0, (uint32_t)dik, down ? 0x80 : 0); }
    int shift = keys[0x2A] || keys[0x36];
    pthread_mutex_unlock(&lk);
    if (!changed || !dikmap[dik].vk) return;
    uint32_t lp = 1u | ((uint32_t)(dik & 0x7F) << 16) | (dik & 0x80 ? 1u << 24 : 0) | (down ? 0 : 0xC0000000u);
    host_post_message(down ? 0x0100 : 0x0101, dikmap[dik].vk, lp);              // WM_KEYDOWN / WM_KEYUP
    unsigned char ch = key_character(dik, shift);
    if (down && ch) host_post_message(0x0102, ch, lp);                              // WM_CHAR
}
void input_mouse_move(int dx, int dy) {
    pthread_mutex_lock(&lk);
    mdx += dx; mdy += dy;
    if (dx) push(1, 0, (uint32_t)dx);
    if (dy) push(1, 4, (uint32_t)dy);
    pthread_mutex_unlock(&lk);
}
void input_mouse_wheel(int dz) { pthread_mutex_lock(&lk); mdz += dz; push(1, 8, (uint32_t)dz); pthread_mutex_unlock(&lk); }
void input_mouse_button(int b, int down) {
    if (b < 0 || b > 7) return;
    pthread_mutex_lock(&lk);
    mbtn[b] = down ? 0x80 : 0; push(1, 12 + (uint32_t)b, down ? 0x80 : 0);
    pthread_mutex_unlock(&lk);
}

void input_keyboard_state(uint8_t out[256]) { pthread_mutex_lock(&lk); memcpy(out, keys, 256); pthread_mutex_unlock(&lk); }
uint32_t input_map_vk(uint32_t code, uint32_t map_type) {
    if (map_type == 0) { // MAPVK_VK_TO_VSC
        for (int dik = 1; dik < 256; dik++) if (dikmap[dik].vk == code) return (uint32_t)dik;
        return 0;
    }
    if (map_type == 1 || map_type == 3) { // MAPVK_VSC_TO_VK / EX
        return code < 256 ? dikmap[code].vk : 0;
    }
    if (map_type == 2) { // MAPVK_VK_TO_CHAR
        for (int dik = 1; dik < 256; dik++) if (dikmap[dik].vk == code && dikmap[dik].ch) {
            unsigned char c = (unsigned char)dikmap[dik].ch;
            return (c >= 'a' && c <= 'z') ? (uint32_t)(c - 32) : c;
        }
        return 0;
    }
    return 0;
}
int input_vk_down(int vk) {
    pthread_mutex_lock(&lk);
    int down = 0;
    for (int dik = 1; dik < 256; dik++) if (dikmap[dik].vk == vk && keys[dik]) { down = 1; break; }
    pthread_mutex_unlock(&lk);
    return down;
}
int input_vk_to_char(int vk, int shift) {
    for (int dik = 1; dik < 256; dik++) if (dikmap[dik].vk == vk && dikmap[dik].ch) {
        return key_character(dik, shift);
    }
    return 0;
}
void input_mouse_state(int32_t *dx, int32_t *dy, int32_t *dz, uint8_t b[8]) {
    pthread_mutex_lock(&lk);
    *dx = mdx; *dy = mdy; *dz = mdz;
    mdx = mdy = mdz = 0;
    memcpy(b, mbtn, 8);
    pthread_mutex_unlock(&lk);
}
int input_pending(int dev) { pthread_mutex_lock(&lk); int n = (qt[dev] - qh[dev] + QN) % QN; pthread_mutex_unlock(&lk); return n; }

int input_pop_event(int dev, uint32_t *ofs, uint32_t *data, int peek_index) {
    pthread_mutex_lock(&lk);
    int n = (qt[dev] - qh[dev] + QN) % QN, ok = 0;
    if (peek_index >= 0) { if (peek_index < n) { Ev e = q[dev][(qh[dev] + peek_index) % QN]; *ofs = e.ofs; *data = e.data; ok = 1; } }
    else if (n) { Ev e = q[dev][qh[dev]]; qh[dev] = (qh[dev] + 1) % QN; *ofs = e.ofs; *data = e.data; ok = 1; }
    pthread_mutex_unlock(&lk);
    return ok;
}

// ---- input script ------------------------------------------------------------------------------------
// One event per line, applied when the presented-frame counter reaches <frame>:
//   <frame> key <dik> down|up          e.g. 300 key 28 down   (28 = Enter)
//   <frame> tap <dik>                  press now, release 3 frames later
//   <frame> hold <dik> <frames>        press now, release after <frames>
//   <frame> mouse <dx> <dy>            relative motion -- NOT the camera: Skyrim ignores the
//                                      mouse entirely while bGamepadEnable is set, which it is
//                                      here. Use look.
//   <frame> look <x> <y>               right stick, as a percentage of full deflection
//                                      (-100..100); it stays deflected until set back to 0 0
//   <frame> move <right> <forward>     left stick, same units
//   <frame> button <n> down|up
//   <frame> click <n>
//   <frame> quit
//   <frame> dump                     save this frame's backbuffer (frame_<n>.png)
//   <frame> waitdraws <n> [<stable>]  from <frame> on, pause the script until a frame has exactly n
//                                     draws for <stable> consecutive frames (default 30); later
//                                     frame numbers are then counted from that moment
//   <frame> waitsteady <frames> [<min_draws>]
//                                     pause until the draw count stays unchanged for <frames>
//                                     consecutive frames and is at least <min_draws> (default 0);
//                                     use this to sync to a static menu regardless of its count
typedef struct { uint64_t frame; char cmd[16]; int a, b; } Step;
static Step *steps; static int nsteps, cursor;
static int64_t shift;
static volatile int dump_req;
int input_take_dump_request(void) { int r = dump_req; dump_req = 0; return r; }               // added to step frames once a waitdraws has been satisfied
static uint64_t last_draws, stable_run, steady_draws, steady_run;
static int draws_fed;      // a frame has been presented, so last_draws means something (the overlay's thread reads both)
static uint64_t frames_presented;   // and how many have been: fnv_load_screen() has to tell a new frame from the one it saw
void input_frame_draws(uint64_t draws_this_frame) {
    __atomic_store_n(&last_draws, draws_this_frame, __ATOMIC_RELAXED);
    __atomic_store_n(&draws_fed, 1, __ATOMIC_RELAXED);
    __atomic_fetch_add(&frames_presented, 1, __ATOMIC_RELAXED);
}
static void load_script(void) {
    static int loaded;
    if (loaded) return;
    loaded = 1;
    const char *p = getenv("FNV_INPUT_SCRIPT");
    if (!p) return;
    FILE *f = fopen(p, "r");
    if (!f) { fprintf(stderr, "[input] cannot open %s\n", p); return; }
    char line[256];
    int cap = 256; steps = malloc(sizeof(Step) * (size_t)cap);
    while (fgets(line, sizeof line, f)) {
        if (line[0] == '#' || line[0] == '\n') continue;
        Step s = {0}; char a[32] = "", b[32] = "";
        if (sscanf(line, "%llu %15s %31s %31s", (unsigned long long *)&s.frame, s.cmd, a, b) < 2) continue;
        s.a = atoi(a); s.b = !strcmp(b, "down") ? 1 : !strcmp(b, "up") ? 0 : atoi(b);
        if (!strcmp(s.cmd, "tap") || !strcmp(s.cmd, "click") || !strcmp(s.cmd, "hold")) {
            int len = !strcmp(s.cmd, "hold") ? s.b : 3;
            Step dn = s, up = s;
            strcpy(dn.cmd, s.cmd[0] == 'c' ? "button" : "key"); dn.b = 1;
            strcpy(up.cmd, dn.cmd); up.b = 0; up.frame = s.frame + (uint64_t)len;
            if (nsteps + 2 >= cap) { cap *= 2; steps = realloc(steps, sizeof(Step) * (size_t)cap); }
            steps[nsteps++] = dn; steps[nsteps++] = up;
            continue;
        }
        if (nsteps + 1 >= cap) { cap *= 2; steps = realloc(steps, sizeof(Step) * (size_t)cap); }
        steps[nsteps++] = s;
    }
    fclose(f);
    // stable sort by frame
    for (int i = 1; i < nsteps; i++) { Step t = steps[i]; int j = i - 1; while (j >= 0 && steps[j].frame > t.frame) { steps[j + 1] = steps[j]; j--; } steps[j + 1] = t; }
    fprintf(stderr, "[input] script %s: %d events\n", p, nsteps);
}

// --- menu state -------------------------------------------------------------------------
// Skyrim's menu manager keeps a count of open menus that take over input, in .data at guest
// 0x01b3e428 (TESV.exe 1.9.32.0.8). Found by diffing the .data section across main menu,
// gameplay, and gameplay with the journal open, then confirmed live: the value steps 0 -> 1
// on the exact frame the Journal or the Tween menu opens and back to 0 on the frame it
// closes. The dword 12 bytes above it counts every menu including the HUD, so it reads 1
// during normal play; this one reads 0, which is what the overlay wants.
//
// Override with FNV_MENU_FLAG=<address> if a differently patched executable moves it.
#define FNV_MENU_FLAG_DEFAULT 0x01b3e428u

int fnv_menu_depth(void) {
    static uint32_t addr = 0;
    if (!addr) {
        const char *e = getenv("FNV_MENU_FLAG");
        addr = e && *e ? (uint32_t)strtoul(e, NULL, 0) : FNV_MENU_FLAG_DEFAULT;
    }
    uint32_t v;
    if (!read_flag(addr, &v, sizeof v)) return -1;
    // A plausible depth is a small count. Anything else means the address is wrong for this
    // build, and the caller is better off keeping the gameplay layout than flickering.
    return v <= 16u ? (int)v : -1;
}

int fnv_menu_open(void) { int d = fnv_menu_depth(); return d > 0; }

// Set once a save is loaded and a world is up, cleared on the main menu; menus opened during
// play do not touch it. Found in a diff of .data between the main menu and a world that had
// been up for a while, and it has stayed 1 through the journal and the console ever since.
// It was also written down as stepping 0 -> 1 on the frame the save finishes loading, and
// that is wrong: in ten device logs it rises 10 to 16 s after the world is on screen, or not
// until the next load is under way, 23 s and more after (see world_state.h). It is a flag for
// "a world has been up a while", which is not what the overlay is asking at the moment of the
// load.
// The overlay needs to tell a world from the main menu because the main menu lets the menu
// count dip to zero for a moment between the intro videos ending and the menu being built,
// which would otherwise flash the gameplay layout before the player has even loaded a game.
// fnv_world_loaded() below therefore does not return the flag but world_state.h's reading of
// it together with the frame's draw count and the menu count, and logs what it saw in the
// [overlay] style.
#define FNV_WORLD_FLAG_DEFAULT 0x012de6b4u

// Bit 0 is set while the journal is up. The rest of the dword is a busy bitfield -- other
// bits flicker several times a second during normal play -- which is why this reads as noise
// unless it is masked. Confirmed live: bit 0 rises on the frame the journal opens and clears
// on the frame it closes, and stays clear through the Tween menu.
//
// The overlay needs this because the tab arrows stand for LT and RT, and only the journal has
// top-level tabs for them to switch. The menu counter says how many menus are open, not which.
#define FNV_JOURNAL_FLAG_DEFAULT 0x01b3911cu

int fnv_journal_open(void) {
    static uint32_t addr = 0;
    if (!addr) {
        const char *e = getenv("FNV_JOURNAL_FLAG");
        addr = e && *e ? (uint32_t)strtoul(e, NULL, 0) : FNV_JOURNAL_FLAG_DEFAULT;
    }
    uint32_t v;
    if (!read_flag(addr, &v, sizeof v)) return -1;
    return (int)(v & 1u);
}

// A single byte: 0 with a weapon or spell out, 1 with it away. Found by diffing eight
// snapshots across three Draw/Sheathe presses, and it only turned up once the search dropped
// to byte granularity -- it lives inside a dword whose other bytes hold something else, so a
// dword-wide scan reads it as a large number and discards it.
//
// Confirmed live: over a whole session of play it changed exactly twice, each time on the
// frame after the button was pressed, with no other movement at all. The overlay used to keep
// this state itself, flipped by its own Draw button, which drifted the moment the game put
// the weapon away on its own -- entering a menu, starting a conversation, sitting down.
#define FNV_WEAPON_FLAG_DEFAULT 0x01b39a72u

int fnv_weapon_drawn(void) {
    static uint32_t addr = 0;
    if (!addr) {
        const char *e = getenv("FNV_WEAPON_FLAG");
        addr = e && *e ? (uint32_t)strtoul(e, NULL, 0) : FNV_WEAPON_FLAG_DEFAULT;
    }
    uint8_t v;
    if (!read_flag(addr, &v, sizeof v)) return -1;
    return v <= 1u ? (int)(v == 0) : -1;
}

// A conversation is not a menu. The dialogue screen leaves the menu counter at 0 -- the game
// keeps running behind it, the player can still turn -- so the overlay saw plain gameplay and
// showed the full set of buttons, none of which do anything while an NPC is talking.
//
// This byte sits 16 bytes past the menu counter and is 1 for the length of a conversation.
// Found by dumping .data in gameplay, twice during a conversation and again after backing out
// of it, and keeping the bytes that were equal in the two conversation dumps, equal in the two
// gameplay dumps, and different between them: 188 bytes survived that, and this is the one
// next to the menu state the rest of this file already reads. Confirmed live against every
// state the overlay has: 0 in play, 0 with the journal open, 1 for the whole conversation and
// back to 0 on the frame it ends.
//
// It is also 1 on the main menu, so it means something broader than "talking" -- the overlay
// only consults it once a world is loaded and no menu is holding input, where the two cases
// cannot be confused.
#define FNV_DIALOGUE_FLAG_DEFAULT 0x01b3e438u

int fnv_dialogue_open(void) {
    static uint32_t addr = 0;
    if (!addr) {
        const char *e = getenv("FNV_DIALOGUE_FLAG");
        addr = e && *e ? (uint32_t)strtoul(e, NULL, 0) : FNV_DIALOGUE_FLAG_DEFAULT;
    }
    uint8_t v;
    if (!read_flag(addr, &v, sizeof v)) return -1;
    return v <= 1u ? (int)v : -1;
}

// Whether a text field is open, which is what the system keyboard has to follow.
//
// The game keeps a counter of the text fields that want characters: InputManager::AllowTextInput(bool)
// at guest 0x00a66b40 adds one for true and takes one off for false, never below zero, in the byte at
// offset 0x98 of the InputManager (the pointer to it is the global at 0x012e7458; the object itself
// is in .data, at 0x01b37fb0 in the run it was read from). The only callers, read out of the
// translated code, are the console (Console.Show adds one and Console.Hide takes it off, both in
// 0x00848230), the item rename (0x00852040 adds one and calls the menu script's EditItemName; the
// script's EndItemRename lands on 0x00852260, which takes it off) and the race menu's name box: the
// menu's own script calls its native SetAllowTextInput (0x0087ede0, +1) when the box opens and
// ChangeName (0x008873d0, -1) when it is accepted. While the counter is above zero the input
// dispatcher (0x00a66ec0) also stops binding keyboard buttons to game actions, so it is the
// engine's own "the keys are text now", not something inferred from outside. No other menu calls
// it, which is why this does not need to know which menu is open.
//
// Measured on the Mac build, loading a save and running showracemenu from the console, with the
// dword at 0x01b38048 watched by FNV_MENU_PROBE (its low byte is this counter): 0 -> 1 on the frame
// the console opened (2662), back to 0 as it closed (2800), 0 -> 1 when the race menu's name box
// opened after Done and its confirmation (3399), back to 0 on Enter (3691). It read 0 on the main
// menu, through the load, in play, in the race menu's own lists and while its "Finish and name your
// character?" box was up. The typed name, "Aria", is on the screen in the box in frame 3650's dump.
// The inventory, the map and the journal were NOT opened in that run: that they read 0 follows from
// nothing but the console, the rename and the race menu ever adding to the count.
//
// This replaces input_text_wanted(), which took a buffered keyboard read to mean a field was open.
// Skyrim's keyboard device does that read on every poll, every frame, in every state: with
// FNV_TRACE_INPUT the `kbd data` count goes up by one a frame on the main menu, in play and in the
// race menu alike (1,308 reads in the first 22 s; 3,495, 3,600 and 3,669 across the end of the race
// menu and the first frames of play after it). That signal was never low, so a keyboard raised from
// it would have been up over every fight -- and nothing on the iOS side ever read it anyway.
//
// Returns 1 while a field is open, 0 while none is, -1 when it cannot be read: the guest is not
// mapped, the pointer has not been set yet, or it does not point into the executable's image (the
// object is static in this build, and a pointer that lands outside is not this object). A count
// above 16 is not a count of text fields and reads as -1 too. The call is a few loads and is safe
// from any thread; the game writes the byte from its own, so a reading is a moment, not a lock.
//
// FNV_TEXT_FLAG=<address> names the counter's byte directly, for an executable that moves it.
#define FNV_INPUT_MANAGER_PTR 0x012e7458u
#define FNV_TEXT_ALLOWED_OFFSET 0x98u

int fnv_text_input_wanted(void) {
    static uint32_t override_addr;
    static int env_read;
    if (!env_read) {
        const char *e = getenv("FNV_TEXT_FLAG");
        override_addr = e && *e ? (uint32_t)strtoul(e, NULL, 0) : 0;
        env_read = 1;
    }
    InputImage image = current_image();
    if (!image.bytes) return -1;
    uint32_t addr = override_addr;
    if (!addr) {
        const uint8_t *slot = image_bytes(image, FNV_INPUT_MANAGER_PTR - 0x400000u, 4);
        if (!slot) return -1;
        uint32_t mgr;
        memcpy(&mgr, slot, 4);
        if (mgr < image.base || mgr - image.base >= image.size) return -1;
        addr = mgr + FNV_TEXT_ALLOWED_OFFSET;
    }
    if (addr < image.base || addr - image.base >= image.size) return -1;
    uint8_t v = image.bytes[addr - image.base];
    return v <= 16u ? (v > 0) : -1;
}

// The thresholds of world_state.h's inference, each overridable the way the addresses above are:
//   FNV_WORLD_INFER_MS   how long the draw count must stay high to take a world as up (default 100);
//                        0 turns the inference off, which is the flag alone and so the behaviour
//                        before it existed -- the A/B for a device run
//   FNV_WORLD_DRAWS_UP   draws a frame at or above which a frame looks like a world (100)
//   FNV_WORLD_DRAWS_DOWN draws a frame under which a frame looks like the main menu (20)
//   FNV_WORLD_DROP_MS    how long it must stay under that, with a menu up, to give the world up (2000)
// The reasoning behind each number is in world_state.h; none of them has been tuned on the device.
static uint32_t env_u32(const char *name, uint32_t def) {
    const char *e = getenv(name);
    return e && *e ? (uint32_t)strtoul(e, NULL, 0) : def;
}

// The guest frame the last input_script_tick() saw, so a line logged from the overlay's thread
// can be laid beside the [slow], [metal] and [probe] lines, which all count frames.
static uint64_t overlay_frame;

// Change-only logging has no ceiling of its own: a flag that began to flicker would write a
// line a frame. Six lines a second is more than a menu being opened and closed ever needs.
static int overlay_log_ok(uint64_t now_ms) {
    static uint64_t window; static int n; static unsigned dropped;
    if (now_ms - window >= 1000) {
        if (dropped) fprintf(stderr, "[overlay] %u more change(s) in that second not logged\n", dropped);
        window = now_ms; n = 0; dropped = 0;
    }
    if (n < 6) { n++; return 1; }
    dropped++;
    return 0;
}

// The last presented frame's draw calls, -1 until a frame has been presented: the draw count of a
// game that has not drawn is not 0.
static int64_t last_frame_draws(void) {
    return __atomic_load_n(&draws_fed, __ATOMIC_RELAXED) ? (int64_t)__atomic_load_n(&last_draws, __ATOMIC_RELAXED) : -1;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

// Called once per display tick from the overlay's thread, and from nowhere else: the state in
// here is not locked.
int fnv_world_loaded(void) {
    static uint32_t addr = 0;
    static FNVWorldCfg cfg = FNV_WORLD_CFG_DEFAULT;
    static FNVWorldState st;
    static int seen; static int seen_depth; static uint32_t seen_flag;
    if (!addr) {
        addr = env_u32("FNV_WORLD_FLAG", FNV_WORLD_FLAG_DEFAULT);
        cfg.hold_ms = env_u32("FNV_WORLD_INFER_MS", cfg.hold_ms);
        cfg.drop_ms = env_u32("FNV_WORLD_DROP_MS", cfg.drop_ms);
        cfg.up_draws = env_u32("FNV_WORLD_DRAWS_UP", cfg.up_draws);
        cfg.down_draws = env_u32("FNV_WORLD_DRAWS_DOWN", cfg.down_draws);
    }
    uint32_t v;
    if (!read_flag(addr, &v, sizeof v)) return -1;
    int depth = fnv_menu_depth();
    int64_t draws = last_frame_draws();
    uint64_t now = monotonic_ms();
    int raw_flag = v <= 1u ? (int)v : (cfg.hold_ms && draws >= 0 ? 0 : -1);
    int world = fnv_world_step(&st, depth, raw_flag, draws, now, &cfg);

    unsigned long long f = (unsigned long long)__atomic_load_n(&overlay_frame, __ATOMIC_RELAXED);
    if ((!seen || depth != seen_depth || v != seen_flag) && overlay_log_ok(now)) {
        // Both readings, each with where it came from when it moved, so a load reads off as
        // "menu depth 1 -> 0, world flag 0" and later "menu depth 0, world flag 0 -> 1". The draw
        // count is the last frame's, to see what the thresholds were up against.
        char d[24], w[24];
        if (seen && depth != seen_depth) snprintf(d, sizeof d, "%d -> %d", seen_depth, depth);
        else snprintf(d, sizeof d, "%d", depth);
        if (seen && v != seen_flag) snprintf(w, sizeof w, "%u -> %u", seen_flag, v);
        else snprintf(w, sizeof w, "%u", v);
        const char *note = (depth < 0 || raw_flag < 0)
            ? " (not a plausible value: the overlay keeps its layout)"
            : (v > 1u ? " (world flag not 0/1: using draw count)" : "");
        fprintf(stderr, "[overlay] f=%llu menu depth %s, world flag %s, draws %lld%s\n",
                f, d, w, (long long)draws, note);
    }
    seen = 1; seen_depth = depth; seen_flag = v;
    if (st.ev_up)
        fprintf(stderr, "[overlay] f=%llu world taken as up: %lld draws a frame (>= %u) for %.1f s and the world flag still 0\n",
                f, (long long)draws, cfg.up_draws, (double)cfg.hold_ms / 1000.0);
    if (st.ev_down)
        fprintf(stderr, "[overlay] f=%llu world given up: %lld draws a frame (< %u) for %.1f s with a menu up and the world flag still 0\n",
                f, (long long)draws, cfg.down_draws, (double)cfg.drop_ms / 1000.0);
    if (st.ev_rose) {
        if (st.ev_rose_assumed)
            fprintf(stderr, "[overlay] f=%llu world flag rose %.1f s after the world was taken as up\n",
                    f, (double)st.ev_lag_ms / 1000.0);
        else
            fprintf(stderr, "[overlay] f=%llu world flag rose with no world taken as up before it\n", f);
    }
    return world;
}

// Whether what holds input over the world is a load between locations rather than a menu, which
// is the overlay's cue to leave its layout alone: a loading screen holds input, so the menu count
// is above 0 for the whole of one, and the overlay swapped to the menu layout for it. The rule and
// the logs it comes from are in load_screen.h. Pass it what fnv_menu_depth() and fnv_world_loaded()
// just returned; same thread, same tick. 1 to keep the layout, 0 to believe the menu count, -1
// when either reading is not usable.
//   FNV_LOAD_HOLD_FRAMES  frames in a row that must draw a world before a change in the menu count is
//                         believed (4); 0 turns the hold off, which is the behaviour before it existed
//                         -- the A/B for a device run
//   FNV_LOAD_HOLD_MS      and this long (100)
//   FNV_LOAD_DRAWS        draws a frame at or above which a frame shows a world (100)
//   FNV_LOAD_MAX_MS       the longest a hold lasts before the screen is taken to be a menu (15000)
// None of them has been tuned on the device.
int fnv_load_screen(int depth, int world) {
    static FNVLoadCfg cfg = FNV_LOAD_CFG_DEFAULT;
    static FNVLoadState st;
    static int configured;
    if (!configured) {
        configured = 1;
        cfg.world_draws = env_u32("FNV_LOAD_DRAWS", cfg.world_draws);
        cfg.confirm_frames = env_u32("FNV_LOAD_HOLD_FRAMES", cfg.confirm_frames);
        cfg.confirm_ms = env_u32("FNV_LOAD_HOLD_MS", cfg.confirm_ms);
        cfg.max_ms = env_u32("FNV_LOAD_MAX_MS", cfg.max_ms);
    }
    int64_t draws = last_frame_draws();
    uint64_t frames = __atomic_load_n(&frames_presented, __ATOMIC_RELAXED);
    uint64_t now = monotonic_ms();
    int hold = fnv_load_step(&st, depth, world, draws, frames, now, &cfg);

    unsigned long long f = (unsigned long long)__atomic_load_n(&overlay_frame, __ATOMIC_RELAXED);
    if (st.ev_load && overlay_log_ok(now))
        fprintf(stderr, "[overlay] f=%llu load screen: %lld draws a frame (< %u) with menu depth %d, layout held\n",
                f, (long long)draws, cfg.world_draws, depth);
    if (st.ev_over && overlay_log_ok(now))
        fprintf(stderr, "[overlay] f=%llu load screen over after %.1f s: a world drawn for %u frames and %.1f s again, layout released (menu depth %d, %lld draws a frame)\n",
                f, (double)st.ev_ms / 1000.0, cfg.confirm_frames, (double)cfg.confirm_ms / 1000.0, depth, (long long)draws);
    if (st.ev_timeout && overlay_log_ok(now))
        fprintf(stderr, "[overlay] f=%llu load screen held %.1f s and no world drawn (%lld draws a frame, lowest %lld): taken as a menu (menu depth %d)\n",
                f, (double)st.ev_ms / 1000.0, (long long)draws, (long long)st.lowest, depth);
    return hold;
}

// --- FNV_MENU_PROBE: watch guest .data dwords and log every change -----------------------
// Set FNV_MENU_PROBE to a comma-separated list of guest virtual addresses, e.g.
//   FNV_MENU_PROBE=0x01b3911c,0x01b3e428
// Each frame the probe reads them and prints a line whenever any of them moves.
#define PROBE_MAX 32
static uint32_t probe_addr[PROBE_MAX];
static uint32_t probe_prev[PROBE_MAX];
static int probe_n = -1;

static void menu_probe_tick(uint64_t frame) {
    if (probe_n < 0) {
        probe_n = 0;
        const char *e = getenv("FNV_MENU_PROBE");
        if (e) for (const char *q = e; *q && probe_n < PROBE_MAX; ) {
            char *end; unsigned long v = strtoul(q, &end, 0);
            if (end == q || v > UINT32_MAX) break;
            probe_addr[probe_n++] = (uint32_t)v;
            q = (*end == ',') ? end + 1 : end;
        }
        if (probe_n) {
            fprintf(stderr, "[probe] watching %d address(es):", probe_n);
            for (int i = 0; i < probe_n; i++) fprintf(stderr, " %#x", probe_addr[i]);
            fprintf(stderr, "\n");
            for (int i = 0; i < probe_n; i++) probe_prev[i] = 0xDEADBEEFu;
        }
    }
    if (!probe_n) return;
    int changed = 0;
    for (int i = 0; i < probe_n; i++) {
        uint32_t v;
        if (!read_flag(probe_addr[i], &v, sizeof v)) continue;
        if (v != probe_prev[i]) { changed = 1; probe_prev[i] = v; }
    }
    if (changed) {
        fprintf(stderr, "[probe] f=%-6llu", (unsigned long long)frame);
        for (int i = 0; i < probe_n; i++) fprintf(stderr, " %#x=%u", probe_addr[i], probe_prev[i]);
        fprintf(stderr, "\n");
    }
}

// A touch look is re-sent every frame by the view that owns the finger, so the pad drops a
// deflection that has gone quiet for 150 ms rather than leaving the camera spinning after a
// lost touch. A script sets a stick and then does nothing for a hundred frames, so the script
// does that re-sending itself: a look stays until the script sets it back to 0 0.
static int script_look_x, script_look_y;

void input_script_tick(uint64_t frame) {
    __atomic_store_n(&overlay_frame, frame, __ATOMIC_RELAXED);
    load_script();
    if (script_look_x || script_look_y)
        fnv_pad_look((float)script_look_x / 100.0f, (float)script_look_y / 100.0f);
    menu_probe_tick(frame);
    // FNV_QUIT_AFTER=<seconds>: clean exit (atexit handlers run, so a recording is finalized)
    static double quit_after = -1; static struct timespec t0;
    if (quit_after < 0) { const char *q = getenv("FNV_QUIT_AFTER"); quit_after = q ? atof(q) : 0; clock_gettime(CLOCK_MONOTONIC, &t0); }
    {   // heap accounting every 30 s of wall time
        extern void gheap_report(void) __attribute__((weak));
        static struct timespec last;
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        if (t.tv_sec - last.tv_sec >= 30) { last = t; if (gheap_report) gheap_report(); }
    }
    if (quit_after > 0) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        double el = (double)(t.tv_sec - t0.tv_sec) + (double)(t.tv_nsec - t0.tv_nsec) * 1e-9;
        if (el >= quit_after) { fprintf(stderr, "[input] FNV_QUIT_AFTER: %.0f s elapsed at frame %llu, exiting\n", el, (unsigned long long)frame); exit(0); }
    }
    while (cursor < nsteps && (int64_t)steps[cursor].frame + shift <= (int64_t)frame) {
        Step *s = &steps[cursor];
        if (!strcmp(s->cmd, "waitdraws")) {
            uint64_t need = s->b ? (uint64_t)s->b : 30;
            stable_run = last_draws == (uint64_t)s->a ? stable_run + 1 : 0;
            if (stable_run < need) return;
            fprintf(stderr, "[input] waitdraws %d satisfied at frame %llu\n", s->a, (unsigned long long)frame);
            shift = (int64_t)frame - (int64_t)s->frame;
            stable_run = 0; cursor++;
            continue;
        }
        if (!strcmp(s->cmd, "waitsteady")) {
            uint64_t need = s->a ? (uint64_t)s->a : 30;
            uint64_t min = s->b > 0 ? (uint64_t)s->b : 0;
            if (last_draws < min) steady_run = 0;
            else if (last_draws == steady_draws) steady_run++;
            else { steady_draws = last_draws; steady_run = 1; }
            if (steady_run < need) return;
            fprintf(stderr, "[input] waitsteady %llu frames at %llu draws, frame %llu\n",
                    (unsigned long long)need, (unsigned long long)steady_draws, (unsigned long long)frame);
            shift = (int64_t)frame - (int64_t)s->frame;
            steady_run = 0; cursor++;
            continue;
        }
        cursor++;
        if (!strcmp(s->cmd, "key")) input_key(s->a, s->b);
        else if (!strcmp(s->cmd, "mouse")) input_mouse_move(s->a, s->b);
        else if (!strcmp(s->cmd, "button")) input_mouse_button(s->a, s->b);
        else if (!strcmp(s->cmd, "dump")) dump_req = 1;
        else if (!strcmp(s->cmd, "memdump")) guest_data_dump(s->a);
        else if (!strcmp(s->cmd, "pad")) fnv_pad_button((uint16_t)s->a, s->b);
        // The triggers are not buttons in the pad state, they are their own axes, so a script
        // had no way to press LT or RT at all -- which left the two most-used controls in the
        // game untestable. "trig 0 down" is the left one, "trig 1 down" the right.
        else if (!strcmp(s->cmd, "trig")) fnv_pad_trigger(s->a, s->b);
        // The sticks. Without these a script could press every button in the game and still
        // not turn around, which is most of what reaching anything requires.
        else if (!strcmp(s->cmd, "look")) { script_look_x = s->a; script_look_y = s->b; }
        else if (!strcmp(s->cmd, "move")) fnv_move((float)s->a / 100.0f, (float)s->b / 100.0f);
        else if (!strcmp(s->cmd, "quit")) { fprintf(stderr, "[input] script quit at frame %llu\n", (unsigned long long)frame); exit(0); }
    }
}
