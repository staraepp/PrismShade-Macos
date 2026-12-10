#import <Foundation/Foundation.h>

#include "PSOverlayFonts.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "PSDiagnostics.h"
#include "PSEmbeddedFonts.h"
#include "PSFinder.h"
#include "PSFontCheck.h"
#include "PSOverlayIcons.h"

#define PS_FONTS_MAX 64
#define PS_FONT_FILE_MAX (16 * 1024 * 1024)

static const char *kDefaultFontName = "ProggyClean";

// The overlay's own typeface. It is not bundled: the launcher pulls Jua.ttf into the shared fonts folder when
// it is installed (overlay_fonts.rs), and the overlay finds it there like any font the devs add. Jua has one
// weight and only the Latin letters, so Roboto Regular fills in the glyphs it lacks.
static const char *kJuaFontName = "Jua";

// Material 3's reference typeface, bundled so the overlay still has a Material font before Jua is pulled, or
// when it cannot be; it has a Medium weight for labels.
static const char *kRobotoFontName = "Roboto";

// Roboto's em is smaller than Jua's at the same pixel height, so the fallback is drawn this much larger to
// keep its capitals the height of Jua's.
static const float kJuaFallbackScale = 1.17f;

// Jua at the same pixel height as Roboto is about a fifth wider and a sixth taller in capitals, which
// overflowed every field laid out for Roboto. Its glyphs are baked at this fraction of the size the layout
// uses; the font keeps the full size for its line height and for every size taken from it (apply_layout_sizes).
static const float kJuaGlyphScale = 0.88f;

// The pinned Jua-Regular.ttf and Roboto-Regular.ttf, per em: the hhea ascent over ascent plus descent, which is
// how ImGui scales a font to a pixel height, and the capital height. They place capitals in the line box.
static const float kJuaAscentPerEm = 0.800f;
static const float kJuaCapPerEm = 0.711f;
static const float kRobotoAscentPerEm = 0.7917f;

// The macOS interface font, read from the system rather than bundled.
static const char *kSystemFontName = "San Francisco";
static const char *kSystemFontPath = "/System/Library/Fonts/SFNS.ttf";

static PSFontEntry g_fonts[PS_FONTS_MAX];
static int g_font_count = 0;
static bool g_fonts_scanned = false;

