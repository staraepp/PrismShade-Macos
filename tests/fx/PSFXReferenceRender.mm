#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <thread>
#include <vector>

#include "PSFXRender.h"
#include "PSFXRuntime.h"

// Renders one fixed image and one fixed depth buffer through the ReShade FX
// runtime, at the stage a ReShade-like session uses (after the UI, on an 8-bit
// BGRA frame), and writes the result as raw RGBA8. The same inputs and the same
// preset go through real ReShade elsewhere, so the two outputs can be compared.
//
//   prismshade_fx_reference_render --effects <dir> [--effects <dir> ...]
//        --color <rgba8> --depth <f32> --width W --height H --preset <ini>
//        --out <rgba8> [--definitions A=1,B=2] [--frames N] [--timeout s]
//        [--measured-fov degrees]
//
// The color file is W*H*4 bytes of RGBA8. The depth file is W*H float32 values as
// the game writes them (reversed-Z, sky at 0). --frames counts the frames run once
// every effect is ready (4 by default): effects that adapt over time, such as
// qUINT Bloom's exposure, need as many frames as the reference run had. The run uses
// a scratch HOME so no personal ReShade.ini or preset is touched. PS_STEADY_EFFECTS=1 renders
// with Steady effects on, smoothing in the image only, since there is no camera.
// --measured-fov stands in for the game's measured camera (ADR 0055): a preset with
// PrismShadeMeasuredFov=1 then gives its field-of-view uniforms that angle.

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

struct Options {
   std::vector<fs::path> effects;
   fs::path color;
   fs::path depth;
   fs::path preset;
   fs::path out;
   std::string definitions = "RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=1000.0,RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN=0,"
                             "RESHADE_DEPTH_INPUT_IS_REVERSED=1,RESHADE_DEPTH_INPUT_IS_LOGARITHMIC=0";
   NSUInteger width = 0;
   NSUInteger height = 0;
   double timeout_seconds = 240.0;
   int settle_frames = 4;
   float measured_fov = 0.0f;
};

std::vector<unsigned char> read_bytes(const fs::path &path) {
   std::ifstream stream(path, std::ios::binary);

   return std::vector<unsigned char>(std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>());
}

void write_text(const fs::path &path, const std::string &text) {
   std::ofstream stream(path, std::ios::binary | std::ios::trunc);
   stream << text;
}

std::string search_path_list(const std::vector<fs::path> &paths) {
   std::string list;

   for (const fs::path &path : paths) {
      list += (list.empty() ? "" : ",") + path.u8string() + "/**";
   }

   return list;
}

bool parse(int argc, char **argv, Options &options) {
   for (int index = 1; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (argument == "--effects" && has_value) {
         options.effects.push_back(argv[++index]);
      } else if (argument == "--color" && has_value) {
         options.color = argv[++index];
      } else if (argument == "--depth" && has_value) {
         options.depth = argv[++index];
      } else if (argument == "--preset" && has_value) {
         options.preset = argv[++index];
      } else if (argument == "--out" && has_value) {
         options.out = argv[++index];
      } else if (argument == "--definitions" && has_value) {
         options.definitions = argv[++index];
      } else if (argument == "--width" && has_value) {
         options.width = static_cast<NSUInteger>(atoi(argv[++index]));
      } else if (argument == "--height" && has_value) {
         options.height = static_cast<NSUInteger>(atoi(argv[++index]));
      } else if (argument == "--timeout" && has_value) {
         options.timeout_seconds = atof(argv[++index]);
      } else if (argument == "--frames" && has_value) {
         options.settle_frames = atoi(argv[++index]);
      } else if (argument == "--measured-fov" && has_value) {
         options.measured_fov = static_cast<float>(atof(argv[++index]));
      } else {
         fprintf(stderr, "unknown argument %s\n", argument.c_str());

         return false;
      }
   }

   bool has_inputs = !options.effects.empty() && !options.color.empty() && !options.depth.empty();
   bool has_outputs = !options.preset.empty() && !options.out.empty();

   return has_inputs && has_outputs && options.width > 0 && options.height > 0;
}

struct Frame {
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   id<MTLTexture> scene = nil;
   id<MTLTexture> depth = nil;
   std::vector<uint8_t> bgra;
   uint64_t epoch = 1;
};

void make_targets(Frame &frame, NSUInteger width, NSUInteger height) {
   MTLTextureDescriptor *color = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
   color.storageMode = MTLStorageModeShared;
   color.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
   frame.scene = [frame.device newTextureWithDescriptor:color];

   MTLTextureDescriptor *depth = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
   depth.storageMode = MTLStorageModePrivate;
   depth.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   frame.depth = [frame.device newTextureWithDescriptor:depth];
}

