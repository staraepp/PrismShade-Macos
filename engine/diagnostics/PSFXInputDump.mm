#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <string>

#include "PSDiagnostics.h"
#include "PSFXInputDump.h"
#include "PSFXInputDumpFiles.h"

static const char *const kDumpRequest = "/tmp/prismshade_fx_dump_request";
static const char *const kDumpDirectory = "/tmp/prismshade_fxinput";
static const char *const kDumpLog = "/tmp/prismshade_fxinput.txt";

static int g_dump_enabled = -1;
static bool g_dump_in_flight = false;

static bool dump_enabled(void) {
   if (g_dump_enabled < 0) {
      const char *flag = getenv("PS_FX_INPUT_DUMP");

      g_dump_enabled = flag != NULL && flag[0] == '1' ? 1 : 0;
   }

   return g_dump_enabled == 1;
}

static std::string take_request_name(uint64_t present_index) {
   std::string requested;
   FILE *file = fopen(kDumpRequest, "r");

   if (file != NULL) {
      char text[96] = {0};
      size_t length = fread(text, 1, sizeof(text) - 1, file);

      requested.assign(text, length);
      fclose(file);
   }

   unlink(kDumpRequest);

   std::string name = ps_fx_input_dump_clean_name(requested);

   if (name.empty()) {
      name = "present" + std::to_string(present_index);
   }

   return name;
}

static bool depth_is_readable(id<MTLTexture> depth, NSUInteger width, NSUInteger height) {
   bool format_ok = depth.pixelFormat == MTLPixelFormatR32Float || depth.pixelFormat == MTLPixelFormatDepth32Float;

   return format_ok && depth.sampleCount == 1 && depth.textureType == MTLTextureType2D && depth.width == width
      && depth.height == height;
}

bool ps_fx_input_dump_pending(void) {
   bool idle = !__atomic_load_n(&g_dump_in_flight, __ATOMIC_ACQUIRE);

   return dump_enabled() && idle && access(kDumpRequest, F_OK) == 0;
}

void ps_fx_input_dump_encode(void *queue_ref, void *color_ref, void *depth_ref, uint64_t present_index,
                             float depth_near, float depth_far) {
   bool has_targets = queue_ref != NULL && color_ref != NULL;

   if (!has_targets || !ps_fx_input_dump_pending()) {
      return;
   }

   std::string name = take_request_name(present_index);
   id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ref;
   id<MTLTexture> color = (__bridge id<MTLTexture>)color_ref;
   id<MTLTexture> depth = depth_ref != NULL ? (__bridge id<MTLTexture>)depth_ref : nil;

   if (color.pixelFormat != MTLPixelFormatBGRA8Unorm) {
      char line[128];

      snprintf(line, sizeof(line), "DUMP %s skipped, color pixelFormat=%lu", name.c_str(),
               (unsigned long)color.pixelFormat);
      ps_diag_write(kDumpLog, line);

      return;
   }

   NSUInteger width = color.width;
   NSUInteger height = color.height;
   bool with_depth = depth != nil && depth_is_readable(depth, width, height);
   NSUInteger color_row = width * 4;
   NSUInteger depth_row = width * sizeof(float);
   id<MTLBuffer> color_bytes = [color.device newBufferWithLength:color_row * height
                                                         options:MTLResourceStorageModeShared];
   id<MTLBuffer> depth_bytes = with_depth ? [color.device newBufferWithLength:depth_row * height
                                                                      options:MTLResourceStorageModeShared]
                                          : nil;
   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

   if (color_bytes == nil || command_buffer == nil || (with_depth && depth_bytes == nil)) {
      return;
   }

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   [blit copyFromTexture:color
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:color_bytes
       destinationOffset:0
  destinationBytesPerRow:color_row
destinationBytesPerImage:color_row * height];

   if (with_depth) {
      [blit copyFromTexture:depth
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(width, height, 1)
                   toBuffer:depth_bytes
          destinationOffset:0
     destinationBytesPerRow:depth_row
   destinationBytesPerImage:depth_row * height];
   }

   [blit endEncoding];

   __atomic_store_n(&g_dump_in_flight, true, __ATOMIC_RELEASE);

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         PSFXInputDumpFrame frame;

         frame.width = width;
         frame.height = height;
         frame.bgra = static_cast<const uint8_t *>(color_bytes.contents);
         frame.depth = with_depth ? static_cast<const float *>(depth_bytes.contents) : nullptr;
         frame.depth_near = depth_near;
         frame.depth_far = depth_far;
         frame.present_index = present_index;

         bool written = ps_fx_input_dump_write(kDumpDirectory, name, frame);
         char line[192];

         snprintf(line, sizeof(line), "DUMP %s %s %zux%zu depth=%s present=%llu", name.c_str(),
                  written ? "written" : "failed", (size_t)width, (size_t)height, with_depth ? "yes" : "no",
                  (unsigned long long)present_index);
         ps_diag_write(kDumpLog, line);
         __atomic_store_n(&g_dump_in_flight, false, __ATOMIC_RELEASE);
      });
   }];
   [command_buffer commit];
}
