// Theme files use ReShade's [STYLE] keys as source/runtime_gui.cpp reads and
// writes them (load_config_gui, load_custom_style, save_custom_style).
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
// See third_party/reshade/LICENSE.md.

#include "PSOverlayThemeFiles.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <system_error>
#include <vector>

#include "PSFXIni.h"
#include "PSFXRuntime.h"
#include "PSFinder.h"
#include "PSOverlayTheme.h"
#include "imgui.h"

namespace fs = std::filesystem;

namespace {

const char *const kStyleSection = "STYLE";
const char *const kPrismSection = "PRISMSHADE_STYLE";

// ReShade's "Frame rounding" slider sets every rounding to one value, and
// ReShade.ini lists each of them.
const char *const kRoundingKeys[] = {
   "ChildRounding", "FrameRounding", "GrabRounding", "PopupRounding", "ScrollbarRounding", "TabRounding",
   "WindowRounding",
};

// Colour names written by ReShade builds on older Dear ImGui versions.
struct LegacyColorName {
   const char *legacy;
   int color;
};

const LegacyColorName kLegacyColorNames[] = {
   {"TabActive", ImGuiCol_TabSelected},
   {"TabUnfocused", ImGuiCol_TabDimmed},
   {"TabUnfocusedActive", ImGuiCol_TabDimmedSelected},
   {"NavHighlight", ImGuiCol_NavCursor},
};

// Custom Simple styles from four base colours, as 0xRRGGBB. The first theme
// is ReShade's own default style.
struct BuiltinTheme {
   const char *name;
   uint32_t background;
   uint32_t item_background;
   uint32_t text;
   uint32_t active;
   float rounding;
};

const BuiltinTheme kBuiltinThemes[] = {
   {"ReShade", 0, 0, 0, 0, 0.0f},
   {"Prism", 0x16131F, 0x241E33, 0xE6E1F0, 0x9B6BFF, 4.0f},
   {"Midnight", 0x0D1117, 0x161B22, 0xC9D1D9, 0x2F81F7, 3.0f},
   {"Ember", 0x1A1412, 0x2A201C, 0xEDE0D4, 0xF28C38, 3.0f},
   {"Forest", 0x111814, 0x1B2620, 0xD8E6DC, 0x4CC38A, 3.0f},
   {"Rose", 0x1C1318, 0x2B1D25, 0xF2DDE6, 0xE0607E, 4.0f},
   {"Frost", 0xF3F5F8, 0xE1E6EE, 0x1F2933, 0x3B82F6, 3.0f},
};

constexpr int kBuiltinCount = static_cast<int>(sizeof(kBuiltinThemes) / sizeof(kBuiltinThemes[0]));

std::vector<PSThemeInfo> g_themes;
bool g_scanned = false;

float clamp_float(float value, float minimum, float maximum) {
   return std::min(std::max(value, minimum), maximum);
}

// The INI reader parses "nan", which no clamp can move into range, and a NaN
// alpha or colour makes ImGui's colour conversion undefined. A theme value
// that is not a number keeps the current setting, as a missing key does.
bool are_numbers(const float *values, int count) {
   for (int index = 0; index < count; index += 1) {
      if (std::isnan(values[index])) {
         return false;
      }
   }

   return true;
}

ImVec4 rgb(uint32_t hex) {
   return ImVec4(static_cast<float>((hex >> 16) & 0xFF) / 255.0f, static_cast<float>((hex >> 8) & 0xFF) / 255.0f,
                 static_cast<float>(hex & 0xFF) / 255.0f, 1.0f);
}

void copy_colors(const ImVec4 *colors, PSOverlayPrefs *prefs) {
   for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
      prefs->custom_colors[index][0] = colors[index].x;
      prefs->custom_colors[index][1] = colors[index].y;
      prefs->custom_colors[index][2] = colors[index].z;
      prefs->custom_colors[index][3] = colors[index].w;
   }

