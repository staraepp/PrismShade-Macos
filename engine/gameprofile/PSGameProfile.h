#pragma once

#include <stdbool.h>
#include <stddef.h>

// What the runtime knows about the game it is inside: which pass counts as the scene, how its
// depth is encoded, and where its settings live. Roblox is the default profile, so a process
// nothing names behaves as it always has. Everything else is opt-in, by process name or by
// PS_GAME_PROFILE, which the generic game loader sets.

// Raw MTLPixelFormat values, kept here so the table stays plain C++. PSSceneDetect.mm asserts
// that they match the Metal enum.
enum {
   PS_GAME_FORMAT_BGRA8_UNORM = 80,
   PS_GAME_FORMAT_RGB10A2_UNORM = 90,
   PS_GAME_FORMAT_RGBA16_FLOAT = 115,
};

enum {
   PS_GAME_PROFILE_MAX_SCENE_FORMATS = 4,
};

typedef struct {
   const char *name;
   // Where the game's settings live under Application Support/PrismShade. Empty keeps the
   // top-level folder Roblox has always used; a generic profile names its folder after the
   // process, see ps_game_profile_settings_folder.
   const char *settings_folder;
   bool settings_folder_follows_process;
   // Colour formats a pass may have and still be the scene. Empty means no pass ever is, so
   // the game gets colour effects on the presented image and no depth.
   unsigned long scene_color_formats[PS_GAME_PROFILE_MAX_SCENE_FORMATS];
   size_t scene_color_format_count;
   // The depth encoding the ReShade depth definitions default to for this game.
   bool depth_reversed;
   bool depth_measured;
   // Hands the effects the game's own depth texture without treating any pass as the scene: no
   // grade, no render-target swap, no encoder hook. Only for a game whose scene pass cannot be
   // graded safely, and only a stored, readable, single-sample depth attachment of a
   // drawable-sized pass is taken.
   bool observes_depth;
} PSGameProfile;

// Profile for a process: `override_name` (PS_GAME_PROFILE) wins, then the process name, then
// Roblox. An override that names no profile selects the generic one; the override "game", which
// the generic game loader sets, means "this process's own profile, else generic".
const PSGameProfile *ps_game_profile_select(const char *process_name, const char *override_name);

// The profile of this process, chosen once from getprogname and PS_GAME_PROFILE.
const PSGameProfile *ps_game_profile_active(void);

bool ps_game_profile_accepts_scene_format(const PSGameProfile *profile, unsigned long format);

// Writes the folder under Application Support/PrismShade that holds the game's configs and
// ReShade files, relative, with no leading or trailing slash; empty for the top-level folder.
void ps_game_profile_settings_folder(const PSGameProfile *profile, const char *process_name,
                                     char *out, size_t capacity);
