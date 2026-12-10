#pragma once

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Installs the AppKit event monitor that feeds the overlay. Events are queued
// on the main thread and drained on the render thread, so the ImGui context is
// only ever touched from one thread.
void ps_input_install(void);

void ps_input_drain(void);
void ps_input_publish_capture(int wants_mouse, int wants_keyboard, int wants_text);

// Queues a release of every key and mouse button ImGui last saw down, and of the
// modifiers, for when the overlay hides or the game goes to the background.
void ps_input_release_held(void);

// A key binding: a macOS virtual key code plus PS_KEY_MOD_* bits. A code of
// -1 is unbound.
typedef struct {
   int code;
   int modifiers;
} PSInputBinding;

// ReShade's shortcut keys. Published from the render thread, matched on the
// main thread.
typedef struct {
   PSInputBinding overlay;
   PSInputBinding effects;
   PSInputBinding reload;
   PSInputBinding previous_preset;
   PSInputBinding next_preset;
   PSInputBinding fps;
   PSInputBinding frametime;
   PSInputBinding record;
} PSInputBindings;

void ps_input_set_bindings(const PSInputBindings *bindings);

// Presses of the effect toggle, effect reload, FPS, frame time and record keys
// since the last call, for the render thread to act on.
typedef struct {
   int effect_toggles;
   int reloads;
   int fps_toggles;
   int frametime_toggles;
   int record_toggles;
} PSInputRequests;

void ps_input_take_requests(PSInputRequests *requests);

// While capturing, the next key press is recorded instead of reaching ImGui,
// the game, or any binding. Backspace records an unbound key.
void ps_input_set_key_capture(int capturing);
int ps_input_take_captured_key(int *code, int *modifiers);

// Preset steps requested by the preset keys since the last call: negative for
// previous, positive for next.
int ps_input_take_preset_step(void);

// The keyboard and mouse state ReShade effects read: toggle keys and the key
// and mouse uniform sources. Keys are Windows virtual-key codes, as ReShade
// stores them; the cursor and its movement are in window units from 0 to 1,
// from the top left. Tracked whether or not the overlay is open.
typedef struct {
   bool key_down[256];
   bool key_pressed[256];
   bool mouse_down[5];
   bool mouse_pressed[5];
   float mouse_x;
   float mouse_y;
   float mouse_delta_x;
   float mouse_delta_y;
   float mouse_wheel_delta;
} PSInputFXState;

// Presses and movement since the previous call go along and are then cleared,
// so call it once per present.
void ps_input_take_fx_state(PSInputFXState *state);

// Human-readable name of a binding, such as "Ctrl + Shift + F8".
void ps_input_key_name(int code, int modifiers, char *out, size_t capacity);

// Clipboard for ImGui text fields. The pasteboard is read on the main thread
// when a paste shortcut is pressed and written on the main thread afterwards.
const char *ps_input_clipboard_text(void);
void ps_input_set_clipboard_text(const char *text);

#ifdef __cplusplus
}
#endif
