#import <Foundation/Foundation.h>

#include "PSOverlayPrefs.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSConfig.h"
#include "PSDiagnostics.h"
#include "PSRecordingOptions.h"
#include "imgui.h"

static_assert(ImGuiCol_COUNT <= PS_PREFS_MAX_COLORS, "custom colour storage is too small");

static const float kMinimumFontSize = 6.0f;
static const float kMaximumFontSize = 64.0f;

// F8, as the overlay has always toggled on.
static const int kDefaultOverlayKey = 0x64;

// Bumped when a new interface look becomes the default, so a file written before it can be moved over once.
static const int kInterfaceRevision = 1;

static PSOverlayPrefs g_prefs;
static bool g_prefs_loaded = false;
static int g_ui_revision_seen = 0;

static void set_defaults(void) {
   memset(&g_prefs, 0, sizeof(g_prefs));

   snprintf(g_prefs.font_name, sizeof(g_prefs.font_name), "%s", "Jua");
   g_prefs.font_size = 19.0f;
   g_prefs.style_index = PS_STYLE_MATERIAL;
   g_prefs.custom_colors_set = false;
   g_prefs.global_alpha = 1.0f;
   g_prefs.frame_rounding = 0.0f;
   g_prefs.accent_enabled = false;
   g_prefs.accent_color[0] = 0.392157f;
   g_prefs.accent_color[1] = 0.588235f;
   g_prefs.accent_color[2] = 0.941176f;
   g_prefs.accent_color[3] = 1.0f;
   g_prefs.window_opacity = 1.0f;
   g_prefs.spacing_scale = 1.0f;
   g_prefs.borders = false;
   g_prefs.shell_tone = PS_SHELL_TONE_CHARCOAL;
   g_prefs.material_dark = true;
   snprintf(g_prefs.theme_name, sizeof(g_prefs.theme_name), "%s", "ReShade");
   g_prefs.variable_editor_tabs = false;
   g_prefs.drag_as_slider = true;
   g_prefs.simple_view = true;
   g_prefs.dock_side = PS_DOCK_LEFT;
   g_prefs.overlay_width = 0.0f;
   g_prefs.variable_editor_height = 200.0f;
   g_prefs.overlay_key = PSKeyBinding{kDefaultOverlayKey, 0};
   g_prefs.effects_key = PSKeyBinding{-1, 0};
   g_prefs.reload_key = PSKeyBinding{-1, 0};
   g_prefs.fps_key = PSKeyBinding{-1, 0};
   g_prefs.frametime_key = PSKeyBinding{-1, 0};
   g_prefs.previous_preset_key = PSKeyBinding{-1, 0};
   g_prefs.next_preset_key = PSKeyBinding{-1, 0};

   // ReShade's defaults: FPS only while the overlay is open, in the top right
   // corner, in pale yellow.
   g_prefs.show_clock = PS_OSD_HIDDEN;
   g_prefs.show_fps = PS_OSD_WITH_OVERLAY;
   g_prefs.show_frametime = PS_OSD_HIDDEN;
   g_prefs.show_preset_name = PS_OSD_HIDDEN;
   g_prefs.clock_format = PS_CLOCK_HOURS_MINUTES;
   g_prefs.osd_position = PS_OSD_TOP_RIGHT;
   g_prefs.osd_text_scale = 1.0f;
   g_prefs.osd_card_x = -1.0f;
   g_prefs.osd_card_y = -1.0f;
   g_prefs.osd_text_color[0] = 1.0f;
   g_prefs.osd_text_color[1] = 1.0f;
   g_prefs.osd_text_color[2] = 0.784314f;
   g_prefs.osd_text_color[3] = 1.0f;

   g_prefs.background_image[0] = '\0';
   g_prefs.background_opacity = 0.5f;
   g_prefs.background_fit = PS_BACKGROUND_FILL;

   g_prefs.record_max_height = kPSRecordingDefaultHeight;
   g_prefs.record_frame_rate = kPSRecordingDefaultRate;
   g_prefs.record_audio = true;
   g_prefs.record_key = PSKeyBinding{-1, 0};
}

static float clamp_float(float value, float minimum, float maximum) {
   if (value < minimum) {
      return minimum;
   }

   if (value > maximum) {
      return maximum;
   }

   return value;
}

float ps_overlay_prefs_clamp_font_size(float size) {
   return clamp_float(size, kMinimumFontSize, kMaximumFontSize);
}

float ps_overlay_prefs_clamp_spacing(float scale) {
   return clamp_float(scale, 0.5f, 2.0f);
}