   prefs->custom_colors_set = true;
}

void reset_quick_controls(PSOverlayPrefs *prefs) {
   prefs->accent_enabled = false;
   prefs->window_opacity = 1.0f;
   prefs->spacing_scale = 1.0f;
   prefs->borders = false;
   prefs->shell_tone = PS_SHELL_TONE_CHARCOAL;
}

void apply_builtin(const BuiltinTheme &theme, PSOverlayPrefs *prefs) {
   bool is_reshade_default = theme.active == 0;

   if (is_reshade_default) {
      prefs->style_index = PS_STYLE_DEFAULT;
   } else {
      ImVec4 colors[ImGuiCol_COUNT];

      ps_theme_simple_palette(rgb(theme.background), rgb(theme.item_background), rgb(theme.text), rgb(theme.active),
                              colors);

      // Custom Simple derives the slider grab at 24% opacity, which almost
      // vanishes on these dark item backgrounds; the grab keeps the Default
      // style's opacity instead.
      colors[ImGuiCol_SliderGrab].w = 0.784314f;
      copy_colors(colors, prefs);
      prefs->style_index = PS_STYLE_CUSTOM_SIMPLE;
   }

   prefs->global_alpha = 1.0f;
   prefs->frame_rounding = theme.rounding;
   reset_quick_controls(prefs);
}

bool is_custom_style(int style_index) {
   return style_index == PS_STYLE_CUSTOM_SIMPLE || style_index == PS_STYLE_CUSTOM_ADVANCED;
}

// ReShade reads the colours only for its custom styles; other styles ignore
// any colours left in the file.
void apply_style_section(const PSFXIni &ini, PSOverlayPrefs *prefs) {
   int32_t style_index = 0;
   bool has_style = ini.get_ints(kStyleSection, "StyleIndex", &style_index, 1);

   if (has_style && style_index >= 0 && style_index < PS_STYLE_COUNT) {
      prefs->style_index = style_index;
   }

   float alpha = 1.0f;

   if (ini.get_floats(kStyleSection, "Alpha", &alpha, 1) && are_numbers(&alpha, 1)) {
      prefs->global_alpha = clamp_float(alpha, 0.1f, 1.0f);
   }

   float rounding = 0.0f;

   if (ini.get_floats(kStyleSection, "FrameRounding", &rounding, 1) && are_numbers(&rounding, 1)) {
      prefs->frame_rounding = clamp_float(rounding, 0.0f, 12.0f);
   }

   float fps_color[4] = {0.0f, 0.0f, 0.0f, 0.0f};

   if (ini.get_floats(kStyleSection, "ColFPSText", fps_color, 4) && are_numbers(fps_color, 4)) {
      for (int channel = 0; channel < 4; channel += 1) {
         prefs->osd_text_color[channel] = clamp_float(fps_color[channel], 0.0f, 1.0f);
      }
   }

   if (!is_custom_style(prefs->style_index)) {
      return;
   }

   ImVec4 colors[ImGuiCol_COUNT];
   ps_theme_preset_colors(PS_STYLE_DEFAULT, colors);

   auto read_color = [&ini, &colors](const char *key, int color) {
      float value[4];

      if (ini.get_floats(kStyleSection, key, value, 4) && are_numbers(value, 4)) {
         colors[color] = ImVec4(value[0], value[1], value[2], value[3]);
      }
   };

   for (const LegacyColorName &legacy : kLegacyColorNames) {
      read_color(legacy.legacy, legacy.color);
   }

   for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
      read_color(ImGui::GetStyleColorName(index), index);
   }

   copy_colors(colors, prefs);
}

