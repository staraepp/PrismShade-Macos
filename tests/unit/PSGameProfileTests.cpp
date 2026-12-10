#include <cstdio>
#include <cstring>
#include <string>

#include "PSGameProfile.h"

// Which profile a process gets, what each one accepts as the scene, and where its settings go.
// Everything runs on the CPU.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

bool is_named(const PSGameProfile *profile, const char *name) {
   return profile != nullptr && std::strcmp(profile->name, name) == 0;
}

std::string folder_for(const PSGameProfile *profile, const char *process) {
   char folder[160];
   ps_game_profile_settings_folder(profile, process, folder, sizeof(folder));

   return folder;
}

}  // namespace

int main() {
   expect(is_named(ps_game_profile_select("RobloxPlayer", nullptr), "roblox"), "Roblox is the profile of the Roblox player");
   expect(is_named(ps_game_profile_select("something-else", nullptr), "roblox"), "a process nothing names behaves as Roblox always has");
   expect(is_named(ps_game_profile_select(nullptr, nullptr), "roblox"), "a missing process name falls back to Roblox");
   expect(is_named(ps_game_profile_select("The Sims 4", nullptr), "sims4"), "the Sims 4 is picked by its process name");
   expect(is_named(ps_game_profile_select("The Sims 4", ""), "sims4"), "an empty override is no override");
   expect(is_named(ps_game_profile_select("The Sims 4", "roblox"), "roblox"), "an override beats the process name");
   expect(is_named(ps_game_profile_select("Blender", "generic"), "generic"), "the generic profile is picked by override");
   expect(is_named(ps_game_profile_select("Blender", "nothing-like-it"), "generic"), "an unknown override is generic");

   expect(is_named(ps_game_profile_select("The Sims 4", "game"), "sims4"), "the game loader keeps a game its own profile");
   expect(is_named(ps_game_profile_select("RobloxPlayer", "game"), "generic"), "the game loader never hands a game Roblox's profile");
   expect(is_named(ps_game_profile_select("Blender", "game"), "generic"), "the game loader gives an unknown game the generic profile");

   const PSGameProfile *roblox = ps_game_profile_select("RobloxPlayer", nullptr);
   const PSGameProfile *sims = ps_game_profile_select("The Sims 4", nullptr);
   const PSGameProfile *generic = ps_game_profile_select("Blender", "generic");

   expect(!roblox->observes_depth, "Roblox keeps its scene path and observes no depth on its own");
   expect(sims->observes_depth, "the Sims 4 hands the effects its own depth without a scene pass");
   expect(!generic->observes_depth, "an unknown game does not observe depth until a profile says so");
   expect(ps_game_profile_accepts_scene_format(roblox, PS_GAME_FORMAT_RGB10A2_UNORM), "Roblox scene is RGB10A2");
   expect(ps_game_profile_accepts_scene_format(roblox, PS_GAME_FORMAT_RGBA16_FLOAT), "Roblox scene may be RGBA16F");
   expect(!ps_game_profile_accepts_scene_format(roblox, PS_GAME_FORMAT_BGRA8_UNORM), "Roblox scene is never BGRA8");
   expect(!ps_game_profile_accepts_scene_format(sims, PS_GAME_FORMAT_BGRA8_UNORM),
          "no Sims pass is the scene: grading its BGRA8 pass hung the GPU");
   expect(!ps_game_profile_accepts_scene_format(sims, PS_GAME_FORMAT_RGB10A2_UNORM), "the Sims scene is never RGB10A2");
   expect(!ps_game_profile_accepts_scene_format(generic, PS_GAME_FORMAT_BGRA8_UNORM), "a generic game has no scene pass");
   expect(!ps_game_profile_accepts_scene_format(generic, PS_GAME_FORMAT_RGBA16_FLOAT), "a generic game has no scene pass in any format");
   expect(!ps_game_profile_accepts_scene_format(nullptr, PS_GAME_FORMAT_BGRA8_UNORM), "no profile accepts nothing");

   expect(roblox->depth_reversed && roblox->depth_measured, "Roblox depth is measured reversed-Z");
   expect(!sims->depth_measured, "the Sims depth stays unmeasured until a run measures it");

   expect(folder_for(roblox, "RobloxPlayer").empty(), "Roblox keeps the top-level settings folder");
   expect(folder_for(sims, "The Sims 4") == "games/the-sims-4", "the Sims 4 has its own settings folder");
   expect(folder_for(generic, "Some Game") == "games/some-game", "a generic game is named after its process");
   expect(folder_for(generic, "../../etc") == "games/etc", "a process name cannot climb out of the folder");
   expect(folder_for(generic, "  ") == "games/unknown", "a name with no letters is unknown");
   expect(folder_for(generic, nullptr) == "games/unknown", "a missing name is unknown");
   expect(folder_for(generic, "Game--Two!!") == "games/game-two", "dashes collapse and trail off");

   char tiny[8];
   ps_game_profile_settings_folder(sims, "The Sims 4", tiny, sizeof(tiny));
   expect(std::strlen(tiny) < sizeof(tiny), "a small buffer is still terminated");

   if (g_failures != 0) {
      std::fprintf(stderr, "%d failure(s)\n", g_failures);

      return 1;
   }

   std::puts("game profile tests passed");

   return 0;
}
