#import <Cocoa/Cocoa.h>
#include <IOKit/hidsystem/IOLLEvent.h>

#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#include "PSInput.h"
#include "PSHeldInput.h"
#include "PSInputCapture.h"
#include "PSFXKeys.h"
#include "PSOverlay.h"
#include "PSOverlayPrefs.h"
#include "PSShortcuts.h"
#include "imgui.h"

enum PSInputEventKind {
   PSInputEventMousePos,
   PSInputEventMouseButton,
   PSInputEventWheel,
   PSInputEventKey,
   PSInputEventChar,
   PSInputEventModifiers,
};

typedef struct {
   int kind;
   float x;
   float y;
   int index;
   int down;
} PSInputEvent;

static const int kPSInputQueueCapacity = 512;

static PSInputEvent g_input_queue[kPSInputQueueCapacity];
static int g_input_queue_count = 0;
static PSHeldInput g_input_held;
static os_unfair_lock g_input_lock = OS_UNFAIR_LOCK_INIT;
static id g_input_monitor = nil;

// Bindings pack a key code and modifier bits as (code << 8) | modifiers, with
// -1 for unbound. F8 toggles the overlay until the render thread publishes the
// saved bindings.
static _Atomic int g_binding_overlay = 0x64 << 8;
static _Atomic int g_binding_effects = -1;
static _Atomic int g_binding_reload = -1;
static _Atomic int g_binding_previous = -1;
static _Atomic int g_binding_next = -1;
static _Atomic int g_binding_fps = -1;
static _Atomic int g_binding_frametime = -1;
static _Atomic int g_binding_record = -1;

static _Atomic int g_effect_toggles = 0;
static _Atomic int g_reloads = 0;
static _Atomic int g_fps_toggles = 0;
static _Atomic int g_frametime_toggles = 0;
static _Atomic int g_record_toggles = 0;

static _Atomic int g_key_capturing = 0;
static _Atomic int g_captured_key = 0;
static _Atomic int g_captured_ready = 0;
static _Atomic int g_preset_step = 0;

// What ReShade effects see of the keyboard and mouse. Kept on the main thread
// whether or not the overlay is open, and handed to the FX runtime once per
// present. Keys are Windows virtual-key codes, as ReShade stores them.
static os_unfair_lock g_fx_input_lock = OS_UNFAIR_LOCK_INIT;
static PSInputFXState g_fx_input;

static const int kClipboardCapacity = 16384;
static char g_clipboard[kClipboardCapacity];
static os_unfair_lock g_clipboard_lock = OS_UNFAIR_LOCK_INIT;
static char g_clipboard_read[kClipboardCapacity];

static void ps_input_note_held_locked(PSInputEvent event) {
   if (event.kind == PSInputEventKey) {
      g_input_held.key(event.index, event.down != 0);
   } else if (event.kind == PSInputEventMouseButton) {
      g_input_held.button(event.index, event.down != 0);
   }
}

static void ps_input_push(PSInputEvent event) {
   os_unfair_lock_lock(&g_input_lock);

   bool has_room = g_input_queue_count < kPSInputQueueCapacity;
   if (has_room) {
      g_input_queue[g_input_queue_count] = event;
      g_input_queue_count += 1;
      ps_input_note_held_locked(event);
      os_unfair_lock_unlock(&g_input_lock);
      return;
   }

   // Full queue under a render stall. A dropped position costs one frame of
   // cursor lag, but a dropped button-up or modifier reset leaves a drag or a
   // chord stuck open, so those never fall out. A position coalesces onto the
   // newest queued position; anything else reclaims a queued position to keep
   // its slot.
   if (event.kind == PSInputEventMousePos) {
      for (int position = g_input_queue_count - 1; position >= 0; position -= 1) {
         if (g_input_queue[position].kind == PSInputEventMousePos) {
            g_input_queue[position] = event;
            break;
         }
      }

      os_unfair_lock_unlock(&g_input_lock);
      return;
   }

   for (int position = g_input_queue_count - 1; position >= 0; position -= 1) {
      if (g_input_queue[position].kind != PSInputEventMousePos) {
         continue;
      }

      for (int shift = position; shift < g_input_queue_count - 1; shift += 1) {
         g_input_queue[shift] = g_input_queue[shift + 1];
      }

      g_input_queue[g_input_queue_count - 1] = event;
      ps_input_note_held_locked(event);
      break;
   }

   os_unfair_lock_unlock(&g_input_lock);
}