// strtof reads "nan", which no clamp can move into range, so a value that is
// not a number keeps the current setting, as a missing key does.
static bool read_number(const char *value, float *number) {
   *number = strtof(value, NULL);

   return !isnan(*number);
}

static int osd_state(const char *value) {
   int state = atoi(value);
   bool is_known_state = state >= PS_OSD_HIDDEN && state <= PS_OSD_WITH_OVERLAY;

   return is_known_state ? state : PS_OSD_HIDDEN;
}

static PSKeyBinding parse_binding(const char *value, PSKeyBinding fallback) {
   int code = 0;
   int modifiers = 0;

   if (sscanf(value, "%d,%d", &code, &modifiers) != 2) {
      return fallback;
   }

   bool is_unbound = code < 0;
   bool is_known_code = code >= 0 && code < 128;

   if (is_unbound) {
      return PSKeyBinding{-1, 0};
   }

   if (!is_known_code) {
      return fallback;
   }

   return PSKeyBinding{code, modifiers & 15};
}

static bool parse_color(const char *value, float *out) {
   float color[4] = {};
   int parsed = sscanf(value, "%f,%f,%f,%f", &color[0], &color[1], &color[2], &color[3]);

   if (parsed != 4) {
      return false;
   }

   bool is_finite = isfinite(color[0]) && isfinite(color[1]) && isfinite(color[2]) && isfinite(color[3]);

   if (!is_finite) {
      return false;
   }

   for (int channel = 0; channel < 4; channel += 1) {
      out[channel] = clamp_float(color[channel], 0.0f, 1.0f);
   }

   return true;
}

// The configs directory is <support>/configs, so the interface file sits one
// level up beside it and never shows up in the config list.
static NSString *prefs_path(void) {
   NSString *configs = [NSString stringWithUTF8String:ps_config_directory()];

   return [[configs stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"interface.ini"];
}

// Custom colours are keyed by ImGui's colour names, so the file survives ImGui
// adding or reordering colours.
static bool apply_color_line(const char *key, const char *value) {
   bool is_color_key = strncmp(key, "color.", 6) == 0;

   if (!is_color_key) {
      return false;
   }

   const char *name = key + 6;

   for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
      if (strcmp(ImGui::GetStyleColorName(index), name) == 0) {
         g_prefs.custom_colors_set |= parse_color(value, g_prefs.custom_colors[index]);
      }
   }

   return true;
}

