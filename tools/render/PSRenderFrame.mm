#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "PSFXRender.h"
#include "PSFXRuntime.h"
#include "PSRenderHost.h"
#include "stb_image.h"

// prismshade-render frame: one frame captured in the game through a preset.
//
//   prismshade-render frame --color <frame.png> --preset <preset.ini> --out <out.png>
//                           [--depth <depth.f32>] [--near 0.1] [--far 3000]
//                           [--seed 0] [--timeout 120] [--max-frame-ms 250]
//
// --depth is the frame's depth as Roblox writes it: 32-bit floats, reversed Z,
// rows from the top, the size of the color image. Effects run where Effects
// over UI runs them in the game, on the finished frame.

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

struct Options {
   fs::path color;
   fs::path depth;
   fs::path preset;
   fs::path out;
   PSFXClipPlanes clip = {0.1f, 3000.0f};
   uint32_t seed = 0;
   double timeout_seconds = 120.0;
   double max_frame_ms = 250.0;
};

struct Frame {
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   id<MTLTexture> source = nil;
   id<MTLTexture> scene = nil;
   id<MTLTexture> depth = nil;
};

bool parse(int argc, char **argv, Options &options) {
   for (int index = 2; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (!has_value) {
         fprintf(stderr, "%s needs a value\n", argument.c_str());

         return false;
      }

      std::string value = argv[++index];

      if (argument == "--color") {
         options.color = fs::u8path(value);
      } else if (argument == "--depth") {
         options.depth = fs::u8path(value);
      } else if (argument == "--preset") {
         options.preset = fs::u8path(value);
      } else if (argument == "--out") {
         options.out = fs::u8path(value);
      } else if (argument == "--near") {
         options.clip.near_plane = static_cast<float>(atof(value.c_str()));
      } else if (argument == "--far") {
         options.clip.far_plane = static_cast<float>(atof(value.c_str()));
      } else if (argument == "--seed") {
         options.seed = static_cast<uint32_t>(strtoul(value.c_str(), nullptr, 10));
      } else if (argument == "--timeout") {
         options.timeout_seconds = atof(value.c_str());
      } else if (argument == "--max-frame-ms") {
         options.max_frame_ms = atof(value.c_str());
      } else {
         fprintf(stderr, "unknown argument %s\n", argument.c_str());

         return false;
      }
   }

   return !options.color.empty() && !options.preset.empty() && !options.out.empty();
}

// The PNG's bytes as they are stored, with no colour management, since the
// frame was saved from the game's drawable byte for byte.
bool load_color(Frame &frame, const fs::path &path) {
   int width = 0;
   int height = 0;
   int channels = 0;
   stbi_uc *rgba = stbi_load(path.c_str(), &width, &height, &channels, STBI_rgb_alpha);

   if (rgba == nullptr) {
      fprintf(stderr, "could not read %s: %s\n", path.c_str(), stbi_failure_reason());

      return false;
   }

   std::vector<uint8_t> bgra(static_cast<size_t>(width) * static_cast<size_t>(height) * 4);

   for (size_t pixel = 0; pixel < bgra.size() / 4; pixel++) {
      bgra[pixel * 4 + 0] = rgba[pixel * 4 + 2];
      bgra[pixel * 4 + 1] = rgba[pixel * 4 + 1];
      bgra[pixel * 4 + 2] = rgba[pixel * 4 + 0];
      bgra[pixel * 4 + 3] = 255;
   }

   stbi_image_free(rgba);

   NSUInteger texture_width = static_cast<NSUInteger>(width);
   NSUInteger texture_height = static_cast<NSUInteger>(height);
   frame.source = ps_render_make_texture(frame.device, MTLPixelFormatBGRA8Unorm, texture_width, texture_height,
                                         MTLStorageModeShared);
   frame.scene = ps_render_make_texture(frame.device, MTLPixelFormatBGRA8Unorm, texture_width, texture_height,
                                        MTLStorageModeShared);

   if (frame.source == nil || frame.scene == nil) {
      return false;
   }

   [frame.source replaceRegion:MTLRegionMake2D(0, 0, texture_width, texture_height)
                   mipmapLevel:0
                     withBytes:bgra.data()
                   bytesPerRow:texture_width * 4];

   return true;
}