static ImGuiKey ps_input_map_key(unsigned short code) {
   switch (code) {
      case 0x00: return ImGuiKey_A;
      case 0x01: return ImGuiKey_S;
      case 0x02: return ImGuiKey_D;
      case 0x03: return ImGuiKey_F;
      case 0x04: return ImGuiKey_H;
      case 0x05: return ImGuiKey_G;
      case 0x06: return ImGuiKey_Z;
      case 0x07: return ImGuiKey_X;
      case 0x08: return ImGuiKey_C;
      case 0x09: return ImGuiKey_V;
      case 0x0B: return ImGuiKey_B;
      case 0x0C: return ImGuiKey_Q;
      case 0x0D: return ImGuiKey_W;
      case 0x0E: return ImGuiKey_E;
      case 0x0F: return ImGuiKey_R;
      case 0x10: return ImGuiKey_Y;
      case 0x11: return ImGuiKey_T;
      case 0x12: return ImGuiKey_1;
      case 0x13: return ImGuiKey_2;
      case 0x14: return ImGuiKey_3;
      case 0x15: return ImGuiKey_4;
      case 0x16: return ImGuiKey_6;
      case 0x17: return ImGuiKey_5;
      case 0x18: return ImGuiKey_Equal;
      case 0x19: return ImGuiKey_9;
      case 0x1A: return ImGuiKey_7;
      case 0x1B: return ImGuiKey_Minus;
      case 0x1C: return ImGuiKey_8;
      case 0x1D: return ImGuiKey_0;
      case 0x1E: return ImGuiKey_RightBracket;
      case 0x1F: return ImGuiKey_O;
      case 0x20: return ImGuiKey_U;
      case 0x21: return ImGuiKey_LeftBracket;
      case 0x22: return ImGuiKey_I;
      case 0x23: return ImGuiKey_P;
      case 0x24: return ImGuiKey_Enter;
      case 0x25: return ImGuiKey_L;
      case 0x26: return ImGuiKey_J;
      case 0x27: return ImGuiKey_Apostrophe;
      case 0x28: return ImGuiKey_K;
      case 0x29: return ImGuiKey_Semicolon;
      case 0x2A: return ImGuiKey_Backslash;
      case 0x2B: return ImGuiKey_Comma;
      case 0x2C: return ImGuiKey_Slash;
      case 0x2D: return ImGuiKey_N;
      case 0x2E: return ImGuiKey_M;
      case 0x2F: return ImGuiKey_Period;
      case 0x30: return ImGuiKey_Tab;
      case 0x31: return ImGuiKey_Space;
      case 0x32: return ImGuiKey_GraveAccent;
      case 0x33: return ImGuiKey_Backspace;
      case 0x35: return ImGuiKey_Escape;
      case 0x39: return ImGuiKey_CapsLock;
      case 0x41: return ImGuiKey_KeypadDecimal;
      case 0x43: return ImGuiKey_KeypadMultiply;
      case 0x45: return ImGuiKey_KeypadAdd;
      case 0x4B: return ImGuiKey_KeypadDivide;
      case 0x4C: return ImGuiKey_KeypadEnter;
      case 0x4E: return ImGuiKey_KeypadSubtract;
      case 0x51: return ImGuiKey_KeypadEqual;
      case 0x52: return ImGuiKey_Keypad0;
      case 0x53: return ImGuiKey_Keypad1;
      case 0x54: return ImGuiKey_Keypad2;
      case 0x55: return ImGuiKey_Keypad3;
      case 0x56: return ImGuiKey_Keypad4;
      case 0x57: return ImGuiKey_Keypad5;
      case 0x58: return ImGuiKey_Keypad6;
      case 0x59: return ImGuiKey_Keypad7;
      case 0x5B: return ImGuiKey_Keypad8;
      case 0x5C: return ImGuiKey_Keypad9;
      case 0x60: return ImGuiKey_F5;
      case 0x61: return ImGuiKey_F6;
      case 0x62: return ImGuiKey_F7;
      case 0x63: return ImGuiKey_F3;
      case 0x64: return ImGuiKey_F8;
      case 0x65: return ImGuiKey_F9;
      case 0x67: return ImGuiKey_F11;
      case 0x69: return ImGuiKey_F13;
      case 0x6B: return ImGuiKey_F14;
      case 0x6D: return ImGuiKey_F10;
      case 0x6F: return ImGuiKey_F12;
      case 0x71: return ImGuiKey_F15;
      case 0x76: return ImGuiKey_F4;
      case 0x78: return ImGuiKey_F2;
      case 0x7A: return ImGuiKey_F1;
      case 0x73: return ImGuiKey_Home;
      case 0x74: return ImGuiKey_PageUp;
      case 0x75: return ImGuiKey_Delete;
      case 0x77: return ImGuiKey_End;
      case 0x79: return ImGuiKey_PageDown;
      case 0x7B: return ImGuiKey_LeftArrow;
      case 0x7C: return ImGuiKey_RightArrow;
      case 0x7D: return ImGuiKey_DownArrow;
      case 0x7E: return ImGuiKey_UpArrow;
      default: return ImGuiKey_None;
   }
}