// Unknown keys, including those of earlier interface layouts, are ignored.
static void apply_line(const char *key, const char *value) {
   if (apply_color_line(key, value)) {
      return;
   }

   float number = 0.0f;

   if (strcmp(key, "font_name") == 0) {
      snprintf(g_prefs.font_name, sizeof(g_prefs.font_name), "%s", value);
   } else if (strcmp(key, "font_size") == 0 && read_number(value, &number)) {
      g_prefs.font_size = ps_overlay_prefs_clamp_font_size(number);
   } else if (strcmp(key, "style_index") == 0) {
      int style = atoi(value);
      bool is_known_style = style >= 0 && style < PS_STYLE_COUNT;
      g_prefs.style_index = is_known_style ? style : PS_STYLE_MATERIAL;
   } else if (strcmp(key, "global_alpha") == 0 && read_number(value, &number)) {
      g_prefs.global_alpha = clamp_float(number, 0.1f, 1.0f);
   } else if (strcmp(key, "frame_rounding") == 0 && read_number(value, &number)) {
      g_prefs.frame_rounding = clamp_float(number, 0.0f, 12.0f);
   } else if (strcmp(key, "accent_enabled") == 0) {
      g_prefs.accent_enabled = strcmp(value, "1") == 0;
   } else if (strcmp(key, "accent_color") == 0) {
      parse_color(value, g_prefs.accent_color);
   } else if (strcmp(key, "window_opacity") == 0 && read_number(value, &number)) {
      g_prefs.window_opacity = clamp_float(number, 0.0f, 1.0f);
   } else if (strcmp(key, "spacing_scale") == 0 && read_number(value, &number)) {
      g_prefs.spacing_scale = ps_overlay_prefs_clamp_spacing(number);
   } else if (strcmp(key, "borders") == 0) {
      g_prefs.borders = strcmp(value, "1") == 0;
   } else if (strcmp(key, "shell_tone") == 0) {
      int tone = atoi(value);
      g_prefs.shell_tone = tone >= 0 && tone < PS_SHELL_TONE_COUNT ? tone : PS_SHELL_TONE_CHARCOAL;
   } else if (strcmp(key, "material_dark") == 0) {
      g_prefs.material_dark = strcmp(value, "1") == 0;
   } else if (strcmp(key, "ui_revision") == 0) {
      g_ui_revision_seen = atoi(value);
   } else if (strcmp(key, "theme_name") == 0) {
      snprintf(g_prefs.theme_name, sizeof(g_prefs.theme_name), "%s", value);
   } else if (strcmp(key, "variable_editor_tabs") == 0) {
      g_prefs.variable_editor_tabs = strcmp(value, "1") == 0;
   } else if (strcmp(key, "drag_as_slider") == 0) {
      g_prefs.drag_as_slider = strcmp(value, "1") == 0;
   } else if (strcmp(key, "simple_view") == 0) {
      g_prefs.simple_view = strcmp(value, "1") == 0;
   } else if (strcmp(key, "walkthrough_seen") == 0) {
      g_prefs.walkthrough_seen = strcmp(value, "1") == 0;
   } else if (strcmp(key, "dock_side") == 0) {
      g_prefs.dock_side = atoi(value) == PS_DOCK_RIGHT ? PS_DOCK_RIGHT : PS_DOCK_LEFT;
   } else if (strcmp(key, "overlay_width") == 0 && read_number(value, &number)) {
      g_prefs.overlay_width = clamp_float(number, 0.0f, 100000.0f);
   } else if (strcmp(key, "variable_editor_height") == 0 && read_number(value, &number)) {
      g_prefs.variable_editor_height = clamp_float(number, 0.0f, 100000.0f);
   } else if (strcmp(key, "overlay_key") == 0) {
      g_prefs.overlay_key = parse_binding(value, g_prefs.overlay_key);
   } else if (strcmp(key, "effects_key") == 0) {
      g_prefs.effects_key = parse_binding(value, g_prefs.effects_key);
   } else if (strcmp(key, "reload_key") == 0) {
      g_prefs.reload_key = parse_binding(value, g_prefs.reload_key);
   } else if (strcmp(key, "fps_key") == 0) {
      g_prefs.fps_key = parse_binding(value, g_prefs.fps_key);
   } else if (strcmp(key, "frametime_key") == 0) {
      g_prefs.frametime_key = parse_binding(value, g_prefs.frametime_key);
   } else if (strcmp(key, "clock_format") == 0) {
      int format = atoi(value);
      bool is_known_format = format >= 0 && format < PS_CLOCK_FORMAT_COUNT;
      g_prefs.clock_format = is_known_format ? format : PS_CLOCK_HOURS_MINUTES;
   } else if (strcmp(key, "previous_preset_key") == 0) {
      g_prefs.previous_preset_key = parse_binding(value, g_prefs.previous_preset_key);
   } else if (strcmp(key, "next_preset_key") == 0) {
      g_prefs.next_preset_key = parse_binding(value, g_prefs.next_preset_key);
   } else if (strcmp(key, "show_clock") == 0) {
      g_prefs.show_clock = osd_state(value);
   } else if (strcmp(key, "show_fps") == 0) {
      g_prefs.show_fps = osd_state(value);
   } else if (strcmp(key, "show_frametime") == 0) {
      g_prefs.show_frametime = osd_state(value);
   } else if (strcmp(key, "show_preset_name") == 0) {
      g_prefs.show_preset_name = osd_state(value);
   } else if (strcmp(key, "osd_position") == 0) {
      int position = atoi(value);
      bool is_known_position = position >= PS_OSD_TOP_LEFT && position <= PS_OSD_BOTTOM_RIGHT;
      g_prefs.osd_position = is_known_position ? position : PS_OSD_TOP_RIGHT;
   } else if (strcmp(key, "osd_text_scale") == 0 && read_number(value, &number)) {
      g_prefs.osd_text_scale = clamp_float(number, 0.2f, 4.0f);
   } else if (strcmp(key, "osd_card_x") == 0 && read_number(value, &number)) {
      g_prefs.osd_card_x = number < 0.0f ? -1.0f : clamp_float(number, 0.0f, 1.0f);
   } else if (strcmp(key, "osd_card_y") == 0 && read_number(value, &number)) {
      g_prefs.osd_card_y = number < 0.0f ? -1.0f : clamp_float(number, 0.0f, 1.0f);
   } else if (strcmp(key, "osd_text_color") == 0) {
      parse_color(value, g_prefs.osd_text_color);
   } else if (strcmp(key, "background_image") == 0) {
      snprintf(g_prefs.background_image, sizeof(g_prefs.background_image), "%s", value);
   } else if (strcmp(key, "background_opacity") == 0 && read_number(value, &number)) {
      g_prefs.background_opacity = clamp_float(number, 0.0f, 1.0f);
   } else if (strcmp(key, "background_fit") == 0) {
      int fit = atoi(value);
      bool is_known_fit = fit >= 0 && fit < PS_BACKGROUND_FIT_COUNT;
      g_prefs.background_fit = is_known_fit ? fit : PS_BACKGROUND_FILL;
   } else if (strcmp(key, "record_max_height") == 0) {
      unsigned int height = (unsigned int)strtoul(value, NULL, 10);
      g_prefs.record_max_height = kPSRecordingHeights[ps_recording_height_index(height)].value;
   } else if (strcmp(key, "record_frame_rate") == 0) {
      unsigned int rate = (unsigned int)strtoul(value, NULL, 10);
      g_prefs.record_frame_rate = kPSRecordingRates[ps_recording_rate_index(rate)].value;
   } else if (strcmp(key, "record_audio") == 0) {
      g_prefs.record_audio = strcmp(value, "1") == 0;
   } else if (strcmp(key, "record_key") == 0) {
      g_prefs.record_key = parse_binding(value, g_prefs.record_key);
   }
}

