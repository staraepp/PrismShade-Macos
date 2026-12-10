#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <math.h>
#include <xlocale.h>

#include "PSLut.h"
#include "PSLutCube.h"
#include "PSLutGrid.h"
#include "PSLutImage.h"
#include "PSDiagnostics.h"
#include "PSEngine.h"
#include "PSGpuCaps.h"
#include "PSParamIndex.h"

static const char *kLutDiag = "/tmp/prismshade_lut.txt";

// Which version of a file a slot loaded: its modification time to the
// nanosecond and its size, so a save finished in the same second as a
// half-written one that failed to load still counts as a change.
typedef struct {
   long long modified_ns;
   long long bytes;
} PSLutFileStamp;

typedef struct {
   char name[PS_LUT_NAME_MAX];
   char path[PS_LUT_PATH_MAX];
   PSLutFileStamp stamp;
   int size;
   int format;
   int state;
   double load_ms;
   float *grid;
   bool dirty;
} PSLutSlot;

typedef struct {
   char name[PS_LUT_NAME_MAX];
   unsigned char pixels[PS_LUT_PREVIEW_W * PS_LUT_PREVIEW_H * 4];
   bool ready;
   bool building;
} PSLutPreview;

static PSLutSlot g_slots[PS_LUT_SLOTS] = {};
static id<MTLTexture> g_slot_texture[PS_LUT_SLOTS] = {nil, nil};
static id<MTLDevice> g_slot_device[PS_LUT_SLOTS] = {nil, nil};
static id<MTLTexture> g_identity_texture = nil;
static id<MTLDevice> g_identity_device = nil;
static long long g_slot_bytes[PS_LUT_SLOTS] = {0, 0};

// Bumped on every clear or select so an async load enqueued against one library
// state can be dropped when the slot has since moved on. This is what stops a
// queued publish resurrecting a stale table into a slot just cleared or
// reselected, and covers config-load's clear-then-select racing a hot reload.
static unsigned g_slot_generation[PS_LUT_SLOTS] = {0, 0};

static PSLutEntry g_entries[PS_LUT_MAX];
static int g_entry_count = 0;

#define PS_LUT_PREVIEW_CACHE 96
static PSLutPreview g_previews[PS_LUT_PREVIEW_CACHE];
static int g_preview_count = 0;

static char g_lut_error[256] = "";
static long long g_lut_bytes = 0;
static os_unfair_lock g_lut_lock = OS_UNFAIR_LOCK_INIT;

static dispatch_queue_t lut_queue(void) {
   static dispatch_queue_t queue = nil;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      queue = dispatch_queue_create("com.prismshade.lut", DISPATCH_QUEUE_SERIAL);
   });

   return queue;
}

static void lut_fail(const char *format, ...) {
   char message[sizeof(g_lut_error)];
   va_list args;
   va_start(args, format);
   vsnprintf(message, sizeof(message), format, args);
   va_end(args);

   os_unfair_lock_lock(&g_lut_lock);
   memcpy(g_lut_error, message, sizeof(message));
   os_unfair_lock_unlock(&g_lut_lock);

   ps_diag_write(kLutDiag, message);
}

void ps_lut_copy_last_error(char *out, size_t capacity) {
   if (out == NULL || capacity == 0) {
      return;
   }

   os_unfair_lock_lock(&g_lut_lock);
   snprintf(out, capacity, "%s", g_lut_error);
   os_unfair_lock_unlock(&g_lut_lock);
}

const char *ps_lut_format_name(int format) {
   switch (format) {
      case PS_LUT_FORMAT_CUBE_3D: return "cube 3D";
      case PS_LUT_FORMAT_CUBE_1D: return "cube 1D";
      case PS_LUT_FORMAT_PNG_STRIP: return "png strip";
      case PS_LUT_FORMAT_PNG_GRID: return "png grid";
      default: return "none";
   }
}