static void ps_input_push_position(NSEvent *event) {
   NSPoint location = event.locationInWindow;
   NSWindow *window = event.window;

   CGFloat height = 0.0;

   if (window != nil) {
      height = window.contentView.bounds.size.height;
   } else {
      height = [NSScreen mainScreen].frame.size.height;
      location = [NSEvent mouseLocation];
   }

   PSInputEvent queued;
   queued.kind = PSInputEventMousePos;
   queued.x = (float)location.x;
   queued.y = (float)(height - location.y);
   queued.index = 0;
   queued.down = 0;

   ps_input_push(queued);
}

static void ps_input_push_modifiers(NSEventModifierFlags flags);

static void ps_input_push_button(NSEvent *event, int index, int down) {
   ps_input_push_modifiers(event.modifierFlags);
   ps_input_push_position(event);

   PSInputEvent queued;
   queued.kind = PSInputEventMouseButton;
   queued.x = 0.0f;
   queued.y = 0.0f;
   queued.index = index;
   queued.down = down;

   ps_input_push(queued);
}

static void ps_input_push_modifiers(NSEventModifierFlags flags) {
   PSInputEvent queued;
   queued.kind = PSInputEventModifiers;
   queued.x = 0.0f;
   queued.y = 0.0f;
   // Cmd also reports as Ctrl, so Mac shortcuts (Cmd+C, Cmd+V, Cmd+click to
   // type a value) and ReShade's Ctrl ones both work.
   bool ctrl_or_cmd = (flags & (NSEventModifierFlagControl | NSEventModifierFlagCommand)) != 0;

   queued.index = (int)((flags & NSEventModifierFlagShift) != 0) |
                  (int)ctrl_or_cmd << 1 |
                  (int)((flags & NSEventModifierFlagOption) != 0) << 2 |
                  (int)((flags & NSEventModifierFlagCommand) != 0) << 3;
   queued.down = 0;

   ps_input_push(queued);
}

static void ps_input_push_characters(NSEvent *event) {
   bool is_shortcut = (event.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagCommand)) != 0;

   if (is_shortcut) {
      return;
   }

   NSString *characters = event.characters;

   if (characters == nil) {
      return;
   }

   for (NSUInteger position = 0; position < characters.length; position += 1) {
      unichar character = [characters characterAtIndex:position];
      BOOL is_printable = character >= 32 && character != 127;

      if (!is_printable) {
         continue;
      }

      PSInputEvent queued;
      queued.kind = PSInputEventChar;
      queued.x = 0.0f;
      queued.y = 0.0f;
      queued.index = (int)character;
      queued.down = 0;

      ps_input_push(queued);
   }
}

void ps_input_release_held(void) {
   PSHeldRelease release;

   os_unfair_lock_lock(&g_input_lock);
   g_input_held.take(release);
   os_unfair_lock_unlock(&g_input_lock);

   for (int position = 0; position < release.key_count; position += 1) {
      PSInputEvent queued = {PSInputEventKey, 0.0f, 0.0f, release.keys[position], 0};
      ps_input_push(queued);
   }

   for (int position = 0; position < release.button_count; position += 1) {
      PSInputEvent queued = {PSInputEventMouseButton, 0.0f, 0.0f, release.buttons[position], 0};
      ps_input_push(queued);
   }

   ps_input_push_modifiers(0);
}