void apply_prism_section(const PSFXIni &ini, PSOverlayPrefs *prefs) {
   bool accent_enabled = false;

   if (ini.get_bool(kPrismSection, "UseAccentColor", accent_enabled)) {
      prefs->accent_enabled = accent_enabled;
   }

   float accent[4];

   if (ini.get_floats(kPrismSection, "AccentColor", accent, 4) && are_numbers(accent, 4)) {
      for (int channel = 0; channel < 4; channel += 1) {
         prefs->accent_color[channel] = clamp_float(accent[channel], 0.0f, 1.0f);
      }
   }

   float value = 0.0f;

   if (ini.get_floats(kPrismSection, "WindowOpacity", &value, 1) && are_numbers(&value, 1)) {
      prefs->window_opacity = clamp_float(value, 0.0f, 1.0f);
   }

   if (ini.get_floats(kPrismSection, "Spacing", &value, 1) && are_numbers(&value, 1)) {
      prefs->spacing_scale = ps_overlay_prefs_clamp_spacing(value);
   }

   bool borders = false;

   if (ini.get_bool(kPrismSection, "Borders", borders)) {
      prefs->borders = borders;
   }

   int32_t tone = 0;

   if (ini.get_ints(kPrismSection, "ShellTone", &tone, 1) && tone >= 0 && tone < PS_SHELL_TONE_COUNT) {
      prefs->shell_tone = tone;
   }

   std::string image;

   if (ini.get_string(kPrismSection, "BackgroundImage", image)) {
      std::snprintf(prefs->background_image, sizeof(prefs->background_image), "%s", image.c_str());
   }

   if (ini.get_floats(kPrismSection, "BackgroundOpacity", &value, 1) && are_numbers(&value, 1)) {
      prefs->background_opacity = clamp_float(value, 0.0f, 1.0f);
   }

   int32_t fit = 0;

   if (ini.get_ints(kPrismSection, "BackgroundFit", &fit, 1) && fit >= 0 && fit < PS_BACKGROUND_FIT_COUNT) {
      prefs->background_fit = fit;
   }
}

bool has_theme_sections(const PSFXIni &ini) {
   std::vector<std::string> sections = ini.section_names();
   bool has_style = std::find(sections.begin(), sections.end(), kStyleSection) != sections.end();
   bool has_prism = std::find(sections.begin(), sections.end(), kPrismSection) != sections.end();

   return has_style || has_prism;
}

bool is_ini_file(const fs::path &path) {
   std::string extension = path.extension().u8string();

   std::transform(extension.begin(), extension.end(), extension.begin(),
                  [](unsigned char character) { return static_cast<char>(std::tolower(character)); });

   return extension == ".ini";
}

fs::path theme_path(const std::string &name) {
   return fs::u8path(ps_themes_directory()) / fs::u8path(name + ".ini");
}

}  // namespace

const char *ps_themes_directory(void) {
   static char cached[512] = "";

   if (cached[0] == '\0') {
      std::snprintf(cached, sizeof(cached), "%s/themes", ps_finder_base_directory());

      std::error_code error;
      fs::create_directories(fs::u8path(cached), error);
   }

   return cached;
}

void ps_themes_rescan(void) {
   g_scanned = true;
   g_themes.clear();

   for (const BuiltinTheme &theme : kBuiltinThemes) {
      g_themes.push_back(PSThemeInfo{theme.name, std::string(), true});
   }

   std::error_code error;
   fs::path reshade_ini = ps_fx_support_directory() / "ReShade.ini";
   PSFXIni ini;

   if (fs::is_regular_file(reshade_ini, error) && ini.load_file(reshade_ini) && has_theme_sections(ini)) {
      g_themes.push_back(PSThemeInfo{"ReShade.ini (ReShade folder)", reshade_ini.u8string(), false});
   }

   std::vector<fs::path> files;

   for (fs::directory_iterator it(fs::u8path(ps_themes_directory()), error), end; !error && it != end;
        it.increment(error)) {
      bool is_theme_candidate = it->is_regular_file(error) && is_ini_file(it->path());

      if (is_theme_candidate) {
         files.push_back(it->path());
      }
   }

   std::sort(files.begin(), files.end());

   for (const fs::path &file : files) {
      if (ini.load_file(file) && has_theme_sections(ini)) {
         g_themes.push_back(PSThemeInfo{file.stem().u8string(), file.u8string(), false});
      }
   }
}