const char *ps_lut_directory(void) {
   static char cached[PS_LUT_PATH_MAX] = "";

   if (cached[0] != '\0') {
      return cached;
   }

   NSArray<NSString *> *paths =
      NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
   NSString *base = paths.firstObject;

   if (base == nil) {
      base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
   }

   NSString *directory = [[base stringByAppendingPathComponent:@"PrismShade"]
                          stringByAppendingPathComponent:@"luts"];

   [[NSFileManager defaultManager] createDirectoryAtPath:directory
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];

   snprintf(cached, sizeof(cached), "%s", directory.UTF8String);

   return cached;
}

// A LUT is addressed by basename so a config keeps working when the library is
// reordered; the extension only decides which parser runs.
static PSLutFileStamp lut_stamp(const struct stat *info) {
   PSLutFileStamp stamp = {};
   stamp.modified_ns = (long long)info->st_mtimespec.tv_sec * 1000000000LL + (long long)info->st_mtimespec.tv_nsec;
   stamp.bytes = (long long)info->st_size;

   return stamp;
}

static bool lut_stamps_match(PSLutFileStamp first, PSLutFileStamp second) {
   return first.modified_ns == second.modified_ns && first.bytes == second.bytes;
}

static bool lut_path_for(const char *name, char *out, size_t capacity, PSLutFileStamp *stamp) {
   if (name == NULL || name[0] == '\0') {
      return false;
   }

   // A name arrives from a config file, so it must stay a basename inside the
   // library rather than a path that can walk out of it.
   if (strchr(name, '/') != NULL || strncmp(name, "..", 2) == 0) {
      return false;
   }

   static const char *extensions[] = {"", ".cube", ".CUBE", ".png", ".PNG"};

   for (size_t index = 0; index < sizeof(extensions) / sizeof(extensions[0]); index += 1) {
      char candidate[PS_LUT_PATH_MAX];
      snprintf(candidate, sizeof(candidate), "%s/%s%s", ps_lut_directory(), name, extensions[index]);

      struct stat info;

      if (stat(candidate, &info) == 0 && S_ISREG(info.st_mode)) {
         snprintf(out, capacity, "%s", candidate);

         if (stamp != NULL) {
            *stamp = lut_stamp(&info);
         }

         return true;
      }
   }

   return false;
}

static bool lut_extension_supported(const char *name) {
   const char *dot = strrchr(name, '.');

   if (dot == NULL) {
      return false;
   }

   return strcasecmp(dot, ".cube") == 0 || strcasecmp(dot, ".png") == 0;
}

int ps_lut_scan(void) {
   NSString *directory = [NSString stringWithUTF8String:ps_lut_directory()];
   NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];
   NSArray<NSString *> *sorted = [files sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];

   os_unfair_lock_lock(&g_lut_lock);
   g_entry_count = 0;

   for (NSString *file in sorted) {
      if (g_entry_count >= PS_LUT_MAX) {
         break;
      }

      if (!lut_extension_supported(file.UTF8String)) {
         continue;
      }

      PSLutEntry *entry = &g_entries[g_entry_count];
      NSString *full = [directory stringByAppendingPathComponent:file];

      struct stat info;

      if (stat(full.UTF8String, &info) != 0) {
         continue;
      }

      snprintf(entry->name, sizeof(entry->name), "%s", file.stringByDeletingPathExtension.UTF8String);
      snprintf(entry->path, sizeof(entry->path), "%s", full.UTF8String);
      entry->modified = (long long)info.st_mtime;
      entry->bytes = (long long)info.st_size;

      g_entry_count += 1;
   }

   int count = g_entry_count;

   // Previews are rendered from the file, so a rescan has to drop them or a
   // re-saved table keeps showing the strip it had before.
   g_preview_count = 0;

   os_unfair_lock_unlock(&g_lut_lock);

   char line[PS_LUT_PATH_MAX + 64];
   snprintf(line, sizeof(line), "SCAN dir=%s entries=%d", ps_lut_directory(), count);
   ps_diag_write(kLutDiag, line);

   return count;
}

int ps_lut_list(PSLutEntry *out, int capacity) {
   if (out == NULL || capacity <= 0) {
      return 0;
   }

   os_unfair_lock_lock(&g_lut_lock);
   int count = g_entry_count < capacity ? g_entry_count : capacity;

   for (int index = 0; index < count; index += 1) {
      out[index] = g_entries[index];
   }

   os_unfair_lock_unlock(&g_lut_lock);

   return count;
}