static void ps_input_release_cursor(void) {
   CGAssociateMouseAndMouseCursorPosition(true);
   [NSCursor unhide];
}

static void ps_input_toggle_overlay(void) {
   int becoming_visible = !ps_overlay_is_visible();

   ps_overlay_set_visible(becoming_visible);

   if (becoming_visible) {
      ps_input_push_modifiers([NSEvent modifierFlags]);
      ps_input_release_cursor();
   }
}

static BOOL ps_input_imgui_wants(NSEvent *event) {
   if (!ps_overlay_is_visible()) {
      return NO;
   }

   BOOL is_keyboard = event.type == NSEventTypeKeyDown ||
                      event.type == NSEventTypeKeyUp ||
                      event.type == NSEventTypeFlagsChanged;

   if (is_keyboard) {
      // Left/Right drive the overlay's nav bar while it is up, so they must not
      // reach the game underneath as well. A live text field wants them for the
      // caret, and WantCaptureKeyboard already claims them in that case.
      BOOL is_nav_arrow = event.type != NSEventTypeFlagsChanged &&
                          (event.keyCode == 0x7B || event.keyCode == 0x7C);

      if (is_nav_arrow) {
         return YES;
      }

      return ps_input_capture_wants_keyboard() ? YES : NO;
   }

   return ps_input_capture_wants_mouse() ? YES : NO;
}

static int ps_input_event_modifiers(NSEventModifierFlags flags) {
   int modifiers = 0;

   if ((flags & NSEventModifierFlagControl) != 0) {
      modifiers |= PS_KEY_MOD_CTRL;
   }

   if ((flags & NSEventModifierFlagShift) != 0) {
      modifiers |= PS_KEY_MOD_SHIFT;
   }

   if ((flags & NSEventModifierFlagOption) != 0) {
      modifiers |= PS_KEY_MOD_ALT;
   }

   if ((flags & NSEventModifierFlagCommand) != 0) {
      modifiers |= PS_KEY_MOD_CMD;
   }

   return modifiers;
}

static void ps_input_snapshot_pasteboard(void) {
   NSString *text = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
   const char *utf8 = text != nil ? text.UTF8String : "";

   os_unfair_lock_lock(&g_clipboard_lock);
   snprintf(g_clipboard, sizeof(g_clipboard), "%s", utf8 != NULL ? utf8 : "");
   os_unfair_lock_unlock(&g_clipboard_lock);
}