void upload_depth(Frame &frame, const std::vector<unsigned char> &values) {
   id<MTLBuffer> buffer = [frame.device newBufferWithBytes:values.data()
                                                    length:values.size()
                                                   options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   [blit copyFromBuffer:buffer
           sourceOffset:0
      sourceBytesPerRow:frame.depth.width * sizeof(float)
    sourceBytesPerImage:values.size()
             sourceSize:MTLSizeMake(frame.depth.width, frame.depth.height, 1)
              toTexture:frame.depth
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
   [blit endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];
}

void refill_scene(Frame &frame) {
   [frame.scene replaceRegion:MTLRegionMake2D(0, 0, frame.scene.width, frame.scene.height)
                  mipmapLevel:0
                    withBytes:frame.bgra.data()
                  bytesPerRow:frame.scene.width * 4];
}

// One presented frame: the composite snapshots depth, the present runs effects.
bool render_frame(Frame &frame) {
   frame.epoch++;
   refill_scene(frame);

   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   id<MTLTexture> snapshot = ps_fx_snapshot_depth(command_buffer, frame.depth);
   bool encoded = ps_fx_render(command_buffer, PSFXStage::after_ui, frame.scene, snapshot, {0.1f, 3000.0f}, frame.epoch);

   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   if (command_buffer.status == MTLCommandBufferStatusError) {
      fprintf(stderr, "GPU error: %s\n", command_buffer.error.localizedDescription.UTF8String);
   }

   return encoded;
}

bool all_enabled_ready() {
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();
   bool any_enabled = false;

   for (const PSFXTechniqueView &technique : techniques) {
      if (!technique.enabled) {
         continue;
      }

      any_enabled = true;

      bool finished = technique.status == PSFXEffectStatus::ready || technique.status == PSFXEffectStatus::failed;

      if (!finished) {
         return false;
      }
   }

   return any_enabled;
}

}  // namespace

int main(int argc, char **argv) {
   @autoreleasepool {
      Options options;

      if (!parse(argc, argv, options)) {
         fprintf(stderr, "usage: prismshade_fx_reference_render --effects <dir> --color <rgba8> --depth <f32> "
                         "--width W --height H --preset <ini> --out <rgba8>\n");

         return 2;
      }

      fs::path home = fs::temp_directory_path() / ("ps_fx_reference_" + std::to_string(getpid()));
      fs::path support = home / "support";
      fs::path preset = support / "Preset.ini";
      std::error_code error;

      fs::create_directories(support, error);
      fs::copy_file(options.preset, preset, fs::copy_options::overwrite_existing, error);

      if (error) {
         fprintf(stderr, "cannot copy the preset: %s\n", error.message().c_str());

         return 2;
      }

      write_text(support / "ReShade.ini",
                 "[GENERAL]\nEffectSearchPaths=" + search_path_list(options.effects)
                    + "\nTextureSearchPaths=" + search_path_list(options.effects)
                    + "\nPresetPath=" + preset.u8string() + "\nPreprocessorDefinitions=" + options.definitions
                    + "\n\n[PRISMSHADE]\nApplyEffectsAfterUI=1\n");

      ps_fx_set_host_paths(support, home / "fx-log.txt");
      ps_fx_steady_effects_saved();

      std::vector<unsigned char> color = read_bytes(options.color);
      std::vector<unsigned char> depth = read_bytes(options.depth);
      size_t pixels = options.width * options.height;

      if (color.size() != pixels * 4 || depth.size() != pixels * sizeof(float)) {
         fprintf(stderr, "input sizes do not match %lux%lu\n", static_cast<unsigned long>(options.width),
                 static_cast<unsigned long>(options.height));

         return 2;
      }

      Frame frame;
      frame.device = MTLCreateSystemDefaultDevice();
      frame.queue = [frame.device newCommandQueue];
      make_targets(frame, options.width, options.height);
      upload_depth(frame, depth);

      frame.bgra.resize(pixels * 4);

      for (size_t pixel = 0; pixel < pixels; pixel++) {
         frame.bgra[pixel * 4 + 0] = color[pixel * 4 + 2];
         frame.bgra[pixel * 4 + 1] = color[pixel * 4 + 1];
         frame.bgra[pixel * 4 + 2] = color[pixel * 4 + 0];
         frame.bgra[pixel * 4 + 3] = color[pixel * 4 + 3];
      }

      ps_fx_runtime_start();
      ps_fx_set_after_ui(true);
      ps_fx_set_measured_camera(options.measured_fov, 0.1f, 0.0f);

      Clock::time_point start = Clock::now();
      bool ready = false;
      int frames_after_ready = 0;

      while (std::chrono::duration<double>(Clock::now() - start).count() < options.timeout_seconds) {
         bool encoded = render_frame(frame);
         PSFXRuntimeSummary summary = ps_fx_summary();
         bool at_frame_size = summary.frame_width == options.width && summary.frame_height == options.height;

         if (encoded && at_frame_size && all_enabled_ready()) {
            ready = true;
            frames_after_ready++;
         }

         bool settled = ready && frames_after_ready >= options.settle_frames;

         if (settled) {
            break;
         }

         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.enabled) {
            fprintf(stderr, "technique %s@%s status=%d\n", technique.name.c_str(), technique.effect_name.c_str(),
                    static_cast<int>(technique.status));
         }
      }

      for (const PSFXEffectView &effect : ps_fx_effects()) {
         if (effect.status == PSFXEffectStatus::failed && effect.listed_in_preset) {
            fprintf(stderr, "effect %s failed: %s\n", effect.name.c_str(), effect.errors.c_str());
         }
      }

      if (!ready) {
         fprintf(stderr, "effects did not become ready in %.0f s\n", options.timeout_seconds);

         return 3;
      }

      // The frame that gets read back: a fresh scene, processed once.
      render_frame(frame);

      std::vector<uint8_t> result(pixels * 4);

      [frame.scene getBytes:result.data()
                bytesPerRow:options.width * 4
                 fromRegion:MTLRegionMake2D(0, 0, options.width, options.height)
                mipmapLevel:0];

      for (size_t pixel = 0; pixel < pixels; pixel++) {
         std::swap(result[pixel * 4 + 0], result[pixel * 4 + 2]);
      }

      std::ofstream stream(options.out, std::ios::binary | std::ios::trunc);
      stream.write(reinterpret_cast<const char *>(result.data()), static_cast<std::streamsize>(result.size()));
      fprintf(stderr, "rendered %s after %.2f s\n", options.out.c_str(),
              std::chrono::duration<double>(Clock::now() - start).count());
   }

   return 0;
}