int ps_lut_import(const char *source_path) {
   if (source_path == NULL || source_path[0] == '\0') {
      lut_fail("IMPORT failed empty path");

      return 0;
   }

   NSString *source = [[NSString stringWithUTF8String:source_path] stringByExpandingTildeInPath];

   if (!lut_extension_supported(source.UTF8String)) {
      lut_fail("IMPORT failed unsupported %s", source.lastPathComponent.UTF8String);

      return 0;
   }

   NSString *directory = [NSString stringWithUTF8String:ps_lut_directory()];
   NSString *target = [directory stringByAppendingPathComponent:source.lastPathComponent];
   NSString *temporary_name = [NSString stringWithFormat:@".import-%@.tmp",
                                                        [NSUUID UUID].UUIDString];
   NSString *temporary = [directory stringByAppendingPathComponent:temporary_name];

   NSError *error = nil;
   NSFileManager *file_manager = [NSFileManager defaultManager];
   BOOL copied = [file_manager copyItemAtPath:source toPath:temporary error:&error];

   if (!copied) {
      lut_fail("IMPORT failed %s", error.localizedDescription.UTF8String);

      return 0;
   }

   BOOL target_exists = [file_manager fileExistsAtPath:target];
   BOOL committed = NO;

   if (target_exists) {
      NSURL *target_url = [NSURL fileURLWithPath:target];
      NSURL *temporary_url = [NSURL fileURLWithPath:temporary];

      committed = [file_manager replaceItemAtURL:target_url
                                   withItemAtURL:temporary_url
                                  backupItemName:nil
                                         options:0
                                resultingItemURL:nil
                                           error:&error];
   } else {
      committed = [file_manager moveItemAtPath:temporary toPath:target error:&error];
   }

   if (!committed) {
      [file_manager removeItemAtPath:temporary error:nil];
      lut_fail("IMPORT failed %s", error.localizedDescription.UTF8String);

      return 0;
   }

   char line[PS_LUT_PATH_MAX + 32];
   snprintf(line, sizeof(line), "IMPORT %s", target.lastPathComponent.UTF8String);
   ps_diag_write(kLutDiag, line);

   ps_lut_scan();

   return 1;
}

static float *lut_parse_cube(const char *path, int *out_size, int *out_format) {
   char error[256] = "";
   float *grid = ps_lut_cube_parse(path, out_size, out_format, error, sizeof(error));

   if (grid == NULL) {
      lut_fail("%s", error);
   }

   return grid;
}

// ReShade-style tables ship as a horizontal strip (width == size * size) or a
// square atlas of tiles. The values are display-referred and are used exactly
// as stored: linearizing here would double-apply the transfer function.
static float *lut_parse_png(const char *path, int *out_size, int *out_format) {
   NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
   CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);

   if (source == NULL) {
      lut_fail("LOAD failed decode %s", path);

      return NULL;
   }

   CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
   CFRelease(source);

   if (image == NULL) {
      lut_fail("LOAD failed image %s", path);

      return NULL;
   }

   size_t width = CGImageGetWidth(image);
   size_t height = CGImageGetHeight(image);
   PSLutImageLayout layout;

   if (!ps_lut_image_layout(width, height, &layout)) {
      CGImageRelease(image);
      lut_fail("LOAD failed layout %s (%zux%zu)", path, width, height);

      return NULL;
   }

   size_t row_bytes = width * 4;
   unsigned char *pixels = (unsigned char *)calloc(row_bytes * height, 1);

   if (pixels == NULL) {
      CGImageRelease(image);
      lut_fail("LOAD failed allocation");

      return NULL;
   }

   // An explicit sRGB space keeps a tagged (P3, ICC) file from being colour
   // matched into something other than what the table author saw.
   CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);

   if (space == NULL) {
      space = CGColorSpaceCreateDeviceRGB();
   }
   CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, row_bytes, space,
                                                kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
   CGColorSpaceRelease(space);

   if (context == NULL) {
      free(pixels);
      CGImageRelease(image);
      lut_fail("LOAD failed bitmap %s", path);

      return NULL;
   }

   CGContextDrawImage(context, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height), image);
   CGContextRelease(context);
   CGImageRelease(image);

   float *grid = ps_lut_image_grid(pixels, width, height, row_bytes, &layout);
   free(pixels);

   if (grid == NULL) {
      lut_fail("LOAD failed allocation");

      return NULL;
   }

   int size = layout.size;
   *out_size = size;
   *out_format = layout.format;

   static const float unit_min[3] = {0.0f, 0.0f, 0.0f};
   static const float unit_max[3] = {1.0f, 1.0f, 1.0f};

   return ps_lut_grid_normalize(grid, size, unit_min, unit_max, out_size);
}