// Runs on the main thread for every key press. Returns YES when the press was
// consumed: recorded for a key-binding field, or matched to a binding.
static BOOL ps_input_handle_bindings(NSEvent *event) {
   int code = (int)event.keyCode;
   int modifiers = ps_input_event_modifiers(event.modifierFlags);

   if (atomic_load(&g_key_capturing) != 0) {
      if (!event.isARepeat) {
         bool clears_binding = code == 0x33;

         atomic_store(&g_captured_key, clears_binding ? -1 : ((code << 8) | modifiers));
         atomic_store(&g_captured_ready, 1);
      }

      return YES;
   }

   bool is_paste = code == 0x09 && (modifiers & (PS_KEY_MOD_CTRL | PS_KEY_MOD_CMD)) != 0;

   if (is_paste) {
      ps_input_snapshot_pasteboard();
   }

   if (event.isARepeat) {
      return NO;
   }

   // A letter bound to a shortcut still has to go into a preset name.
   bool typing = ps_overlay_is_visible() && ps_input_capture_wants_text();

   PSShortcutKeys keys;
   keys.packed[PS_SHORTCUT_OVERLAY] = atomic_load(&g_binding_overlay);
   keys.packed[PS_SHORTCUT_EFFECTS] = atomic_load(&g_binding_effects);
   keys.packed[PS_SHORTCUT_RELOAD] = atomic_load(&g_binding_reload);
   keys.packed[PS_SHORTCUT_PREVIOUS_PRESET] = atomic_load(&g_binding_previous);
   keys.packed[PS_SHORTCUT_NEXT_PRESET] = atomic_load(&g_binding_next);
   keys.packed[PS_SHORTCUT_FPS] = atomic_load(&g_binding_fps);
   keys.packed[PS_SHORTCUT_FRAMETIME] = atomic_load(&g_binding_frametime);
   keys.packed[PS_SHORTCUT_RECORD] = atomic_load(&g_binding_record);

   switch (ps_shortcut_for_press(&keys, ps_shortcut_pack(code, modifiers), typing)) {
      case PS_SHORTCUT_OVERLAY:
         ps_input_toggle_overlay();
         return YES;

      case PS_SHORTCUT_EFFECTS:
         atomic_fetch_add(&g_effect_toggles, 1);
         return YES;

      case PS_SHORTCUT_RELOAD:
         atomic_fetch_add(&g_reloads, 1);
         return YES;

      case PS_SHORTCUT_PREVIOUS_PRESET:
         atomic_fetch_sub(&g_preset_step, 1);
         return YES;

      case PS_SHORTCUT_NEXT_PRESET:
         atomic_fetch_add(&g_preset_step, 1);
         return YES;

      case PS_SHORTCUT_FPS:
         atomic_fetch_add(&g_fps_toggles, 1);
         return YES;

      case PS_SHORTCUT_FRAMETIME:
         atomic_fetch_add(&g_frametime_toggles, 1);
         return YES;

      case PS_SHORTCUT_RECORD:
         atomic_fetch_add(&g_record_toggles, 1);
         return YES;

      default:
         return NO;
   }
}

void ps_input_set_bindings(const PSInputBindings *bindings) {
   atomic_store(&g_binding_overlay, ps_shortcut_pack(bindings->overlay.code, bindings->overlay.modifiers));
   atomic_store(&g_binding_effects, ps_shortcut_pack(bindings->effects.code, bindings->effects.modifiers));
   atomic_store(&g_binding_reload, ps_shortcut_pack(bindings->reload.code, bindings->reload.modifiers));
   atomic_store(&g_binding_previous,
                ps_shortcut_pack(bindings->previous_preset.code, bindings->previous_preset.modifiers));
   atomic_store(&g_binding_next, ps_shortcut_pack(bindings->next_preset.code, bindings->next_preset.modifiers));
   atomic_store(&g_binding_fps, ps_shortcut_pack(bindings->fps.code, bindings->fps.modifiers));
   atomic_store(&g_binding_frametime,
                ps_shortcut_pack(bindings->frametime.code, bindings->frametime.modifiers));
   atomic_store(&g_binding_record, ps_shortcut_pack(bindings->record.code, bindings->record.modifiers));
}

void ps_input_take_requests(PSInputRequests *requests) {
   requests->effect_toggles = atomic_exchange(&g_effect_toggles, 0);
   requests->reloads = atomic_exchange(&g_reloads, 0);
   requests->fps_toggles = atomic_exchange(&g_fps_toggles, 0);
   requests->frametime_toggles = atomic_exchange(&g_frametime_toggles, 0);
   requests->record_toggles = atomic_exchange(&g_record_toggles, 0);
}

void ps_input_set_key_capture(int capturing) {
   if (capturing != 0 && atomic_load(&g_key_capturing) == 0) {
      atomic_store(&g_captured_ready, 0);
   }

   atomic_store(&g_key_capturing, capturing != 0 ? 1 : 0);
}

int ps_input_take_captured_key(int *code, int *modifiers) {
   if (atomic_exchange(&g_captured_ready, 0) == 0) {
      return 0;
   }

   int packed = atomic_load(&g_captured_key);

   *code = packed < 0 ? -1 : packed >> 8;
   *modifiers = packed < 0 ? 0 : packed & 15;

   return 1;
}

int ps_input_take_preset_step(void) {
   return atomic_exchange(&g_preset_step, 0);
}