// A file from before the Material 3 look keeps the ReShade look only if the devs chose another style or
// theme themselves. The stock ReShade style and the old default font were never a choice, so they move to
// Material 3 and Jua. Anything the devs set (a custom style, Solarized, their own font) stays. Saved custom
// colours do not count: the stock style never draws them, and they stay saved for the Custom styles.
static void migrate_interface_look(void) {
   if (g_ui_revision_seen >= kInterfaceRevision) {
      return;
   }

   bool kept_stock_style = g_prefs.style_index == PS_STYLE_DEFAULT;
   bool kept_stock_font = strcmp(g_prefs.font_name, "San Francisco") == 0;

   if (kept_stock_style) {
      g_prefs.style_index = PS_STYLE_MATERIAL;
   }

   if (kept_stock_style && kept_stock_font) {
      snprintf(g_prefs.font_name, sizeof(g_prefs.font_name), "%s", "Jua");
   }

   g_ui_revision_seen = kInterfaceRevision;
}

static void load_prefs(void) {
   g_prefs_loaded = true;
   set_defaults();

   FILE *file = fopen(prefs_path().fileSystemRepresentation, "r");

   if (file == NULL) {
      return;
   }

   g_prefs.walkthrough_seen = true;

   char line[256];

   while (fgets(line, sizeof(line), file) != NULL) {
      char *separator = strchr(line, '=');

      if (separator == NULL) {
         continue;
      }

      *separator = '\0';
      char *value = separator + 1;
      value[strcspn(value, "\r\n")] = '\0';

      apply_line(line, value);
   }

   fclose(file);

   migrate_interface_look();
}

PSOverlayPrefs *ps_overlay_prefs(void) {
   if (!g_prefs_loaded) {
      load_prefs();
   }

   return &g_prefs;
}

void ps_overlay_prefs_changed(void) {
   g_prefs.revision += 1;
}

void ps_overlay_prefs_reset(void) {
   unsigned int revision = g_prefs.revision;
   bool walkthrough_seen = g_prefs.walkthrough_seen;

   set_defaults();
   g_prefs.revision = revision + 1;
   g_prefs.walkthrough_seen = walkthrough_seen;
   ps_overlay_prefs_save();
}

static void write_binding(FILE *file, const char *key, PSKeyBinding binding) {
   fprintf(file, "%s=%d,%d\n", key, binding.code, binding.modifiers);
}

static void write_color(FILE *file, const char *key, const float *color) {
   fprintf(file, "%s=%.4f,%.4f,%.4f,%.4f\n", key, (double)color[0], (double)color[1], (double)color[2],
           (double)color[3]);
}