static float *lut_parse(const char *path, int *out_size, int *out_format) {
   const char *dot = strrchr(path, '.');

   if (dot != NULL && strcasecmp(dot, ".png") == 0) {
      return lut_parse_png(path, out_size, out_format);
   }

   return lut_parse_cube(path, out_size, out_format);
}

static double lut_now_ms(void) {
   return CACurrentMediaTime() * 1000.0;
}

static id<MTLTexture> lut_make_texture(id<MTLDevice> device, const float *grid, int size);

static void lut_publish(int slot, float *grid, int size, int format, const char *name,
                        const char *path, PSLutFileStamp stamp, double load_ms, unsigned generation) {
   os_unfair_lock_lock(&g_lut_lock);

   // A clear or a newer select bumped this slot while the load was in flight;
   // drop the result rather than stamping a stale table over what replaced it.
   if (g_slot_generation[slot] != generation) {
      os_unfair_lock_unlock(&g_lut_lock);
      free(grid);

      return;
   }

   free(g_slots[slot].grid);
   g_slot_texture[slot] = nil;
   g_slot_device[slot] = nil;
   g_slot_bytes[slot] = 0;
   g_slots[slot].grid = grid;
   g_slots[slot].size = size;
   g_slots[slot].format = format;
   g_slots[slot].stamp = stamp;
   g_slots[slot].load_ms = load_ms;
   bool loaded = grid != NULL;

   g_slots[slot].state = loaded ? PS_LUT_READY : PS_LUT_ERROR;
   g_slots[slot].dirty = loaded;

   g_lut_bytes = g_slot_bytes[0] + g_slot_bytes[1];

   snprintf(g_slots[slot].name, sizeof(g_slots[slot].name), "%s", name != NULL ? name : "");
   snprintf(g_slots[slot].path, sizeof(g_slots[slot].path), "%s", path != NULL ? path : "");

   os_unfair_lock_unlock(&g_lut_lock);

   ps_engine_set_param(slot == 0 ? PS_SLOT_LUT_SIZE_A : PS_SLOT_LUT_SIZE_B, (float)size);
   ps_engine_set_param(PS_SLOT_LUT_STATE, (float)(loaded ? PS_LUT_READY : PS_LUT_ERROR));
}

static void lut_clear(int slot) {
   os_unfair_lock_lock(&g_lut_lock);

   g_slot_generation[slot]++;

   free(g_slots[slot].grid);
   g_slots[slot].grid = NULL;
   g_slots[slot].size = 0;
   g_slots[slot].format = PS_LUT_FORMAT_NONE;
   g_slots[slot].state = PS_LUT_IDLE;
   g_slots[slot].dirty = false;
   g_slots[slot].name[0] = '\0';
   g_slots[slot].path[0] = '\0';
   g_slot_texture[slot] = nil;
   g_slot_device[slot] = nil;
   g_slot_bytes[slot] = 0;
   g_lut_bytes = g_slot_bytes[0] + g_slot_bytes[1];

   os_unfair_lock_unlock(&g_lut_lock);

   ps_engine_set_param(slot == 0 ? PS_SLOT_LUT_SIZE_A : PS_SLOT_LUT_SIZE_B, 0.0f);
}