void ps_input_key_name(int code, int modifiers, char *out, size_t capacity) {
   if (capacity == 0) {
      return;
   }

   out[0] = '\0';

   if (code < 0) {
      return;
   }

   char prefix[48] = "";

   if ((modifiers & PS_KEY_MOD_CTRL) != 0) {
      strlcat(prefix, "Ctrl + ", sizeof(prefix));
   }

   if ((modifiers & PS_KEY_MOD_CMD) != 0) {
      strlcat(prefix, "Cmd + ", sizeof(prefix));
   }

   if ((modifiers & PS_KEY_MOD_SHIFT) != 0) {
      strlcat(prefix, "Shift + ", sizeof(prefix));
   }

   if ((modifiers & PS_KEY_MOD_ALT) != 0) {
      strlcat(prefix, "Option + ", sizeof(prefix));
   }

   ImGuiKey key = ps_input_map_key((unsigned short)code);

   if (key != ImGuiKey_None) {
      snprintf(out, capacity, "%s%s", prefix, ImGui::GetKeyName(key));
   } else {
      snprintf(out, capacity, "%sKey 0x%02X", prefix, code);
   }
}

const char *ps_input_clipboard_text(void) {
   os_unfair_lock_lock(&g_clipboard_lock);
   memcpy(g_clipboard_read, g_clipboard, sizeof(g_clipboard_read));
   os_unfair_lock_unlock(&g_clipboard_lock);

   return g_clipboard_read;
}

void ps_input_set_clipboard_text(const char *text) {
   if (text == NULL) {
      return;
   }

   os_unfair_lock_lock(&g_clipboard_lock);
   snprintf(g_clipboard, sizeof(g_clipboard), "%s", text);
   os_unfair_lock_unlock(&g_clipboard_lock);

   NSString *copied = [NSString stringWithUTF8String:text];

   if (copied == nil) {
      return;
   }

   dispatch_async(dispatch_get_main_queue(), ^{
      NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];

      [pasteboard clearContents];
      [pasteboard setString:copied forType:NSPasteboardTypeString];
   });
}

void ps_input_publish_capture(int wants_mouse, int wants_keyboard, int wants_text) {
   ps_input_capture_publish(wants_mouse != 0, wants_keyboard != 0, wants_text != 0);
}

static void ps_input_fx_key(uint32_t virtual_key, bool down) {
   if (virtual_key == 0 || virtual_key >= 256) {
      return;
   }

   os_unfair_lock_lock(&g_fx_input_lock);
   g_fx_input.key_pressed[virtual_key] = g_fx_input.key_pressed[virtual_key] || (down && !g_fx_input.key_down[virtual_key]);
   g_fx_input.key_down[virtual_key] = down;
   os_unfair_lock_unlock(&g_fx_input_lock);
}

static void ps_input_fx_modifiers(NSEventModifierFlags flags) {
   struct {
      uint32_t virtual_key;
      NSUInteger mask;
   } const keys[] = {
      {0x10, NSEventModifierFlagShift},    {0x11, NSEventModifierFlagControl}, {0x12, NSEventModifierFlagOption},
      {0xA0, NX_DEVICELSHIFTKEYMASK},      {0xA1, NX_DEVICERSHIFTKEYMASK},     {0xA2, NX_DEVICELCTLKEYMASK},
      {0xA3, NX_DEVICERCTLKEYMASK},        {0xA4, NX_DEVICELALTKEYMASK},       {0xA5, NX_DEVICERALTKEYMASK},
      {0x5B, NX_DEVICELCMDKEYMASK},        {0x5C, NX_DEVICERCMDKEYMASK},
   };

   for (const auto &key : keys) {
      ps_input_fx_key(key.virtual_key, (flags & key.mask) != 0);
   }
}

static void ps_input_fx_mouse(NSEvent *event) {
   NSWindow *window = event.window;
   NSSize size = window != nil ? window.contentView.bounds.size : NSZeroSize;

   if (size.width < 1.0 || size.height < 1.0) {
      return;
   }

   NSPoint location = event.locationInWindow;

   os_unfair_lock_lock(&g_fx_input_lock);
   g_fx_input.mouse_x = (float)(location.x / size.width);
   g_fx_input.mouse_y = (float)((size.height - location.y) / size.height);
   g_fx_input.mouse_delta_x += (float)(event.deltaX / size.width);
   g_fx_input.mouse_delta_y += (float)(event.deltaY / size.height);
   os_unfair_lock_unlock(&g_fx_input_lock);
}

