#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <stdlib.h>
#include <unistd.h>

#include "PSDiagnostics.h"
#include "PSFrameCapture.h"

static const char *const kCaptureRequest = "/tmp/prismshade_capture_request";
static const char *const kCaptureImage = "/tmp/prismshade_frame.png";
static const char *const kCaptureStaging = "/tmp/prismshade_frame.partial.png";
static const char *const kCaptureLog = "/tmp/prismshade_capture.txt";

static int g_capture_enabled = -1;
static bool g_capture_in_flight = false;

static bool capture_enabled(void) {
   if (g_capture_enabled < 0) {
      const char *flag = getenv("PS_FRAME_CAPTURE");

      g_capture_enabled = flag != NULL && flag[0] == '1' ? 1 : 0;
   }

   return g_capture_enabled == 1;
}

static void write_png(const void *pixels, size_t width, size_t height, size_t bytes_per_row) {
   CGColorSpaceRef color_space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
   CGBitmapInfo bitmap_info = (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little;
   CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, pixels, bytes_per_row * height,
                                                             NULL);
   CGImageRef image = CGImageCreate(width, height, 8, 32, bytes_per_row, color_space, bitmap_info,
                                    provider, NULL, false, kCGRenderingIntentDefault);
   NSURL *staging = [NSURL fileURLWithPath:@(kCaptureStaging)];
   CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)staging, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
   bool written = false;

   if (image != NULL && destination != NULL) {
      CGImageDestinationAddImage(destination, image, NULL);
      written = CGImageDestinationFinalize(destination);
   }

   if (written) {
      rename(kCaptureStaging, kCaptureImage);
   }

   char line[160];
   snprintf(line, sizeof(line), "CAPTURE %s %zux%zu", written ? "written" : "failed", width,
            height);
   ps_diag_write(kCaptureLog, line);

   if (destination != NULL) {
      CFRelease(destination);
   }

   if (image != NULL) {
      CGImageRelease(image);
   }

   CGDataProviderRelease(provider);
   CGColorSpaceRelease(color_space);
}

void ps_frame_capture_encode(void *drawable_ref, void *queue_ref) {
   bool requested = capture_enabled() && !__atomic_load_n(&g_capture_in_flight, __ATOMIC_ACQUIRE) && drawable_ref != NULL
      && queue_ref != NULL && access(kCaptureRequest, F_OK) == 0;

   if (!requested) {
      return;
   }

   unlink(kCaptureRequest);

   id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)drawable_ref;
   id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ref;
   id<MTLTexture> texture = drawable.texture;
   bool readable_format = texture != nil && texture.pixelFormat == MTLPixelFormatBGRA8Unorm;

   if (!readable_format) {
      char line[128];
      snprintf(line, sizeof(line), "CAPTURE skipped pixelFormat=%lu",
               texture != nil ? (unsigned long)texture.pixelFormat : 0UL);
      ps_diag_write(kCaptureLog, line);

      return;
   }

   NSUInteger width = texture.width;
   NSUInteger height = texture.height;
   NSUInteger bytes_per_row = width * 4;
   id<MTLBuffer> pixels = [texture.device newBufferWithLength:bytes_per_row * height
                                                      options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

   if (pixels == nil || command_buffer == nil) {
      return;
   }

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:texture
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:pixels
       destinationOffset:0
  destinationBytesPerRow:bytes_per_row
destinationBytesPerImage:bytes_per_row * height];
   [blit endEncoding];

   __atomic_store_n(&g_capture_in_flight, true, __ATOMIC_RELEASE);

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         write_png(pixels.contents, width, height, bytes_per_row);
         __atomic_store_n(&g_capture_in_flight, false, __ATOMIC_RELEASE);
      });
   }];
   [command_buffer commit];
}