void ps_overlay_prefs_save(void) {
   NSString *path = prefs_path();
   NSString *directory = [path stringByDeletingLastPathComponent];

   [[NSFileManager defaultManager] createDirectoryAtPath:directory
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];

   FILE *file = fopen(path.fileSystemRepresentation, "w");

   if (file == NULL) {
      ps_diag_write("/tmp/prismshade_ui.txt", "interface preferences could not be written");
      return;
   }

   fprintf(file, "font_name=%s\n", g_prefs.font_name);
   fprintf(file, "font_size=%.1f\n", (double)g_prefs.font_size);
   fprintf(file, "style_index=%d\n", g_prefs.style_index);
   fprintf(file, "global_alpha=%.3f\n", (double)g_prefs.global_alpha);
   fprintf(file, "frame_rounding=%.1f\n", (double)g_prefs.frame_rounding);
   fprintf(file, "accent_enabled=%d\n", g_prefs.accent_enabled ? 1 : 0);
   write_color(file, "accent_color", g_prefs.accent_color);
   fprintf(file, "window_opacity=%.2f\n", (double)g_prefs.window_opacity);
   fprintf(file, "spacing_scale=%.2f\n", (double)g_prefs.spacing_scale);
   fprintf(file, "borders=%d\n", g_prefs.borders ? 1 : 0);
   fprintf(file, "shell_tone=%d\n", g_prefs.shell_tone);
   fprintf(file, "material_dark=%d\n", g_prefs.material_dark ? 1 : 0);
   fprintf(file, "ui_revision=%d\n", kInterfaceRevision);
   fprintf(file, "theme_name=%s\n", g_prefs.theme_name);
   fprintf(file, "variable_editor_tabs=%d\n", g_prefs.variable_editor_tabs ? 1 : 0);
   fprintf(file, "drag_as_slider=%d\n", g_prefs.drag_as_slider ? 1 : 0);
   fprintf(file, "simple_view=%d\n", g_prefs.simple_view ? 1 : 0);
   fprintf(file, "walkthrough_seen=%d\n", g_prefs.walkthrough_seen ? 1 : 0);
   fprintf(file, "dock_side=%d\n", g_prefs.dock_side);
   fprintf(file, "overlay_width=%.1f\n", (double)g_prefs.overlay_width);
   fprintf(file, "variable_editor_height=%.1f\n", (double)g_prefs.variable_editor_height);
   write_binding(file, "overlay_key", g_prefs.overlay_key);
   write_binding(file, "effects_key", g_prefs.effects_key);
   write_binding(file, "reload_key", g_prefs.reload_key);
   write_binding(file, "fps_key", g_prefs.fps_key);
   write_binding(file, "frametime_key", g_prefs.frametime_key);
   write_binding(file, "previous_preset_key", g_prefs.previous_preset_key);
   write_binding(file, "next_preset_key", g_prefs.next_preset_key);
   fprintf(file, "show_clock=%d\n", g_prefs.show_clock);
   fprintf(file, "show_fps=%d\n", g_prefs.show_fps);
   fprintf(file, "show_frametime=%d\n", g_prefs.show_frametime);
   fprintf(file, "show_preset_name=%d\n", g_prefs.show_preset_name);
   fprintf(file, "clock_format=%d\n", g_prefs.clock_format);
   fprintf(file, "osd_position=%d\n", g_prefs.osd_position);
   fprintf(file, "osd_text_scale=%.2f\n", (double)g_prefs.osd_text_scale);
   fprintf(file, "osd_card_x=%.4f\n", (double)g_prefs.osd_card_x);
   fprintf(file, "osd_card_y=%.4f\n", (double)g_prefs.osd_card_y);
   write_color(file, "osd_text_color", g_prefs.osd_text_color);
   fprintf(file, "background_image=%s\n", g_prefs.background_image);
   fprintf(file, "background_opacity=%.2f\n", (double)g_prefs.background_opacity);
   fprintf(file, "background_fit=%d\n", g_prefs.background_fit);
   fprintf(file, "record_max_height=%u\n", g_prefs.record_max_height);
   fprintf(file, "record_frame_rate=%u\n", g_prefs.record_frame_rate);
   fprintf(file, "record_audio=%d\n", g_prefs.record_audio ? 1 : 0);
   write_binding(file, "record_key", g_prefs.record_key);

   if (g_prefs.custom_colors_set) {
      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         char key[64];
         snprintf(key, sizeof(key), "color.%s", ImGui::GetStyleColorName(index));
         write_color(file, key, g_prefs.custom_colors[index]);
      }
   }

   fclose(file);
}

bool ps_overlay_prefs_osd_always(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();

   bool clock_always = prefs->show_clock == PS_OSD_ALWAYS;
   bool fps_always = prefs->show_fps == PS_OSD_ALWAYS;
   bool frametime_always = prefs->show_frametime == PS_OSD_ALWAYS;
   bool preset_always = prefs->show_preset_name == PS_OSD_ALWAYS;

   return clock_always || fps_always || frametime_always || preset_always;
}