bool load_depth(Frame &frame, const fs::path &path) {
   NSUInteger width = frame.source.width;
   NSUInteger height = frame.source.height;
   std::vector<float> values(width * height);
   std::ifstream stream(path, std::ios::binary);

   stream.read(reinterpret_cast<char *>(values.data()), static_cast<std::streamsize>(values.size() * sizeof(float)));

   bool read_whole_frame = stream.gcount() == static_cast<std::streamsize>(values.size() * sizeof(float));

   if (!read_whole_frame) {
      fprintf(stderr, "%s does not hold %lux%lu 32-bit floats\n", path.c_str(), static_cast<unsigned long>(width),
              static_cast<unsigned long>(height));

      return false;
   }

   frame.depth = ps_render_make_texture(frame.device, MTLPixelFormatDepth32Float, width, height,
                                        MTLStorageModePrivate);
   id<MTLBuffer> buffer = [frame.device newBufferWithBytes:values.data()
                                                    length:values.size() * sizeof(float)
                                                   options:MTLResourceStorageModeShared];

   if (frame.depth == nil || buffer == nil) {
      return false;
   }

   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   [blit copyFromBuffer:buffer
            sourceOffset:0
       sourceBytesPerRow:width * sizeof(float)
     sourceBytesPerImage:values.size() * sizeof(float)
              sourceSize:MTLSizeMake(width, height, 1)
               toTexture:frame.depth
        destinationSlice:0
        destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
   [blit endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   return command_buffer.status == MTLCommandBufferStatusCompleted;
}

bool write_png(id<MTLTexture> texture, const fs::path &path) {
   NSUInteger width = texture.width;
   NSUInteger height = texture.height;
   NSUInteger bytes_per_row = width * 4;
   std::vector<uint8_t> pixels(bytes_per_row * height);

   [texture getBytes:pixels.data() bytesPerRow:bytes_per_row fromRegion:MTLRegionMake2D(0, 0, width, height)
         mipmapLevel:0];

   CGColorSpaceRef color_space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
   CGBitmapInfo bitmap_info = static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipFirst) | kCGBitmapByteOrder32Little;
   CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, pixels.data(), pixels.size(), nullptr);
   CGImageRef image = CGImageCreate(width, height, 8, 32, bytes_per_row, color_space, bitmap_info, provider, nullptr,
                                    false, kCGRenderingIntentDefault);
   NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
   CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
   bool written = false;

   if (image != nullptr && destination != nullptr) {
      CGImageDestinationAddImage(destination, image, nullptr);
      written = CGImageDestinationFinalize(destination);
   }

   if (destination != nullptr) {
      CFRelease(destination);
   }

   if (image != nullptr) {
      CGImageRelease(image);
   }

   CGDataProviderRelease(provider);
   CGColorSpaceRelease(color_space);

   return written;
}

// Starts every attempt from the captured frame, so effects that were still
// building when an earlier attempt drew leave nothing behind in the result.
bool render_once(Frame &frame, PSFXClipPlanes clip, uint64_t epoch, double max_frame_ms, bool &gpu_failed) {
   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   [blit copyFromTexture:frame.source toTexture:frame.scene];
   [blit endEncoding];

   id<MTLTexture> depth = frame.depth != nil ? ps_fx_snapshot_depth(command_buffer, frame.depth) : nil;
   bool encoded = ps_fx_render(command_buffer, PSFXStage::after_ui, frame.scene, depth, clip, epoch);

   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   double gpu_ms = (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1000.0;
   bool failed = command_buffer.status == MTLCommandBufferStatusError;
   bool too_slow = max_frame_ms > 0.0 && gpu_ms > max_frame_ms;

   if (failed || too_slow) {
      fprintf(stderr, "stopping: %s (%.1f ms on the GPU)\n",
              failed ? command_buffer.error.localizedDescription.UTF8String : "a frame was too slow", gpu_ms);
      gpu_failed = true;
   }

   return encoded;
}

}  // namespace

int ps_render_frame_command(int argc, char **argv) {
   Options options;

   if (!parse(argc, argv, options)) {
      fprintf(stderr, "usage: prismshade-render frame --color <frame.png> --preset <preset.ini> --out <out.png> "
                      "[--depth <depth.f32>] [--near 0.1] [--far 3000] [--seed 0] [--timeout 120] "
                      "[--max-frame-ms 250]\n");

      return 2;
   }

   Frame frame;
   frame.device = MTLCreateSystemDefaultDevice();
   frame.queue = [frame.device newCommandQueue];

   if (frame.device == nil || frame.queue == nil || !load_color(frame, options.color)) {
      return 1;
   }

   if (!options.depth.empty() && !load_depth(frame, options.depth)) {
      return 1;
   }

   if (!ps_render_start_runtime(options.preset)) {
      return 1;
   }

   PSFXFrameClock clock;
   clock.seed = options.seed;
   ps_fx_set_frame_clock(clock);

   Clock::time_point start = Clock::now();
   uint64_t epoch = 1;
   bool complete = false;
   bool gpu_failed = false;

   while (!complete && !gpu_failed
          && std::chrono::duration<double>(Clock::now() - start).count() < options.timeout_seconds) {
      bool encoded = render_once(frame, options.clip, epoch++, options.max_frame_ms, gpu_failed);
      complete = !gpu_failed && ps_render_effects_complete(encoded);

      if (!complete) {
         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }
   }

   ps_render_print_effects();

   std::string fault_notice = ps_fx_summary().fault_notice;

   if (!fault_notice.empty()) {
      fprintf(stderr, "%s\n", fault_notice.c_str());
   }

   // A frame the GPU discarded, or stopped early, holds whatever the attempt left
   // behind, so nothing is written from it.
   if (gpu_failed) {
      fprintf(stderr, "no usable frame: the GPU did not finish it\n");

      return 1;
   }

   if (!complete) {
      PSFXRuntimeSummary summary = ps_fx_summary();
      fprintf(stderr, "no complete frame within %.0f s: %s\n", options.timeout_seconds,
              summary.bypass_reason.empty() ? "effects did not all draw" : summary.bypass_reason.c_str());

      return 1;
   }

   if (!write_png(frame.scene, options.out)) {
      fprintf(stderr, "could not write %s\n", options.out.c_str());

      return 1;
   }

   printf("rendered %s in %.2f s\n", options.out.c_str(), std::chrono::duration<double>(Clock::now() - start).count());

   return 0;
}