int ps_lut_select(int slot, const char *name) {
   if (slot < 0 || slot >= PS_LUT_SLOTS) {
      return 0;
   }

   if (name == NULL || name[0] == '\0') {
      lut_clear(slot);

      char line[64];
      snprintf(line, sizeof(line), "CLEAR slot=%c", slot == 0 ? 'A' : 'B');
      ps_diag_write(kLutDiag, line);

      return 1;
   }

   char path[PS_LUT_PATH_MAX];
   PSLutFileStamp stamp = {};

   // A missing file empties the slot as a failed load does, so the table chosen
   // before it can't come back under the missing name.
   if (!lut_path_for(name, path, sizeof(path), &stamp)) {
      lut_fail("LOAD failed missing slot=%c name=%s", slot == 0 ? 'A' : 'B', name);
      lut_clear(slot);
      os_unfair_lock_lock(&g_lut_lock);
      g_slots[slot].state = PS_LUT_ERROR;
      snprintf(g_slots[slot].name, sizeof(g_slots[slot].name), "%s", name);
      os_unfair_lock_unlock(&g_lut_lock);
      ps_engine_set_param(PS_SLOT_LUT_STATE, (float)PS_LUT_ERROR);

      return 0;
   }

   os_unfair_lock_lock(&g_lut_lock);
   unsigned generation = ++g_slot_generation[slot];
   g_slots[slot].state = PS_LUT_LOADING;
   snprintf(g_slots[slot].name, sizeof(g_slots[slot].name), "%s", name);
   os_unfair_lock_unlock(&g_lut_lock);

   char *queued_name = strdup(name);
   char *queued_path = strdup(path);

   // Parsing never happens on the render thread: a 64-grid cube is a few
   // hundred thousand scanf calls, which would be a visible frame stall.
   dispatch_async(lut_queue(), ^{
      double started = lut_now_ms();
      int size = 0;
      int format = PS_LUT_FORMAT_NONE;
      float *grid = lut_parse(queued_path, &size, &format);
      double elapsed = lut_now_ms() - started;

      lut_publish(slot, grid, size, format, queued_name, queued_path, stamp, elapsed, generation);

      char line[PS_LUT_PATH_MAX + 128];

      if (grid != NULL) {
         snprintf(line, sizeof(line), "LOAD slot=%c name=%s format=%s size=%d ms=%.1f",
                  slot == 0 ? 'A' : 'B', queued_name, ps_lut_format_name(format), size, elapsed);
         ps_diag_write(kLutDiag, line);
      }

      free(queued_name);
      free(queued_path);
   });

   return 1;
}

int ps_lut_copy_selected(int slot, char *out, size_t capacity) {
   bool has_output = out != NULL && capacity > 0;
   bool is_valid_slot = slot >= 0 && slot < PS_LUT_SLOTS;
   bool can_copy = has_output && is_valid_slot;

   if (!can_copy) {
      return 0;
   }

   os_unfair_lock_lock(&g_lut_lock);
   snprintf(out, capacity, "%s", g_slots[slot].name);
   os_unfair_lock_unlock(&g_lut_lock);

   return out[0] != '\0' ? 1 : 0;
}

int ps_lut_state(int slot) {
   if (slot < 0 || slot >= PS_LUT_SLOTS) {
      return PS_LUT_IDLE;
   }

   os_unfair_lock_lock(&g_lut_lock);
   int state = g_slots[slot].state;
   os_unfair_lock_unlock(&g_lut_lock);

   return state;
}

int ps_lut_size(int slot) {
   if (slot < 0 || slot >= PS_LUT_SLOTS) {
      return 0;
   }

   os_unfair_lock_lock(&g_lut_lock);
   int size = g_slots[slot].size;
   os_unfair_lock_unlock(&g_lut_lock);

   return size;
}

int ps_lut_format(int slot) {
   if (slot < 0 || slot >= PS_LUT_SLOTS) {
      return PS_LUT_FORMAT_NONE;
   }

   os_unfair_lock_lock(&g_lut_lock);
   int format = g_slots[slot].format;
   os_unfair_lock_unlock(&g_lut_lock);

   return format;
}

double ps_lut_load_ms(int slot) {
   if (slot < 0 || slot >= PS_LUT_SLOTS) {
      return 0.0;
   }

   os_unfair_lock_lock(&g_lut_lock);
   double load_ms = g_slots[slot].load_ms;
   os_unfair_lock_unlock(&g_lut_lock);

   return load_ms;
}

