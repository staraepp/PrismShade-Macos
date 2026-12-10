#pragma once

#include <string>

#include "PSOverlayPrefs.h"

// A theme is the overlay's look, stored the way ReShade stores it: the [STYLE]
// keys of ReShade.ini (StyleIndex, the custom colours by ImGui colour name,
// Alpha, FrameRounding, ColFPSText), plus a [PRISMSHADE_STYLE] section for the
// quick style controls and the background image. A ReShade.ini copied from
// Windows is therefore a theme as it is. Fonts are not part of a theme.
//
// The list holds PrismShade's built-in themes, then ReShade.ini from the
// ReShade folder when it has a [STYLE] section, then every .ini file in the
// themes folder inside the base folder that has either section.
struct PSThemeInfo {
   std::string name;
   std::string path;
   bool builtin;
};

const char *ps_themes_directory(void);
void ps_themes_rescan(void);
int ps_themes_count(void);
const PSThemeInfo *ps_themes_entry(int index);

// Applies a theme to prefs. Keys a theme file does not have keep their value;
// built-in themes set every style value they cover, quick controls included.
// Returns false with the reason when the file cannot be read.
bool ps_themes_apply(int index, PSOverlayPrefs *prefs, std::string *error);

// Writes the current look to <themes folder>/<name>.ini.
bool ps_themes_save(const std::string &name, const PSOverlayPrefs *prefs, std::string *error);

// True when <themes folder>/<name>.ini already exists.
bool ps_themes_file_exists(const std::string &name);

// True when name can be a theme file name: not empty, no path separators,
// and not starting with a dot.
bool ps_themes_is_valid_name(const std::string &name);