static void ps_input_fx_button(NSInteger button, bool down) {
   if (button < 0 || button >= 5) {
      return;
   }

   os_unfair_lock_lock(&g_fx_input_lock);
   g_fx_input.mouse_pressed[button] = g_fx_input.mouse_pressed[button] || (down && !g_fx_input.mouse_down[button]);
   g_fx_input.mouse_down[button] = down;
   os_unfair_lock_unlock(&g_fx_input_lock);
}

// Presses PrismShade consumed, and typing or clicking into the overlay, stay
// away from the effects, so a toggle key never fires while a field is edited.
// Releases always pass, so no key or button stays held.
static void ps_input_fx_track(NSEvent *event, BOOL consumed) {
   BOOL overlay_takes_keys = ps_overlay_is_visible() && ps_input_capture_wants_keyboard();
   BOOL overlay_takes_mouse = ps_overlay_is_visible() && ps_input_capture_wants_mouse();

   switch (event.type) {
      case NSEventTypeKeyDown:
         if (!consumed && !overlay_takes_keys) {
            ps_input_fx_key(ps_fx_virtual_key_from_mac(event.keyCode), true);
         }
         break;

      case NSEventTypeKeyUp:
         ps_input_fx_key(ps_fx_virtual_key_from_mac(event.keyCode), false);
         break;

      case NSEventTypeFlagsChanged:
         ps_input_fx_modifiers(event.modifierFlags);
         break;

      case NSEventTypeMouseMoved:
      case NSEventTypeLeftMouseDragged:
      case NSEventTypeRightMouseDragged:
      case NSEventTypeOtherMouseDragged:
         ps_input_fx_mouse(event);
         break;

      case NSEventTypeLeftMouseDown:
      case NSEventTypeRightMouseDown:
      case NSEventTypeOtherMouseDown:
         if (!overlay_takes_mouse) {
            ps_input_fx_button(event.buttonNumber, true);
         }
         break;

      case NSEventTypeLeftMouseUp:
      case NSEventTypeRightMouseUp:
      case NSEventTypeOtherMouseUp:
         ps_input_fx_button(event.buttonNumber, false);
         break;

      case NSEventTypeScrollWheel:
         if (!overlay_takes_mouse) {
            // Lines, as for ImGui: trackpads report pixels.
            float wheel_scale = event.hasPreciseScrollingDeltas ? 0.1f : 1.0f;

            os_unfair_lock_lock(&g_fx_input_lock);
            g_fx_input.mouse_wheel_delta += (float)event.scrollingDeltaY * wheel_scale;
            os_unfair_lock_unlock(&g_fx_input_lock);
         }
         break;

      default:
         break;
   }
}

