#include "PSGameProfile.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unistd.h>

namespace {

const PSGameProfile kRoblox = {
   "roblox",
   "",
   false,
   {PS_GAME_FORMAT_RGB10A2_UNORM, PS_GAME_FORMAT_RGBA16_FLOAT},
   2,
   true,
   true,
   false,
};

// The Sims 4 draws its 3D view straight into a drawable-sized BGRA8 pass. Treating that pass as
// the scene hung the GPU within two seconds in both runs on 2026-10-10 (ADR 0049), so it names
// no scene format and gets the colour effects on the presented image that ran fine on 2026-10-09.
// It still observes the game's own depth for the depth effects (ADR 0050).
const PSGameProfile kSims4 = {
   "sims4",
   "games/the-sims-4",
   false,
   {},
   0,
   false,
   false,
   true,
};

const PSGameProfile kGeneric = {
   "generic",
   "games",
   true,
   {},
   0,
   false,
   false,
   false,
};

bool same_text(const char *left, const char *right) {
   return left != nullptr && right != nullptr && std::strcmp(left, right) == 0;
}

}  // namespace

const PSGameProfile *ps_game_profile_select(const char *process_name, const char *override_name) {
   bool has_override = override_name != nullptr && override_name[0] != '\0';
   bool is_named_game = same_text(process_name, "The Sims 4");
   bool override_is_roblox = same_text(override_name, kRoblox.name);
   bool override_is_sims4 = same_text(override_name, kSims4.name);
   bool override_is_game_loader = same_text(override_name, "game");

   if (override_is_roblox) {
      return &kRoblox;
   }

   if (override_is_sims4) {
      return &kSims4;
   }

   // The generic game loader names no game: the game it started gets its own profile when it
   // has one and the generic one when it does not, never Roblox's.
   if (override_is_game_loader) {
      return is_named_game ? &kSims4 : &kGeneric;
   }

   if (has_override) {
      return &kGeneric;
   }

   return is_named_game ? &kSims4 : &kRoblox;
}

const PSGameProfile *ps_game_profile_active(void) {
   static const PSGameProfile *active = ps_game_profile_select(getprogname(), std::getenv("PS_GAME_PROFILE"));

   return active;
}

bool ps_game_profile_accepts_scene_format(const PSGameProfile *profile, unsigned long format) {
   if (profile == nullptr) {
      return false;
   }

   for (size_t index = 0; index < profile->scene_color_format_count; index++) {
      if (profile->scene_color_formats[index] == format) {
         return true;
      }
   }

   return false;
}

void ps_game_profile_settings_folder(const PSGameProfile *profile, const char *process_name,
                                     char *out, size_t capacity) {
   if (out == nullptr || capacity == 0) {
      return;
   }

   out[0] = '\0';

   if (profile == nullptr || profile->settings_folder[0] == '\0') {
      return;
   }

   if (!profile->settings_folder_follows_process) {
      std::snprintf(out, capacity, "%s", profile->settings_folder);

      return;
   }

   // The process name as a folder: letters and digits lower-cased, anything else a dash, runs
   // of dashes collapsed, so a name can never climb out of the settings folder.
   char slug[96];
   size_t used = 0;
   const char *name = process_name != nullptr ? process_name : "";

   for (size_t index = 0; name[index] != '\0' && used + 1 < sizeof(slug); index++) {
      unsigned char letter = static_cast<unsigned char>(name[index]);
      bool is_upper = letter >= 'A' && letter <= 'Z';
      bool is_lower = letter >= 'a' && letter <= 'z';
      bool is_digit = letter >= '0' && letter <= '9';

      if (is_upper || is_lower || is_digit) {
         slug[used++] = static_cast<char>(is_upper ? letter - 'A' + 'a' : letter);
      } else if (used > 0 && slug[used - 1] != '-') {
         slug[used++] = '-';
      }
   }

   while (used > 0 && slug[used - 1] == '-') {
      used--;
   }

   slug[used] = '\0';

   std::snprintf(out, capacity, "%s/%s", profile->settings_folder, used > 0 ? slug : "unknown");
}