long long ps_lut_bytes(void) {
   os_unfair_lock_lock(&g_lut_lock);
   long long bytes = g_lut_bytes;
   os_unfair_lock_unlock(&g_lut_lock);

   return bytes;
}

void ps_lut_select_a(const char *name) {
   ps_lut_select(0, name);
}

void ps_lut_select_b(const char *name) {
   ps_lut_select(1, name);
}

static id<MTLTexture> lut_make_texture(id<MTLDevice> device, const float *grid, int size) {
   MTLTextureDescriptor *descriptor = [[MTLTextureDescriptor alloc] init];
   descriptor.textureType = MTLTextureType3D;
   descriptor.pixelFormat = MTLPixelFormatRGBA16Float;
   descriptor.width = (NSUInteger)size;
   descriptor.height = (NSUInteger)size;
   descriptor.depth = (NSUInteger)size;
   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = ps_cpu_written_texture_storage(device);

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];

   if (texture == nil) {
      return nil;
   }

   size_t cube_size = (size_t)size;
   size_t texel_count = cube_size * cube_size * cube_size;
   __fp16 *staging = (__fp16 *)malloc(texel_count * 4 * sizeof(__fp16));

   if (staging == NULL) {
      return nil;
   }

   for (size_t index = 0; index < texel_count; index += 1) {
      staging[index * 4 + 0] = (__fp16)grid[index * 3 + 0];
      staging[index * 4 + 1] = (__fp16)grid[index * 3 + 1];
      staging[index * 4 + 2] = (__fp16)grid[index * 3 + 2];
      staging[index * 4 + 3] = (__fp16)1.0f;
   }

   NSUInteger row_bytes = (NSUInteger)size * 4 * sizeof(__fp16);

   [texture replaceRegion:MTLRegionMake3D(0, 0, 0, cube_size, cube_size, cube_size)
              mipmapLevel:0
                    slice:0
                withBytes:staging
              bytesPerRow:row_bytes
            bytesPerImage:row_bytes * (NSUInteger)size];

   free(staging);

   return texture;
}

void *ps_lut_texture(int slot, void *device_ref) {
   if (slot < 0 || slot >= PS_LUT_SLOTS || device_ref == NULL) {
      return NULL;
   }

   id<MTLDevice> device = (__bridge id<MTLDevice>)device_ref;

   os_unfair_lock_lock(&g_lut_lock);

   bool device_changed = g_slot_device[slot] != nil && g_slot_device[slot] != device;

   if (device_changed) {
      g_slot_texture[slot] = nil;
      g_slot_device[slot] = nil;
      g_slot_bytes[slot] = 0;
      g_lut_bytes = g_slot_bytes[0] + g_slot_bytes[1];
      g_slots[slot].dirty = g_slots[slot].grid != NULL;
   }

   bool has_grid = g_slots[slot].grid != NULL;
   bool has_texture = g_slot_texture[slot] != nil;
   bool needs_upload = has_grid && (g_slots[slot].dirty || !has_texture);
   int size = g_slots[slot].size;
   unsigned generation = g_slot_generation[slot];
   size_t cube_size = (size_t)size;
   size_t value_count = cube_size * cube_size * cube_size * 3;
   float *grid_copy = NULL;

   if (needs_upload) {
      grid_copy = (float *)malloc(value_count * sizeof(float));

      if (grid_copy != NULL) {
         memcpy(grid_copy, g_slots[slot].grid, value_count * sizeof(float));
      }
   }

   os_unfair_lock_unlock(&g_lut_lock);

   if (grid_copy != NULL) {
      id<MTLTexture> texture = lut_make_texture(device, grid_copy, size);

      os_unfair_lock_lock(&g_lut_lock);

      bool selection_is_current = g_slot_generation[slot] == generation;

      if (selection_is_current && texture != nil) {
         g_slot_texture[slot] = texture;
         g_slot_device[slot] = device;
         g_slot_bytes[slot] = (long long)(cube_size * cube_size * cube_size * 4 * sizeof(__fp16));
         g_lut_bytes = g_slot_bytes[0] + g_slot_bytes[1];
         g_slots[slot].dirty = false;
      }

      os_unfair_lock_unlock(&g_lut_lock);

      free(grid_copy);
   }

   os_unfair_lock_lock(&g_lut_lock);
   id<MTLTexture> published = g_slot_texture[slot];
   os_unfair_lock_unlock(&g_lut_lock);

   return (__bridge_retained void *)published;
}

