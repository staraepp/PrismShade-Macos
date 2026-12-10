#pragma once

#include "imgui.h"

#define PS_FONT_NAME_MAX 96
#define PS_FONT_PATH_MAX 512

// A font the overlay can use. Pixel fonts have a native size, the smallest
// they draw at, and are drawn with hard pixel edges at every size; other fonts
// have a native size of zero and are anti-aliased.
struct PSFontEntry {
   char name[PS_FONT_NAME_MAX];
   char path[PS_FONT_PATH_MAX];
   float native_size;
   bool builtin;
};

// The fonts the atlas was last built with. `medium` is the heavier weight Material 3 labels use: Roboto
// Medium when Roboto is the font, the main font otherwise; `headline` is Roboto at a half again the main size
// for page titles, and the main font for any other font. `icons` draws the Material Icons glyphs at
// the 24 dp size of the shell's icons (a half again the main size); the main font carries the same
// glyphs merged in at its own size, for icons inside a line of text.
struct PSFontSet {
   ImFont *main;
   ImFont *medium;
   ImFont *headline;
   ImFont *icons;
   ImFont *osd;
   float main_points;
};

// Built-in fonts first, then .ttf, .otf, and .ttc files from the fonts folder
// inside the base folder. Scans on first use; ps_fonts_rescan refreshes.
int ps_fonts_count(void);
const PSFontEntry *ps_fonts_entry(int index);
const PSFontEntry *ps_fonts_find(const char *name);
void ps_fonts_rescan(void);
const char *ps_fonts_directory(void);

// The size, in points, a font is actually drawn at when asked for size: a
// whole number of device pixels, and never below a pixel font's native size.
float ps_fonts_drawn_size(const PSFontEntry *font, float size, float backing_scale);

// The drawn size one point up (direction > 0) or down (direction < 0).
float ps_fonts_step_size(const PSFontEntry *font, float size, float backing_scale, int direction);

// Clears the atlas and adds the main and OSD fonts. A font file that cannot be
// read falls back to the default font and logs why.
PSFontSet ps_fonts_build(const char *name, float size, float osd_scale, float backing_scale);
