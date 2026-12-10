#include "PSHeldInput.h"

void PSHeldInput::key(int key, bool down) {
   bool known = key >= 0 && key < kPSHeldKeys;

   if (known) {
      keys_[key] = down;
   }
}

void PSHeldInput::button(int button, bool down) {
   bool known = button >= 0 && button < kPSHeldButtons;

   if (known) {
      buttons_[button] = down;
   }
}

void PSHeldInput::take(PSHeldRelease &release) {
   release.key_count = 0;
   release.button_count = 0;

   for (int key = 0; key < kPSHeldKeys; key++) {
      if (keys_[key]) {
         release.keys[release.key_count] = key;
         release.key_count++;
         keys_[key] = false;
      }
   }

   for (int button = 0; button < kPSHeldButtons; button++) {
      if (buttons_[button]) {
         release.buttons[release.button_count] = button;
         release.button_count++;
         buttons_[button] = false;
      }
   }
}