// The composite always declares its LUT arguments, so an unbound slot needs a
// real table rather than nil: a 2x2x2 identity is the cheapest one that exists.
void *ps_lut_identity_texture(void *device_ref) {
   if (device_ref == NULL) {
      return NULL;
   }

   id<MTLDevice> device = (__bridge id<MTLDevice>)device_ref;

   os_unfair_lock_lock(&g_lut_lock);
   bool identity_is_current = g_identity_texture != nil && g_identity_device == device;
   id<MTLTexture> current = identity_is_current ? g_identity_texture : nil;
   os_unfair_lock_unlock(&g_lut_lock);

   if (current != nil) {
      return (__bridge_retained void *)current;
   }

   float identity[2 * 2 * 2 * 3];

   for (int b = 0; b < 2; b += 1) {
      for (int g = 0; g < 2; g += 1) {
         for (int r = 0; r < 2; r += 1) {
            long index = ((long)b * 4 + (long)g * 2 + r) * 3;

            identity[index + 0] = (float)r;
            identity[index + 1] = (float)g;
            identity[index + 2] = (float)b;
         }
      }
   }

   id<MTLTexture> created = lut_make_texture(device, identity, 2);

   os_unfair_lock_lock(&g_lut_lock);
   g_identity_texture = created;
   g_identity_device = device;
   current = g_identity_texture;
   os_unfair_lock_unlock(&g_lut_lock);

   return (__bridge_retained void *)current;
}

static PSLutPreview *lut_preview_entry(const char *name) {
   for (int index = 0; index < g_preview_count; index += 1) {
      if (strcmp(g_previews[index].name, name) == 0) {
         return &g_previews[index];
      }
   }

   if (g_preview_count >= PS_LUT_PREVIEW_CACHE) {
      return NULL;
   }

   PSLutPreview *entry = &g_previews[g_preview_count];
   g_preview_count += 1;

   snprintf(entry->name, sizeof(entry->name), "%s", name);
   entry->ready = false;
   entry->building = false;

   return entry;
}

static void lut_preview_base(int x, int y, float *out) {
   float t = (float)x / (float)(PS_LUT_PREVIEW_W - 1);

   if (y < PS_LUT_PREVIEW_H / 2) {
      out[0] = out[1] = out[2] = t;

      return;
   }

   // Six-wedge hue sweep at fixed value, so a look's colour response reads at a
   // glance next to its neutral ramp.
   float hue = t * 6.0f;
   int sector = (int)hue % 6;
   float fraction = hue - (float)((int)hue);

   float rising = fraction;
   float falling = 1.0f - fraction;

   switch (sector) {
      case 0: out[0] = 1.0f; out[1] = rising; out[2] = 0.0f; break;
      case 1: out[0] = falling; out[1] = 1.0f; out[2] = 0.0f; break;
      case 2: out[0] = 0.0f; out[1] = 1.0f; out[2] = rising; break;
      case 3: out[0] = 0.0f; out[1] = falling; out[2] = 1.0f; break;
      case 4: out[0] = rising; out[1] = 0.0f; out[2] = 1.0f; break;
      default: out[0] = 1.0f; out[1] = 0.0f; out[2] = falling; break;
   }

   out[0] *= 0.85f;
   out[1] *= 0.85f;
   out[2] *= 0.85f;
}

