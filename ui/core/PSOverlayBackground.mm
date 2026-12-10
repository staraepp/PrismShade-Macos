#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "PSOverlayBackground.h"

#include <math.h>
#include <os/lock.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSDiagnostics.h"
#include "PSFinder.h"
#include "PSGpuCaps.h"
#include "PSOverlayPrefs.h"
#include "stb_image.h"
#include "stb_image_resize2.h"

#define PS_BACKGROUNDS_MAX 128

// Larger files are refused before decoding, and larger images are scaled down
// once decoded: the overlay never draws a background bigger than the screen.
static const long kMaximumFileBytes = 64L * 1024L * 1024L;
static const int kMaximumSide = 4096;

// Tiling a tiny image would emit a quad per tile; past this count the tiles
// are drawn larger instead.
static const int kMaximumTiles = 4096;

static char g_names[PS_BACKGROUNDS_MAX][PS_PREFS_BACKGROUND_NAME_MAX];
static int g_count = 0;
static bool g_scanned = false;

// Written by the decoding queue and read by the overlay, under g_lock.
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static id<MTLTexture> g_texture = nil;
static char g_error[256] = "";
static unsigned int g_generation = 0;

// Overlay thread only. The texture drawn this frame stays referenced until the
// next frame, so a load finishing between drawing and encoding cannot free it.
static char g_requested[PS_PREFS_BACKGROUND_NAME_MAX] = "";
static bool g_requested_once = false;
static id<MTLTexture> g_frame_texture = nil;

const char *ps_backgrounds_directory(void) {
   static char cached[512] = "";

   if (cached[0] == '\0') {
      snprintf(cached, sizeof(cached), "%s/backgrounds", ps_finder_base_directory());

      NSString *path = [NSString stringWithUTF8String:cached];

      [[NSFileManager defaultManager] createDirectoryAtPath:path
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
   }

   return cached;
}

static bool is_image_file(NSString *file) {
   NSString *extension = file.pathExtension.lowercaseString;
   NSArray<NSString *> *extensions = @[@"png", @"jpg", @"jpeg", @"bmp", @"tga", @"gif"];

   return [extensions containsObject:extension];
}

void ps_backgrounds_rescan(void) {
   g_scanned = true;
   g_count = 0;

   NSString *directory = [NSString stringWithUTF8String:ps_backgrounds_directory()];
   NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];

   files = [files sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

   for (NSString *file in files) {
      bool fits = strlen(file.UTF8String) < PS_PREFS_BACKGROUND_NAME_MAX;
      bool is_visible = ![file hasPrefix:@"."];

      if (g_count >= PS_BACKGROUNDS_MAX) {
         break;
      }

      if (!fits || !is_visible || !is_image_file(file)) {
         continue;
      }

      snprintf(g_names[g_count], sizeof(g_names[g_count]), "%s", file.UTF8String);
      g_count += 1;
   }
}

int ps_backgrounds_count(void) {
   if (!g_scanned) {
      ps_backgrounds_rescan();
   }

   return g_count;
}

const char *ps_backgrounds_name(int index) {
   bool is_listed = index >= 0 && index < ps_backgrounds_count();

   return is_listed ? g_names[index] : "";
}

static void publish(unsigned int generation, id<MTLTexture> texture, const char *error) {
   os_unfair_lock_lock(&g_lock);

   if (generation == g_generation) {
      g_texture = texture;
      snprintf(g_error, sizeof(g_error), "%s", error);
   }

   os_unfair_lock_unlock(&g_lock);
}

static bool read_file(const char *path, unsigned char **data_out, long *length_out, const char **error_out) {
   FILE *file = fopen(path, "rb");

   if (file == NULL) {
      *error_out = "the file could not be opened";
      return false;
   }

   fseek(file, 0, SEEK_END);
   long length = ftell(file);
   fseek(file, 0, SEEK_SET);

   bool has_plausible_length = length > 0 && length <= kMaximumFileBytes;

   if (!has_plausible_length) {
      fclose(file);
      *error_out = "the file is empty or larger than 64 MB";
      return false;
   }

   unsigned char *data = (unsigned char *)malloc((size_t)length);
   size_t read = data != NULL ? fread(data, 1, (size_t)length, file) : 0;

   fclose(file);

   if (read != (size_t)length) {
      free(data);
      *error_out = "the file could not be read";
      return false;
   }

   *data_out = data;
   *length_out = length;

   return true;
}

static id<MTLTexture> upload(id<MTLDevice> device, const unsigned char *pixels, int width, int height) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                         width:(NSUInteger)width
                                                        height:(NSUInteger)height
                                                     mipmapped:NO];

   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = ps_cpu_written_texture_storage(device);

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];

   if (texture == nil) {
      return nil;
   }

   [texture replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)width, (NSUInteger)height)
              mipmapLevel:0
                withBytes:pixels
              bytesPerRow:(NSUInteger)width * 4];

   return texture;
}

