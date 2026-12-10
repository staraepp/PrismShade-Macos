#pragma once

// ReShade's OSD items are tri-state: off, always, or only while the overlay is
// open.
enum {
   PS_OSD_HIDDEN = 0,
   PS_OSD_ALWAYS = 1,
   PS_OSD_WITH_OVERLAY = 2,
};

// ReShade's clock formats: HH:mm, HH:mm:ss, and yyyy-MM-dd HH:mm:ss.
enum {
   PS_CLOCK_HOURS_MINUTES = 0,
   PS_CLOCK_HOURS_MINUTES_SECONDS = 1,
   PS_CLOCK_DATE_TIME = 2,
   PS_CLOCK_FORMAT_COUNT = 3,
};

enum {
   PS_OSD_TOP_LEFT = 0,
   PS_OSD_TOP_RIGHT = 1,
   PS_OSD_BOTTOM_LEFT = 2,
   PS_OSD_BOTTOM_RIGHT = 3,
};

// ReShade's "Global style" list, in ReShade's order, then PrismShade's Material 3 style.
enum {
   PS_STYLE_DARK = 0,
   PS_STYLE_LIGHT = 1,
   PS_STYLE_DEFAULT = 2,
   PS_STYLE_CUSTOM_SIMPLE = 3,
   PS_STYLE_CUSTOM_ADVANCED = 4,
   PS_STYLE_SOLARIZED_DARK = 5,
   PS_STYLE_SOLARIZED_LIGHT = 6,
   PS_STYLE_MATERIAL = 7,
   PS_STYLE_COUNT = 8,
};

enum {
   PS_DOCK_LEFT = 0,
   PS_DOCK_RIGHT = 1,
};

// The surface colours of the simple view's sidebar shell: neutral charcoal, a
// blue-tinted dark, or near black.
enum {
   PS_SHELL_TONE_CHARCOAL = 0,
   PS_SHELL_TONE_MIDNIGHT = 1,
   PS_SHELL_TONE_BLACK = 2,
   PS_SHELL_TONE_COUNT = 3,
};

// How the background image covers the overlay window: cropped to fill it,
// shown whole, stretched, repeated, or at its own size in the middle.
enum {
   PS_BACKGROUND_FILL = 0,
   PS_BACKGROUND_FIT = 1,
   PS_BACKGROUND_STRETCH = 2,
   PS_BACKGROUND_TILE = 3,
   PS_BACKGROUND_CENTER = 4,
   PS_BACKGROUND_FIT_COUNT = 5,
};

// Modifier bits of a key binding.
enum {
   PS_KEY_MOD_CTRL = 1,
   PS_KEY_MOD_SHIFT = 2,
   PS_KEY_MOD_ALT = 4,
   PS_KEY_MOD_CMD = 8,
};

#define PS_PREFS_FONT_NAME_MAX 96
#define PS_PREFS_MAX_COLORS 64
#define PS_PREFS_BACKGROUND_NAME_MAX 128
#define PS_PREFS_THEME_NAME_MAX 128

// A macOS virtual key code plus modifier bits. A code of -1 is unbound.
struct PSKeyBinding {
   int code;
   int modifiers;
};

// Interface preferences. They describe the overlay only, never the rendered
// image, so they live beside the configs rather than inside them and are not
// affected by config loads.
struct PSOverlayPrefs {
   char font_name[PS_PREFS_FONT_NAME_MAX];
   float font_size;
   int style_index;
   float custom_colors[PS_PREFS_MAX_COLORS][4];
   bool custom_colors_set;
   float global_alpha;
   float frame_rounding;

   // PrismShade's quick style controls, applied on top of any style: one
   // accent colour for every highlight, the window background's opacity, a
   // spacing scale, and borders around the window and every frame.
   bool accent_enabled;
   float accent_color[4];
   float window_opacity;
   float spacing_scale;
   bool borders;

   // The surfaces of the simple view's shell, one of PS_SHELL_TONE_*. It reads
   // only while the style is Default or Dark; other styles keep their own.
   int shell_tone;

   // The Material 3 style's scheme is dark or light; its seed colour is the accent.
   bool material_dark;

   // The theme last applied or saved, shown in the theme picker. The defaults
   // are the built-in "ReShade" theme.
   char theme_name[PS_PREFS_THEME_NAME_MAX];
   bool variable_editor_tabs;
   bool drag_as_slider;
   // The simple Home without the Legacy, Statistics and Log pages; false is
   // ReShade's full interface.
   bool simple_view;
   // The first-run walkthrough ran to its end or was skipped. Preferences that exist already
   // from before the walkthrough read as seen, so only a first launch opens it by itself.
   bool walkthrough_seen;
   int dock_side;
   float overlay_width;
   float variable_editor_height;
   PSKeyBinding overlay_key;
   PSKeyBinding effects_key;
   PSKeyBinding reload_key;
   PSKeyBinding previous_preset_key;
   PSKeyBinding next_preset_key;
   PSKeyBinding fps_key;
   PSKeyBinding frametime_key;
   int show_clock;
   int show_fps;
   int show_frametime;
   int show_preset_name;
   int clock_format;
   int osd_position;
   float osd_text_scale;
   float osd_text_color[4];
   // Where the OSD card was dragged, as a fraction of the screen; negative keeps osd_position's corner.
   float osd_card_x;
   float osd_card_y;

   // A file name in the backgrounds folder; empty for no image.
   char background_image[PS_PREFS_BACKGROUND_NAME_MAX];
   float background_opacity;
   int background_fit;

   // Recording: the rows a recording is scaled down to (0 keeps the presented
   // size), the most frames a second it takes (0 takes every frame), whether the
   // launcher records the game's sound beside it, and the key that starts and
   // stops it. Values outside kPSRecordingHeights and kPSRecordingRates read as
   // the defaults.
   unsigned int record_max_height;
   unsigned int record_frame_rate;
   bool record_audio;
   PSKeyBinding record_key;

   // Not persisted. Bumped whenever the style, fonts, or key bindings change so
   // the overlay rebuilds them once rather than comparing every field.
   unsigned int revision;
};

// Loaded from disk on first use. Callers edit the returned struct in place,
// call ps_overlay_prefs_changed when the change affects style, fonts, or keys,
// and call ps_overlay_prefs_save once the change is final, never every frame.
PSOverlayPrefs *ps_overlay_prefs(void);
void ps_overlay_prefs_changed(void);

// Returns every interface preference to its default and saves.
void ps_overlay_prefs_reset(void);
void ps_overlay_prefs_save(void);

// Font sizes are points at a 1x display, clamped to what the overlay can use.
float ps_overlay_prefs_clamp_font_size(float size);

// The spacing scale runs from half to twice ReShade's spacing.
float ps_overlay_prefs_clamp_spacing(float scale);

// True when any OSD item is set to show while the overlay is hidden.
bool ps_overlay_prefs_osd_always(void);