int ps_themes_count(void) {
   if (!g_scanned) {
      ps_themes_rescan();
   }

   return static_cast<int>(g_themes.size());
}

const PSThemeInfo *ps_themes_entry(int index) {
   bool is_listed = index >= 0 && index < ps_themes_count();

   return is_listed ? &g_themes[static_cast<size_t>(index)] : nullptr;
}

bool ps_themes_apply(int index, PSOverlayPrefs *prefs, std::string *error) {
   const PSThemeInfo *theme = ps_themes_entry(index);

   if (theme == nullptr) {
      *error = "the theme is no longer listed";
      return false;
   }

   if (theme->builtin && index < kBuiltinCount) {
      apply_builtin(kBuiltinThemes[index], prefs);
   } else {
      PSFXIni ini;

      if (!ini.load_file(fs::u8path(theme->path))) {
         *error = "the file could not be read";
         return false;
      }

      apply_style_section(ini, prefs);
      apply_prism_section(ini, prefs);
   }

   std::snprintf(prefs->theme_name, sizeof(prefs->theme_name), "%s", theme->name.c_str());

   return true;
}

bool ps_themes_is_valid_name(const std::string &name) {
   bool has_separator = name.find_first_of("/\\:") != std::string::npos;
   bool fits = name.size() + 4 < PS_PREFS_THEME_NAME_MAX;

   return !name.empty() && name[0] != '.' && !has_separator && fits;
}

bool ps_themes_file_exists(const std::string &name) {
   std::error_code error;

   return ps_themes_is_valid_name(name) && fs::exists(theme_path(name), error);
}

bool ps_themes_save(const std::string &name, const PSOverlayPrefs *prefs, std::string *error) {
   if (!ps_themes_is_valid_name(name)) {
      *error = "the name cannot be a file name";
      return false;
   }

   PSFXIni ini;
   int32_t style_index = prefs->style_index;

   ini.set_ints(kStyleSection, "StyleIndex", &style_index, 1);
   ini.set_floats(kStyleSection, "Alpha", &prefs->global_alpha, 1);
   ini.set_floats(kStyleSection, "ColFPSText", prefs->osd_text_color, 4);

   for (const char *key : kRoundingKeys) {
      ini.set_floats(kStyleSection, key, &prefs->frame_rounding, 1);
   }

   if (is_custom_style(prefs->style_index) && prefs->custom_colors_set) {
      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         ini.set_floats(kStyleSection, ImGui::GetStyleColorName(index), prefs->custom_colors[index], 4);
      }
   }

   int32_t accent_enabled = prefs->accent_enabled ? 1 : 0;
   int32_t borders = prefs->borders ? 1 : 0;
   int32_t fit = prefs->background_fit;

   ini.set_ints(kPrismSection, "UseAccentColor", &accent_enabled, 1);
   ini.set_floats(kPrismSection, "AccentColor", prefs->accent_color, 4);
   ini.set_floats(kPrismSection, "WindowOpacity", &prefs->window_opacity, 1);
   ini.set_floats(kPrismSection, "Spacing", &prefs->spacing_scale, 1);
   ini.set_ints(kPrismSection, "Borders", &borders, 1);

   int32_t tone = prefs->shell_tone;
   ini.set_ints(kPrismSection, "ShellTone", &tone, 1);
   ini.set_string(kPrismSection, "BackgroundImage", prefs->background_image);
   ini.set_floats(kPrismSection, "BackgroundOpacity", &prefs->background_opacity, 1);
   ini.set_ints(kPrismSection, "BackgroundFit", &fit, 1);

   if (!ini.save_file(theme_path(name))) {
      *error = "the file could not be written";
      return false;
   }

   return true;
}