void ps_input_install(void) {
   NSEventMask mask = NSEventMaskKeyDown |
                      NSEventMaskKeyUp |
                      NSEventMaskFlagsChanged |
                      NSEventMaskMouseMoved |
                      NSEventMaskLeftMouseDown |
                      NSEventMaskLeftMouseUp |
                      NSEventMaskLeftMouseDragged |
                      NSEventMaskRightMouseDown |
                      NSEventMaskRightMouseUp |
                      NSEventMaskRightMouseDragged |
                      NSEventMaskOtherMouseDown |
                      NSEventMaskOtherMouseUp |
                      NSEventMaskOtherMouseDragged |
                      NSEventMaskScrollWheel;

   // Keys released while another app is in front never reach the overlay.
   [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidResignActiveNotification
                                                     object:nil
                                                      queue:nil
                                                 usingBlock:^(NSNotification *) {
      ps_input_release_held();
   }];

   g_input_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                           handler:^NSEvent *(NSEvent *event) {
      BOOL consumed = event.type == NSEventTypeKeyDown && ps_input_handle_bindings(event);

      ps_input_fx_track(event, consumed);

      if (consumed) {
         return nil;
      }

      if (event.type == NSEventTypeFlagsChanged) {
         ps_input_push_modifiers(event.modifierFlags);
         return ps_input_imgui_wants(event) ? nil : event;
      }

      if (!ps_overlay_is_visible()) {
         return event;
      }

      switch (event.type) {
         case NSEventTypeMouseMoved:
         case NSEventTypeLeftMouseDragged:
         case NSEventTypeRightMouseDragged:
            ps_input_push_position(event);
            break;

         case NSEventTypeLeftMouseDown:
            ps_input_push_button(event, 0, 1);
            break;

         case NSEventTypeLeftMouseUp:
            ps_input_push_button(event, 0, 0);
            break;

         case NSEventTypeRightMouseDown:
            ps_input_push_button(event, 1, 1);
            break;

         case NSEventTypeRightMouseUp:
            ps_input_push_button(event, 1, 0);
            break;

         case NSEventTypeOtherMouseDown:
            ps_input_push_button(event, 2, 1);
            break;

         case NSEventTypeOtherMouseUp:
            ps_input_push_button(event, 2, 0);
            break;

         case NSEventTypeScrollWheel: {
            PSInputEvent queued;
            queued.kind = PSInputEventWheel;
            // Trackpads report pixels and mouse wheels report lines; ImGui
            // expects lines, as in its own macOS backend.
            float wheel_scale = event.hasPreciseScrollingDeltas ? 0.1f : 1.0f;

            queued.x = (float)event.scrollingDeltaX * wheel_scale;
            queued.y = (float)event.scrollingDeltaY * wheel_scale;
            queued.index = 0;
            queued.down = 0;

            ps_input_push(queued);
            break;
         }

         case NSEventTypeKeyDown:
         case NSEventTypeKeyUp: {
            int is_down = event.type == NSEventTypeKeyDown ? 1 : 0;

            PSInputEvent queued;
            queued.kind = PSInputEventKey;
            queued.x = 0.0f;
            queued.y = 0.0f;
            queued.index = (int)ps_input_map_key(event.keyCode);
            queued.down = is_down;

            ps_input_push(queued);

            // Held keys repeat characters, as in any text field.
            if (is_down == 1) {
               ps_input_push_characters(event);
            }
            break;
         }

         default:
            break;
      }

      return ps_input_imgui_wants(event) ? nil : event;
   }];
}

void ps_input_drain(void) {
   PSInputEvent batch[kPSInputQueueCapacity];
   int count = 0;

   os_unfair_lock_lock(&g_input_lock);
   count = g_input_queue_count;
   memcpy(batch, g_input_queue, sizeof(PSInputEvent) * (size_t)count);
   g_input_queue_count = 0;
   os_unfair_lock_unlock(&g_input_lock);

   ImGuiIO &io = ImGui::GetIO();

   for (int position = 0; position < count; position += 1) {
      PSInputEvent event = batch[position];

      switch (event.kind) {
         case PSInputEventMousePos:
            io.AddMousePosEvent(event.x, event.y);
            break;

         case PSInputEventMouseButton:
            io.AddMouseButtonEvent(event.index, event.down != 0);
            break;

         case PSInputEventWheel:
            io.AddMouseWheelEvent(event.x, event.y);
            break;

         case PSInputEventKey: {
            ImGuiKey key = (ImGuiKey)event.index;

            if (key != ImGuiKey_None) {
               io.AddKeyEvent(key, event.down != 0);
            }
            break;
         }

         case PSInputEventChar:
            io.AddInputCharacter((unsigned int)event.index);
            break;

         case PSInputEventModifiers:
            io.AddKeyEvent(ImGuiMod_Shift, (event.index & 1) != 0);
            io.AddKeyEvent(ImGuiMod_Ctrl, (event.index & 2) != 0);
            io.AddKeyEvent(ImGuiMod_Alt, (event.index & 4) != 0);
            io.AddKeyEvent(ImGuiMod_Super, (event.index & 8) != 0);
            break;

         default:
            break;
      }
   }
}

void ps_input_take_fx_state(PSInputFXState *state) {
   os_unfair_lock_lock(&g_fx_input_lock);
   *state = g_fx_input;
   memset(g_fx_input.key_pressed, 0, sizeof(g_fx_input.key_pressed));
   memset(g_fx_input.mouse_pressed, 0, sizeof(g_fx_input.mouse_pressed));
   g_fx_input.mouse_delta_x = 0.0f;
   g_fx_input.mouse_delta_y = 0.0f;
   g_fx_input.mouse_wheel_delta = 0.0f;
   os_unfair_lock_unlock(&g_fx_input_lock);
}