int ps_lut_copy_preview(const char *name, unsigned char *out, size_t capacity) {
   size_t strip_bytes = sizeof(g_previews[0].pixels);

   if (name == NULL || name[0] == '\0' || out == NULL || capacity < strip_bytes) {
      return 0;
   }

   os_unfair_lock_lock(&g_lut_lock);
   PSLutPreview *entry = lut_preview_entry(name);

   if (entry == NULL) {
      os_unfair_lock_unlock(&g_lut_lock);

      return 0;
   }

   if (entry->ready) {
      memcpy(out, entry->pixels, strip_bytes);
      os_unfair_lock_unlock(&g_lut_lock);

      return 1;
   }

   if (entry->building) {
      os_unfair_lock_unlock(&g_lut_lock);

      return 0;
   }

   entry->building = true;
   os_unfair_lock_unlock(&g_lut_lock);

   char *queued = strdup(name);

   dispatch_async(lut_queue(), ^{
      char path[PS_LUT_PATH_MAX];
      int size = 0;
      int format = PS_LUT_FORMAT_NONE;
      float *grid = NULL;

      if (lut_path_for(queued, path, sizeof(path), NULL)) {
         grid = lut_parse(path, &size, &format);
      }

      unsigned char pixels[PS_LUT_PREVIEW_W * PS_LUT_PREVIEW_H * 4];

      for (int y = 0; y < PS_LUT_PREVIEW_H; y += 1) {
         for (int x = 0; x < PS_LUT_PREVIEW_W; x += 1) {
            float base[3];
            float graded[3];

            lut_preview_base(x, y, base);

            if (grid != NULL) {
               ps_lut_grid_sample_trilinear(grid, size, base, graded);
            } else {
               graded[0] = base[0];
               graded[1] = base[1];
               graded[2] = base[2];
            }

            int index = (y * PS_LUT_PREVIEW_W + x) * 4;

            for (int channel = 0; channel < 3; channel += 1) {
               float value = graded[channel];

               value = value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value);
               pixels[index + channel] = (unsigned char)(value * 255.0f + 0.5f);
            }

            pixels[index + 3] = 255;
         }
      }

      free(grid);

      os_unfair_lock_lock(&g_lut_lock);
      PSLutPreview *target = lut_preview_entry(queued);

      if (target != NULL) {
         memcpy(target->pixels, pixels, sizeof(pixels));
         target->ready = true;
         target->building = false;
      }

      os_unfair_lock_unlock(&g_lut_lock);

      free(queued);
   });

   return 0;
}

// Re-saving a table in a grading app updates the game without a relaunch. The
// stat is cheap and the caller already rate-limits it to the perf tick.
void ps_lut_tick(int hot_reload_enabled) {
   if (!hot_reload_enabled) {
      return;
   }

   for (int slot = 0; slot < PS_LUT_SLOTS; slot += 1) {
      os_unfair_lock_lock(&g_lut_lock);
      int state = g_slots[slot].state;
      PSLutFileStamp known = g_slots[slot].stamp;
      char path[PS_LUT_PATH_MAX];
      char name[PS_LUT_NAME_MAX];
      snprintf(path, sizeof(path), "%s", g_slots[slot].path);
      snprintf(name, sizeof(name), "%s", g_slots[slot].name);
      os_unfair_lock_unlock(&g_lut_lock);

      // An error is retried too: a table caught mid-save parses truncated once,
      // and skipping errors would never pick the finished file up.
      bool watchable = state == PS_LUT_READY || state == PS_LUT_ERROR;

      if (!watchable || path[0] == '\0') {
         continue;
      }

      struct stat info;

      if (stat(path, &info) != 0) {
         continue;
      }

      PSLutFileStamp current = lut_stamp(&info);

      if (lut_stamps_match(current, known)) {
         continue;
      }

      char line[PS_LUT_NAME_MAX + 64];
      snprintf(line, sizeof(line), "RELOAD slot=%c name=%s", slot == 0 ? 'A' : 'B', name);
      ps_diag_write(kLutDiag, line);

      os_unfair_lock_lock(&g_lut_lock);
      g_slots[slot].stamp = current;
      os_unfair_lock_unlock(&g_lut_lock);

      ps_lut_select(slot, name);
   }
}

void ps_lut_startup(void) {
   ps_lut_scan();

   const char *file_a = getenv("PS_LUT_FILE");
   const char *file_b = getenv("PS_LUT_FILE_B");

   if (file_a != NULL && file_a[0] != '\0') {
      ps_lut_select(0, file_a);
   }

   if (file_b != NULL && file_b[0] != '\0') {
      ps_lut_select(1, file_b);
   }
}
