#include "PSShortcuts.h"

int ps_shortcut_pack(int code, int modifiers) {
   return code < 0 ? -1 : ((code << 8) | (modifiers & 15));
}

int ps_shortcut_for_press(const PSShortcutKeys *keys, int packed_press, bool typing) {
   bool nothing_pressed = packed_press < 0;

   if (typing || nothing_pressed) {
      return PS_SHORTCUT_NONE;
   }

   for (int shortcut = 0; shortcut < PS_SHORTCUT_COUNT; shortcut += 1) {
      if (keys->packed[shortcut] == packed_press) {
         return shortcut;
      }
   }

   return PS_SHORTCUT_NONE;
}

int ps_shortcut_conflicts(const PSShortcutKeys *keys, PSShortcutConflict *out, int capacity) {
   int written = 0;

   for (int silent = 1; silent < PS_SHORTCUT_COUNT && written < capacity; silent += 1) {
      int key = keys->packed[silent];

      if (key < 0) {
         continue;
      }

      for (int responds = 0; responds < silent; responds += 1) {
         if (keys->packed[responds] != key) {
            continue;
         }

         out[written].responds = responds;
         out[written].silent = silent;
         written += 1;
         break;
      }
   }

   return written;
}

const char *ps_shortcut_label(int shortcut) {
   switch (shortcut) {
      case PS_SHORTCUT_OVERLAY:
         return "Overlay key";
      case PS_SHORTCUT_EFFECTS:
         return "Effect toggle key";
      case PS_SHORTCUT_RELOAD:
         return "Effect reload key";
      case PS_SHORTCUT_PREVIOUS_PRESET:
         return "Previous preset key";
      case PS_SHORTCUT_NEXT_PRESET:
         return "Next preset key";
      case PS_SHORTCUT_FPS:
         return "FPS key";
      case PS_SHORTCUT_FRAMETIME:
         return "Frame time key";
      case PS_SHORTCUT_RECORD:
         return "Record key";
      default:
         return "";
   }
}