static void load(id<MTLDevice> device, NSString *path, unsigned int generation) {
   unsigned char *data = NULL;
   long length = 0;
   const char *error = NULL;

   if (!read_file(path.fileSystemRepresentation, &data, &length, &error)) {
      publish(generation, nil, error);
      return;
   }

   int width = 0;
   int height = 0;
   int channels = 0;
   unsigned char *pixels = stbi_load_from_memory(data, (int)length, &width, &height, &channels, 4);

   free(data);

   if (pixels == NULL) {
      publish(generation, nil, "the file is not a supported image");
      return;
   }

   int longest = width > height ? width : height;

   if (longest > kMaximumSide) {
      double scale = (double)kMaximumSide / (double)longest;
      int scaled_width = (int)fmax(1.0, round(width * scale));
      int scaled_height = (int)fmax(1.0, round(height * scale));
      unsigned char *scaled = stbir_resize_uint8_srgb(pixels, width, height, 0, NULL, scaled_width, scaled_height,
                                                      0, STBIR_RGBA);

      if (scaled != NULL) {
         stbi_image_free(pixels);
         pixels = scaled;
         width = scaled_width;
         height = scaled_height;
      }
   }

   id<MTLTexture> texture = upload(device, pixels, width, height);

   // stb_image and stb_image_resize both allocate with malloc.
   free(pixels);
   publish(generation, texture, texture != nil ? "" : "the image texture could not be created");

   char line[256];
   snprintf(line, sizeof(line), "background %s %dx%d %s", path.lastPathComponent.UTF8String, width, height,
            texture != nil ? "loaded" : "failed");
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

void ps_background_request(void *device_ref, const char *name) {
   bool unchanged = g_requested_once && strcmp(name, g_requested) == 0;

   if (unchanged || device_ref == NULL) {
      return;
   }

   g_requested_once = true;
   snprintf(g_requested, sizeof(g_requested), "%s", name);

   os_unfair_lock_lock(&g_lock);
   g_generation += 1;
   unsigned int generation = g_generation;
   g_texture = nil;
   g_error[0] = '\0';
   os_unfair_lock_unlock(&g_lock);

   bool is_file_name = name[0] != '.' && strchr(name, '/') == NULL;

   if (name[0] == '\0') {
      return;
   }

   if (!is_file_name) {
      publish(generation, nil, "the name is not a file in the backgrounds folder");
      return;
   }

   id<MTLDevice> device = (__bridge id<MTLDevice>)device_ref;
   NSString *directory = [NSString stringWithUTF8String:ps_backgrounds_directory()];
   NSString *path = [directory stringByAppendingPathComponent:[NSString stringWithUTF8String:name]];

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      @autoreleasepool {
         load(device, path, generation);
      }
   });
}

const char *ps_background_error(void) {
   static char copy[sizeof(g_error)];

   os_unfair_lock_lock(&g_lock);
   snprintf(copy, sizeof(copy), "%s", g_error);
   os_unfair_lock_unlock(&g_lock);

   return copy;
}

static void draw_tiles(ImDrawList *draw_list, ImTextureID texture_id, ImVec2 minimum, ImVec2 maximum, ImVec2 tile,
                       ImU32 color) {
   float columns = ceilf((maximum.x - minimum.x) / tile.x);
   float rows = ceilf((maximum.y - minimum.y) / tile.y);
   float count = columns * rows;

   if (count > (float)kMaximumTiles) {
      float enlarge = sqrtf(count / (float)kMaximumTiles);

      tile = ImVec2(tile.x * enlarge, tile.y * enlarge);
   }

   for (float y = minimum.y; y < maximum.y; y += tile.y) {
      for (float x = minimum.x; x < maximum.x; x += tile.x) {
         draw_list->AddImage(texture_id, ImVec2(x, y), ImVec2(x + tile.x, y + tile.y), ImVec2(0.0f, 0.0f),
                             ImVec2(1.0f, 1.0f), color);
      }
   }
}

void ps_background_draw(ImDrawList *draw_list, ImVec2 minimum, ImVec2 maximum, int fit, float opacity) {
   os_unfair_lock_lock(&g_lock);
   g_frame_texture = g_texture;
   os_unfair_lock_unlock(&g_lock);

   float alpha = opacity * ImGui::GetStyle().Alpha;
   bool has_area = maximum.x > minimum.x && maximum.y > minimum.y;

   if (g_frame_texture == nil || alpha <= 0.0f || !has_area) {
      return;
   }

   ImTextureID texture_id = (ImTextureID)(intptr_t)(__bridge void *)g_frame_texture;
   ImU32 color = ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, alpha > 1.0f ? 1.0f : alpha));

   // One image pixel per display pixel for the modes that keep the image's
   // own size.
   float density = ImGui::GetIO().DisplayFramebufferScale.x > 0.0f ? ImGui::GetIO().DisplayFramebufferScale.x : 1.0f;
   ImVec2 image = ImVec2((float)g_frame_texture.width / density, (float)g_frame_texture.height / density);
   ImVec2 area = ImVec2(maximum.x - minimum.x, maximum.y - minimum.y);
   ImVec2 center = ImVec2((minimum.x + maximum.x) * 0.5f, (minimum.y + maximum.y) * 0.5f);

   draw_list->PushClipRect(minimum, maximum, true);

   if (fit == PS_BACKGROUND_STRETCH) {
      draw_list->AddImage(texture_id, minimum, maximum, ImVec2(0.0f, 0.0f), ImVec2(1.0f, 1.0f), color);
   } else if (fit == PS_BACKGROUND_TILE) {
      draw_tiles(draw_list, texture_id, minimum, maximum, image, color);
   } else {
      float cover = fmaxf(area.x / image.x, area.y / image.y);
      float contain = fminf(area.x / image.x, area.y / image.y);
      float scale = fit == PS_BACKGROUND_FIT ? contain : (fit == PS_BACKGROUND_CENTER ? 1.0f : cover);
      ImVec2 half = ImVec2(image.x * scale * 0.5f, image.y * scale * 0.5f);

      draw_list->AddImage(texture_id, ImVec2(center.x - half.x, center.y - half.y),
                          ImVec2(center.x + half.x, center.y + half.y), ImVec2(0.0f, 0.0f), ImVec2(1.0f, 1.0f),
                          color);
   }

   draw_list->PopClipRect();
}
