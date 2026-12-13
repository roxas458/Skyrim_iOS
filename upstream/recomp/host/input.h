#pragma once
#include <stdint.h>

// Shared input state fed by the window (real input) and by an input script (automation), read by
// the DirectInput shims. Thread-safe.
// Publish once, after successful loader validation. The image must then
// remain mapped for the lifetime of the running game.
void input_publish_image(uint32_t base, uint32_t size);
void input_key(int dik, int down);                 // DirectInput scancode (DIK_*)
void input_mouse_move(int dx, int dy);
void input_mouse_wheel(int dz);
void input_mouse_button(int b, int down);
void input_script_tick(uint64_t frame);
void input_frame_draws(uint64_t draws_this_frame);             // FNV_INPUT_SCRIPT: apply events due at this frame

// DirectInput side
void input_keyboard_state(uint8_t out[256]);
void input_mouse_state(int32_t *dx, int32_t *dy, int32_t *dz, uint8_t buttons[8]);   // deltas since last call
// buffered events: device 0 = keyboard, 1 = mouse. Returns 1 and fills (ofs, data) if one is pending.
int input_pop_event(int device, uint32_t *ofs, uint32_t *data, int peek_index);
int input_pending(int device);
int input_take_dump_request(void);
uint32_t input_map_vk(uint32_t code, uint32_t map_type);
int input_vk_down(int vk);
int input_vk_to_char(int vk, int shift);
int input_char_to_dik(unsigned ch, int *shift);

// Number of Skyrim menus that are holding input, 0 during normal play, -1 if unknown.
int fnv_menu_depth(void);
int fnv_menu_open(void);
// 1 while a text field wants characters (the console, an item rename, the race menu's name box),
// 0 while none does, -1 if unknown. The game's own count of open fields, not a guess from which
// menu is up: the inventory and the map read 0. input.c has what it is and how it was measured.
// Not derivable from the keyboard device: Skyrim reads that buffered every frame, in play too.
int fnv_text_input_wanted(void);
// 1 with a weapon or spell out, 0 with it away, -1 if unknown.
int fnv_weapon_drawn(void);
// 1 while the journal is open, -1 if unknown.
int fnv_journal_open(void);
// 1 once a world is up, 0 on the main menu and while one loads, -1 if unknown. Not the game's own
// flag read raw: that rises 10-26 s after the world is on screen (world_state.h), so this also
// takes the world to be up once frames hold 100 or more draws for 0.1 s, and gives it up on the
// main menu's own few. Call it from one thread.
int fnv_world_loaded(void);
// 1 while what holds input over a world is a load between locations and not a menu the player can
// act in, so the overlay should keep the layout it has; 0 when the menu count is to be believed; -1
// when depth or world is unreadable. Pass it the readings fnv_menu_depth() and fnv_world_loaded()
// just gave, from the same thread and the same tick. load_screen.h has the rule.
int fnv_load_screen(int depth, int world);
// 1 while a conversation is on screen, -1 if unknown. Also 1 on the main menu, so ask it only
// with a world loaded and no menu holding input.
int fnv_dialogue_open(void);
