#pragma once

#include <stdbool.h>

// The overlay's own shortcut keys, as ReShade has them, matched to a key press on
// the main thread. Plain C types, since PSInput.mm includes <stdatomic.h>, which
// the standard containers' headers refuse.

enum PSShortcut {
   PS_SHORTCUT_NONE = -1,
   PS_SHORTCUT_OVERLAY,
   PS_SHORTCUT_EFFECTS,
   PS_SHORTCUT_RELOAD,
   PS_SHORTCUT_PREVIOUS_PRESET,
   PS_SHORTCUT_NEXT_PRESET,
   PS_SHORTCUT_FPS,
   PS_SHORTCUT_FRAMETIME,
   PS_SHORTCUT_RECORD,
   PS_SHORTCUT_COUNT,
};

// A binding packed as (code << 8) | modifiers, or -1 when unbound.
int ps_shortcut_pack(int code, int modifiers);

struct PSShortcutKeys {
   int packed[PS_SHORTCUT_COUNT];
};

// The shortcut a key press reaches: the first one bound to that key, in the order
// above, so a key given to two shortcuts only ever drives the first. None while
// text is being typed into the overlay, as in ReShade, so a letter that is also a
// shortcut can still go into a preset name.
int ps_shortcut_for_press(const PSShortcutKeys *keys, int packed_press, bool typing);

// A later shortcut sharing its key with an earlier one, which therefore never
// responds.
struct PSShortcutConflict {
   int responds;
   int silent;
};

// Every such pair, at most `capacity` of them. Returns how many were written.
int ps_shortcut_conflicts(const PSShortcutKeys *keys, PSShortcutConflict *out, int capacity);

// "Overlay key" and so on, as the Settings page labels them.
const char *ps_shortcut_label(int shortcut);
