#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <stdio.h>
#include <stdlib.h>

// Minimal Metal host for looking at the overlay without Roblox. Run it with the
// PrismShade dylib inserted and PS_OVERLAY_VISIBLE=1: every frame clears a
// drawable and presents it directly, so the drawable present hook encodes the
// overlay, and the last frame is read back and written as a PNG.

static const CGFloat kWindowWidth = 1280.0;
static const CGFloat kWindowHeight = 800.0;

// PS_PREVIEW_BACKING_SCALE=1 previews a non-Retina display. Retina is the
// default.
static CGFloat preview_backing_scale(void) {
   const char *requested = getenv("PS_PREVIEW_BACKING_SCALE");
   double scale = requested != NULL ? atof(requested) : 2.0;

   return scale >= 1.0 && scale <= 3.0 ? (CGFloat)scale : 2.0;
}

static bool write_png(id<MTLTexture> texture, id<MTLCommandQueue> queue, const char *path) {
   NSUInteger width = texture.width;
   NSUInteger height = texture.height;
   NSUInteger row_bytes = width * 4;

   id<MTLBuffer> pixels = [queue.device newBufferWithLength:row_bytes * height
                                                    options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   [blit copyFromTexture:texture
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:pixels
       destinationOffset:0
  destinationBytesPerRow:row_bytes
destinationBytesPerImage:row_bytes * height];
   [blit endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   CGColorSpaceRef color_space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
   CGBitmapInfo bitmap_info = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
   CGContextRef context = CGBitmapContextCreate(pixels.contents, width, height, 8, row_bytes,
                                                color_space, bitmap_info);
   CGImageRef image = CGBitmapContextCreateImage(context);

   NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
   CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);

   bool written = false;

   if (destination != NULL) {
      CGImageDestinationAddImage(destination, image, NULL);
      written = CGImageDestinationFinalize(destination);
      CFRelease(destination);
   }

   CGImageRelease(image);
   CGContextRelease(context);
   CGColorSpaceRelease(color_space);

   return written;
}

int main(int argc, const char **argv) {
   @autoreleasepool {
      if (argc < 2) {
         fprintf(stderr, "usage: prismshade_overlay_preview <output.png> [frames]\n");
         return 2;
      }

      const char *output_path = argv[1];
      int frame_count = argc > 2 ? atoi(argv[2]) : 40;

      if (frame_count < 1) {
         frame_count = 1;
      }

      [NSApplication sharedApplication];
      [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

      NSRect frame = NSMakeRect(0.0, 0.0, kWindowWidth, kWindowHeight);
      NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                     styleMask:NSWindowStyleMaskBorderless
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();
      CAMetalLayer *layer = [CAMetalLayer layer];
      layer.device = device;
      layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
      layer.framebufferOnly = NO;
      CGFloat backing_scale = preview_backing_scale();

      layer.contentsScale = backing_scale;
      layer.drawableSize = CGSizeMake(kWindowWidth * backing_scale, kWindowHeight * backing_scale);

      NSView *view = [[NSView alloc] initWithFrame:frame];
      view.wantsLayer = YES;
      view.layer = layer;
      window.contentView = view;
      [window orderBack:nil];

      id<MTLCommandQueue> queue = [device newCommandQueue];
      bool written = false;

      for (int index = 0; index < frame_count; index += 1) {
         @autoreleasepool {
            // The UI bootstrap runs on the main queue, so the run loop must turn.
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.016]];

            id<CAMetalDrawable> drawable = [layer nextDrawable];

            if (drawable == nil) {
               continue;
            }

            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = drawable.texture;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.36, 0.55, 0.42, 1.0);

            id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
            id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
            [encoder endEncoding];
            [command_buffer commit];

            bool is_last_frame = index == frame_count - 1;

            if (is_last_frame) {
               [command_buffer waitUntilCompleted];
            } else {
               [command_buffer waitUntilScheduled];
            }

            [drawable present];

            if (is_last_frame) {
               written = write_png(drawable.texture, queue, output_path);
            }
         }
      }

      if (!written) {
         fprintf(stderr, "error: no frame was written to %s\n", output_path);
         return 1;
      }

      printf("%s\n", output_path);
   }

   return 0;
}