const char *ps_fonts_directory(void) {
   static char cached[PS_FONT_PATH_MAX] = "";

   if (cached[0] == '\0') {
      snprintf(cached, sizeof(cached), "%s/fonts", ps_finder_base_directory());

      NSString *path = [NSString stringWithUTF8String:cached];

      [[NSFileManager defaultManager] createDirectoryAtPath:path
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
   }

   return cached;
}

static void add_builtin(const char *name, float native_size) {
   PSFontEntry *entry = &g_fonts[g_font_count];

   snprintf(entry->name, sizeof(entry->name), "%s", name);
   entry->path[0] = '\0';
   entry->native_size = native_size;
   entry->builtin = true;
   g_font_count += 1;
}

static bool is_font_file(NSString *file) {
   NSString *extension = file.pathExtension.lowercaseString;

   return [extension isEqualToString:@"ttf"] || [extension isEqualToString:@"otf"] ||
          [extension isEqualToString:@"ttc"];
}

// The fonts folder every game's overlay shares. A game with its own settings folder has its own fonts folder
// too, but the launcher fills this one, so a font pulled there reaches every game.
static NSString *shared_fonts_directory(void) {
   return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/PrismShade/fonts"];
}

static bool has_font_named(const char *name) {
   for (int index = 0; index < g_font_count; index += 1) {
      if (strcmp(g_fonts[index].name, name) == 0) {
         return true;
      }
   }

   return false;
}

// Adds the font files in a folder, sorted by name. A name already listed (a built-in, or the same font in
// the game's own folder) is not added again, so the nearest copy wins.
static void add_folder_fonts(NSString *directory) {
   NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];

   files = [files sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

   for (NSString *file in files) {
      if (g_font_count >= PS_FONTS_MAX) {
         break;
      }

      if (!is_font_file(file)) {
         continue;
      }

      const char *name = file.stringByDeletingPathExtension.UTF8String;

      if (has_font_named(name)) {
         continue;
      }

      PSFontEntry *entry = &g_fonts[g_font_count];

      snprintf(entry->name, sizeof(entry->name), "%s", name);
      snprintf(entry->path, sizeof(entry->path), "%s",
               [directory stringByAppendingPathComponent:file].fileSystemRepresentation);
      entry->native_size = 0.0f;
      entry->builtin = false;
      g_font_count += 1;
   }
}

void ps_fonts_rescan(void) {
   g_fonts_scanned = true;
   g_font_count = 0;

   add_builtin(kRobotoFontName, 0.0f);

   if (access(kSystemFontPath, R_OK) == 0) {
      add_builtin(kSystemFontName, 0.0f);
      snprintf(g_fonts[g_font_count - 1].path, sizeof(g_fonts[g_font_count - 1].path), "%s", kSystemFontPath);
   }

   add_builtin("Pixel Operator", 16.0f);
   add_builtin("Pixel Operator Mono", 16.0f);
   add_builtin(kDefaultFontName, 13.0f);

   NSString *own_directory = [NSString stringWithUTF8String:ps_fonts_directory()];
   NSString *shared_directory = shared_fonts_directory();

   add_folder_fonts(own_directory);

   if (![shared_directory isEqualToString:own_directory]) {
      add_folder_fonts(shared_directory);
   }
}

int ps_fonts_count(void) {
   if (!g_fonts_scanned) {
      ps_fonts_rescan();
   }

   return g_font_count;
}

const PSFontEntry *ps_fonts_entry(int index) {
   bool is_valid = index >= 0 && index < ps_fonts_count();

   return is_valid ? &g_fonts[index] : NULL;
}

const PSFontEntry *ps_fonts_find(const char *name) {
   int count = ps_fonts_count();

   for (int index = 0; index < count; index += 1) {
      if (strcmp(g_fonts[index].name, name) == 0) {
         return &g_fonts[index];
      }
   }

   return NULL;
}

static float device_pixels(const PSFontEntry *font, float size, float backing_scale) {
   float requested = size * backing_scale;
   bool is_pixel_font = font != NULL && font->native_size > 0.0f;

   if (!is_pixel_font) {
      float rounded = roundf(requested);

      return rounded < 1.0f ? 1.0f : rounded;
   }

   // Below its native size a pixel font loses whole strokes, so it stops there.
   float rounded = roundf(requested);

   return rounded < font->native_size ? font->native_size : rounded;
}

float ps_fonts_drawn_size(const PSFontEntry *font, float size, float backing_scale) {
   return device_pixels(font, size, backing_scale) / backing_scale;
}

float ps_fonts_step_size(const PSFontEntry *font, float size, float backing_scale, int direction) {
   float current = device_pixels(font, size, backing_scale);
   float next = current + (direction > 0 ? backing_scale : -backing_scale);

   return device_pixels(font, next / backing_scale, backing_scale) / backing_scale;
}

// Reads a user font into memory the atlas owns. Refuses files that are too
// large or that the rasteriser could not read safely (PSFontCheck.h), saying
// why in problem_out, so a stray or damaged file in the folder cannot reach it.
static void *read_font_file(const char *path, int *size_out, char *problem_out, size_t problem_size) {
   FILE *file = fopen(path, "rb");

   if (file == NULL) {
      snprintf(problem_out, problem_size, "the file could not be opened");
      return NULL;
   }

   fseek(file, 0, SEEK_END);
   long length = ftell(file);
   fseek(file, 0, SEEK_SET);

   bool has_plausible_length = length > 12 && length <= PS_FONT_FILE_MAX;

   if (!has_plausible_length) {
      snprintf(problem_out, problem_size, "the file is empty or larger than 16 MB");
      fclose(file);
      return NULL;
   }

   unsigned char *data = (unsigned char *)IM_ALLOC((size_t)length);
   size_t read = fread(data, 1, (size_t)length, file);

   fclose(file);

   if (read != (size_t)length) {
      snprintf(problem_out, problem_size, "the file could not be read");
      IM_FREE(data);
      return NULL;
   }

   PSFontCheck check = ps_font_check(data, (size_t)length);

   if (!check.readable) {
      snprintf(problem_out, problem_size, "%s", check.problem);
      IM_FREE(data);
      return NULL;
   }

   *size_out = (int)length;

   return data;
}

// Pixel fonts are drawn with every pixel fully on or off. At whole multiples of
// the native size that is exactly what the rasteriser produces; in between,
// its anti-aliased edge pixels would blur the font, so the coverage is
// thresholded, giving the same result as scaling the pixel grid by nearest
// neighbour. Baked lines and mouse cursors are left out of the atlas, so only
// glyphs are affected.
static void sharpen_pixel_glyphs(void) {
   ImGuiIO &io = ImGui::GetIO();
   unsigned char *pixels = NULL;
   int width = 0;
   int height = 0;

   io.Fonts->GetTexDataAsAlpha8(&pixels, &width, &height);

   if (pixels == NULL) {
      return;
   }

   size_t count = (size_t)width * (size_t)height;

   for (size_t index = 0; index < count; index += 1) {
      pixels[index] = pixels[index] >= 128 ? 255 : 0;
   }
}

// The font at the size it is baked, and the size the layout takes from it.
struct PSLayoutSize {
   ImFont *font;
   float size;
};

static PSLayoutSize g_layout_sizes[8];
static int g_layout_size_count = 0;

static bool is_jua(const PSFontEntry *font) {
   return strcmp(font->name, kJuaFontName) == 0;
}

static float jua_raster_size(float device_size) {
   return device_size * kJuaGlyphScale;
}

// Where ImGui puts the baseline of a font baked at `raster` pixels: its ascent, rounded the way the atlas
// builder rounds it. Every glyph merged into the font is placed from this line.
static float baked_baseline(float ascent_per_em, float raster) {
   return floorf(ascent_per_em * raster + 1.0f);
}

// How far Jua's glyphs move down so its capitals centre in a line box of the layout size.
static float jua_text_offset(float device_size) {
   float raster = jua_raster_size(device_size);
   float centred_baseline = (device_size + kJuaCapPerEm * raster) * 0.5f;

   return roundf(centred_baseline - baked_baseline(kJuaAscentPerEm, raster));
}

// How far the icons move down. They stand on the baseline with their ink half an em above it, so the ink
// centres in the line box when the baseline is one icon em below the top of the line. Fonts whose metrics
// are not known here keep the offset that centres the icons on Roboto's capitals.
static float icon_offset(const PSFontEntry *font, float device_size) {
   if (is_jua(font)) {
      return roundf(device_size - baked_baseline(kJuaAscentPerEm, jua_raster_size(device_size)));
   }

   if (strcmp(font->name, kRobotoFontName) == 0) {
      return roundf(device_size - baked_baseline(kRobotoAscentPerEm, device_size));
   }

   return roundf(device_size * 0.12f);
}

// Restores the layout size of the fonts baked smaller than they are laid out. ImGui sets a font's size from its
// baked size when the atlas builds, so the atlas is built first.
static void apply_layout_sizes(void) {
   unsigned char *pixels = NULL;
   int width = 0;
   int height = 0;

   ImGui::GetIO().Fonts->GetTexDataAsAlpha8(&pixels, &width, &height);

   for (int index = 0; index < g_layout_size_count; index += 1) {
      g_layout_sizes[index].font->FontSize = g_layout_sizes[index].size;
   }
}

// Roboto Regular merged into the font just added, for the characters Jua does not have. Glyphs the font
// already has are kept.
static void merge_fallback_glyphs(float device_size) {
   static const ImWchar ranges[] = {
      0x0020, 0x017F, // Basic Latin, Latin-1 Supplement, Latin Extended-A
      0x2000, 0x206F, // General Punctuation
      0x20AC, 0x20AC, // Euro sign
      0,
   };

   ImFontConfig config;
   config.MergeMode = true;
   config.PixelSnapH = true;
   config.FontDataOwnedByAtlas = false;
   config.OversampleH = 2;
   config.OversampleV = 1;
   config.SizePixels = jua_raster_size(device_size) * kJuaFallbackScale;
   config.GlyphOffset.y = jua_text_offset(device_size);

   ImGui::GetIO().Fonts->AddFontFromMemoryTTF((void *)ps_font_roboto_regular, (int)ps_font_roboto_regular_size,
                                              config.SizePixels, &config, ranges);
}

// Roboto's Latin letters and the ellipsis, which text that does not fit ends in.
static const ImWchar *roboto_ranges(void) {
   static const ImWchar ranges[] = {
      0x0020, 0x00FF, // Basic Latin and Latin-1 Supplement
      0x2026, 0x2026, // Horizontal ellipsis
      0,
   };

   return ranges;
}

static ImFont *add_font(const PSFontEntry *font, float device_size) {
   ImGuiIO &io = ImGui::GetIO();

   ImFontConfig config;
   bool is_pixel_font = font->native_size > 0.0f;

   config.SizePixels = device_size;
   config.OversampleH = is_pixel_font ? 1 : 2;
   config.OversampleV = 1;
   config.PixelSnapH = true;

   snprintf(config.Name, sizeof(config.Name), "%s, %.0fpx", font->name, (double)device_size);

   ImFont *added = NULL;

   if (strcmp(font->name, kDefaultFontName) == 0) {
      added = io.Fonts->AddFontDefault(&config);
   } else if (strcmp(font->name, kRobotoFontName) == 0) {
      config.FontDataOwnedByAtlas = false;
      added = io.Fonts->AddFontFromMemoryTTF((void *)ps_font_roboto_regular, (int)ps_font_roboto_regular_size,
                                             device_size, &config, roboto_ranges());
   } else if (strcmp(font->name, "Pixel Operator") == 0) {
      config.FontDataOwnedByAtlas = false;
      added = io.Fonts->AddFontFromMemoryTTF((void *)ps_font_pixel_operator, (int)ps_font_pixel_operator_size,
                                             device_size, &config);
   } else if (strcmp(font->name, "Pixel Operator Mono") == 0) {
      config.FontDataOwnedByAtlas = false;
      added = io.Fonts->AddFontFromMemoryTTF((void *)ps_font_pixel_operator_mono,
                                             (int)ps_font_pixel_operator_mono_size, device_size, &config);
   } else {
      int data_size = 0;
      char problem[sizeof(PSFontCheck::problem)] = "";
      void *data = read_font_file(font->path, &data_size, problem, sizeof(problem));

      if (data != NULL && is_jua(font)) {
         config.SizePixels = jua_raster_size(device_size);
         config.GlyphOffset.y = jua_text_offset(device_size);
         added = io.Fonts->AddFontFromMemoryTTF(data, data_size, config.SizePixels, &config);

         if (added != NULL) {
            merge_fallback_glyphs(device_size);

            bool has_room = g_layout_size_count < (int)(sizeof(g_layout_sizes) / sizeof(g_layout_sizes[0]));

            if (has_room) {
               g_layout_sizes[g_layout_size_count] = {added, device_size};
               g_layout_size_count += 1;
            }
         }
      } else if (data != NULL) {
         added = io.Fonts->AddFontFromMemoryTTF(data, data_size, device_size, &config);
      } else {
         char line[PS_FONT_NAME_MAX + sizeof(problem) + 32];
         snprintf(line, sizeof(line), "font '%s' refused: %s", font->name, problem);
         ps_diag_write("/tmp/prismshade_ui.txt", line);
      }
   }

   return added;
}

// The glyph ranges of the icons the overlay draws: one range per code point in kPSIconCodepoints.
static const ImWchar *icon_ranges(void) {
   static ImWchar ranges[sizeof(kPSIconCodepoints) / sizeof(kPSIconCodepoints[0]) * 2 + 1];
   static bool built = false;

   if (!built) {
      int out = 0;

      for (unsigned short codepoint : kPSIconCodepoints) {
         ranges[out] = codepoint;
         ranges[out + 1] = codepoint;
         out += 2;
      }

      ranges[out] = 0;
      built = true;
   }

   return ranges;
}

// Merges the icons into the font just added, so text in that font can carry an icon glyph.
static void merge_icons(const PSFontEntry *font, float device_size, int oversample_h) {
   ImFontConfig config;
   config.MergeMode = true;
   config.PixelSnapH = true;
   config.FontDataOwnedByAtlas = false;
   config.OversampleH = oversample_h;
   config.OversampleV = 1;

   // The icons stand on the baseline, so beside text they sit high; this centres their ink in the line.
   config.GlyphOffset.y = icon_offset(font, device_size);

   ImGui::GetIO().Fonts->AddFontFromMemoryTTF((void *)ps_font_material_icons, (int)ps_font_material_icons_size,
                                              device_size, &config, icon_ranges());
}

// The main font carries the icons merged in, so a button draws an icon glyph inline with its text.
static ImFont *add_font_with_icons(const PSFontEntry *font, float device_size) {
   ImFont *added = add_font(font, device_size);

   if (added != NULL) {
      merge_icons(font, device_size, font->native_size > 0.0f ? 1 : 2);
   }

   return added;
}

// The icons on their own, baked at the size the shell draws them.
static ImFont *add_icon_font(float device_size) {
   ImFontConfig config;
   config.SizePixels = device_size;
   config.OversampleH = 2;
   config.OversampleV = 1;
   config.FontDataOwnedByAtlas = false;

   snprintf(config.Name, sizeof(config.Name), "Material Icons, %.0fpx", (double)device_size);

   return ImGui::GetIO().Fonts->AddFontFromMemoryTTF((void *)ps_font_material_icons,
                                                     (int)ps_font_material_icons_size, device_size, &config,
                                                     icon_ranges());
}

// Roboto Medium for labels; Jua and any other font have no second weight, so labels keep the main one.
static ImFont *add_medium_font(const PSFontEntry *font, ImFont *main, float device_size) {
   if (strcmp(font->name, kRobotoFontName) != 0) {
      return main;
   }

   ImFontConfig config;
   config.SizePixels = device_size;
   config.OversampleH = 2;
   config.OversampleV = 1;
   config.PixelSnapH = true;
   config.FontDataOwnedByAtlas = false;

   snprintf(config.Name, sizeof(config.Name), "Roboto Medium, %.0fpx", (double)device_size);

   ImFont *added = ImGui::GetIO().Fonts->AddFontFromMemoryTTF(
      (void *)ps_font_roboto_medium, (int)ps_font_roboto_medium_size, device_size, &config, roboto_ranges());

   if (added == NULL) {
      return main;
   }

   merge_icons(font, device_size, 2);

   return added;
}

// Jua or Roboto at a half again the main size for page titles; other fonts keep the main one.
static ImFont *add_headline_font(const PSFontEntry *font, ImFont *main, float device_size) {
   bool is_bundled_text_font = strcmp(font->name, kJuaFontName) == 0 || strcmp(font->name, kRobotoFontName) == 0;

   if (!is_bundled_text_font) {
      return main;
   }

   ImFont *added = add_font(font, roundf(device_size * 1.5f));

   return added != NULL ? added : main;
}

PSFontSet ps_fonts_build(const char *name, float size, float osd_scale, float backing_scale) {
   ImGuiIO &io = ImGui::GetIO();

   // Fonts are rasterised in device pixels and laid out in points.
   io.Fonts->Clear();
   g_layout_size_count = 0;
   io.Fonts->Flags |= ImFontAtlasFlags_NoBakedLines | ImFontAtlasFlags_NoMouseCursors;
   io.FontGlobalScale = 1.0f / backing_scale;

   const PSFontEntry *font = ps_fonts_find(name);

   if (font == NULL) {
      char line[PS_FONT_NAME_MAX + 80];
      snprintf(line, sizeof(line), "font '%s' is not installed; using %s", name, kRobotoFontName);
      ps_diag_write("/tmp/prismshade_ui.txt", line);

      font = ps_fonts_find(kRobotoFontName);
   }

   if (font == NULL) {
      font = ps_fonts_find(kDefaultFontName);
   }

   float main_device = device_pixels(font, size, backing_scale);
   float osd_device = device_pixels(font, size * osd_scale, backing_scale);

   PSFontSet set;
   set.main = add_font_with_icons(font, main_device);
   set.osd = add_font(font, osd_device);
   set.medium = set.main != NULL ? add_medium_font(font, set.main, main_device) : NULL;
   set.headline = set.main != NULL ? add_headline_font(font, set.main, main_device) : NULL;
   set.icons = add_icon_font(roundf(main_device * 1.5f));

   bool loaded = set.main != NULL && set.osd != NULL;

   if (!loaded) {
      char line[PS_FONT_NAME_MAX + 96];
      snprintf(line, sizeof(line), "font '%s' could not be loaded; using %s", font->name, kDefaultFontName);
      ps_diag_write("/tmp/prismshade_ui.txt", line);

      io.Fonts->Clear();
      g_layout_size_count = 0;
      font = ps_fonts_find(kDefaultFontName);
      main_device = device_pixels(font, size, backing_scale);
      osd_device = device_pixels(font, size * osd_scale, backing_scale);
      set.main = add_font_with_icons(font, main_device);
      set.osd = add_font(font, osd_device);
      set.medium = set.main != NULL ? add_medium_font(font, set.main, main_device) : NULL;
      set.headline = set.main != NULL ? add_headline_font(font, set.main, main_device) : NULL;
      set.icons = add_icon_font(roundf(main_device * 1.5f));
   }

   apply_layout_sizes();

   io.FontDefault = set.main;
   set.main_points = main_device / backing_scale;

   bool is_pixel_font = font->native_size > 0.0f;

   if (is_pixel_font) {
      sharpen_pixel_glyphs();
   }

   return set;
}
