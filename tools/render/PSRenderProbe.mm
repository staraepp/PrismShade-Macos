#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "PSClipFormat.h"
#include "PSClipFrames.h"
#include "PSClipReader.h"
#include "PSFXRender.h"
#include "PSFXRuntime.h"
#include "PSRenderHost.h"

// prismshade-render probe: one recorded frame exactly as the editor and an export see it,
// for comparing a recording with what the game drew.
//
//   prismshade-render probe --clip <recording.prismclip> --frame <index> --out <prefix>
//                           [--preset <preset.ini>] [--warmup <frames>] [--timeout 120]
//                           [--max-frame-ms 250]
//
// Writes <prefix>.color.rgba8, the decoded frame before effects, <prefix>.depth.f32, the
// depth effects are given (Roblox's reversed-Z values again, at the depth's stored size,
// absent when the frame has none) and <prefix>.json. With --preset it also writes
// <prefix>.effects.rgba8, the frame after effects, rendered as an export renders it: the
// effects settle on the first frame, their history is reset, and every frame from
// --warmup frames before the asked one (none by default) is drawn in order. The image
// files are raw rows from the top, RGBA in 8 bits a channel or one float a pixel, as the
// game's input dump (PS_FX_INPUT_DUMP) writes them, so the two compare directly.

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

struct Options {
   fs::path clip;
   fs::path out;
   fs::path preset;
   int64_t frame = -1;
   uint32_t warmup = 0;
   double timeout_seconds = 120.0;
   double max_frame_ms = 250.0;
};

bool parse(int argc, char **argv, Options &options) {
   for (int index = 2; index < argc; index++) {
      std::string argument = argv[index];

      if (index + 1 >= argc) {
         fprintf(stderr, "%s needs a value\n", argument.c_str());

         return false;
      }

      std::string value = argv[++index];
      char *end = nullptr;
      double number = std::strtod(value.c_str(), &end);
      bool numeric = !value.empty() && *end == '\0' && number >= 0.0;
      bool whole = numeric && number == std::floor(number) && number <= 4294967295.0;

      if (argument == "--clip") {
         options.clip = fs::u8path(value);
      } else if (argument == "--out") {
         options.out = fs::u8path(value);
      } else if (argument == "--preset") {
         options.preset = fs::u8path(value);
      } else if (argument == "--frame" && whole) {
         options.frame = int64_t(number);
      } else if (argument == "--warmup" && whole) {
         options.warmup = uint32_t(number);
      } else if (argument == "--timeout" && numeric && number > 0.0) {
         options.timeout_seconds = number;
      } else if (argument == "--max-frame-ms" && numeric) {
         options.max_frame_ms = number;
      } else {
         fprintf(stderr, "%s %s is not understood\n", argument.c_str(), value.c_str());

         return false;
      }
   }

   return !options.clip.empty() && !options.out.empty() && options.frame >= 0;
}

fs::path with_suffix(const fs::path &prefix, const char *suffix) {
   return fs::path(prefix.string() + suffix);
}

bool write_file(const fs::path &path, const void *bytes, size_t length) {
   fs::path partial = fs::path(path.string() + ".partial");

   {
      std::ofstream stream(partial, std::ios::binary | std::ios::trunc);
      stream.write(static_cast<const char *>(bytes), std::streamsize(length));

      if (!stream) {
         return false;
      }
   }

   std::error_code error;
   fs::rename(partial, path, error);

   return !error;
}

// The scene texture's pixels as RGBA rows from the top.
std::vector<uint8_t> read_scene(id<MTLTexture> scene) {
   size_t width = scene.width;
   size_t height = scene.height;
   std::vector<uint8_t> pixels(width * height * 4);

   [scene getBytes:pixels.data() bytesPerRow:width * 4 fromRegion:MTLRegionMake2D(0, 0, width, height)
       mipmapLevel:0];

   bool stored_as_bgra = scene.pixelFormat == MTLPixelFormatBGRA8Unorm
      || scene.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;

   if (stored_as_bgra) {
      for (size_t pixel = 0; pixel < width * height; pixel++) {
         std::swap(pixels[pixel * 4 + 0], pixels[pixel * 4 + 2]);
      }
   }

   return pixels;
}

// Unpacks the uploaded depth codes as the effects pass does and reads the values back.
bool read_depth(PSClipGpu &gpu, std::vector<float> &values) {
   size_t width = gpu.depth.width;
   size_t height = gpu.depth.height;
   id<MTLBuffer> bytes = [gpu.device newBufferWithLength:width * height * sizeof(float)
                                                 options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];

   if (bytes == nil || command_buffer == nil) {
      return false;
   }

   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];
   [encoder setComputePipelineState:gpu.unpack_depth];
   [encoder setTexture:gpu.depth_codes atIndex:0];
   [encoder setTexture:gpu.depth atIndex:1];
   [encoder dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
   [encoder endEncoding];

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:gpu.depth
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:bytes
       destinationOffset:0
  destinationBytesPerRow:width * sizeof(float)
destinationBytesPerImage:width * height * sizeof(float)];
   [blit endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   if (command_buffer.status != MTLCommandBufferStatusCompleted) {
      return false;
   }

   const float *start = static_cast<const float *>(bytes.contents);
   values.assign(start, start + width * height);

   return true;
}

std::string json_text(const std::string &text) {
   std::string quoted = "\"";

   for (char character : text) {
      if (character == '"' || character == '\\') {
         quoted += '\\';
      }

      quoted += character;
   }

   return quoted + "\"";
}

}  // namespace

int ps_render_probe_command(int argc, char **argv) {
   Options options;

   if (!parse(argc, argv, options)) {
      fprintf(stderr, "usage: prismshade-render probe --clip <recording.prismclip> --frame <index> --out <prefix> "
                      "[--preset <preset.ini>] [--warmup <frames>] [--timeout 120] [--max-frame-ms 250]\n");

      return 2;
   }

   Clock::time_point started = Clock::now();
   PSClip clip = ps_clip_open(options.clip);

   if (!clip.valid) {
      fprintf(stderr, "%s cannot be probed: %s\n", options.clip.c_str(), clip.problem.c_str());

      return 1;
   }

   uint32_t asked = uint32_t(options.frame);

   if (asked >= clip.frames.size()) {
      fprintf(stderr, "%s has no frame %u; it holds %zu\n", options.clip.c_str(), asked, clip.frames.size());

      return 1;
   }

   bool effects = !options.preset.empty();
   uint32_t first = effects ? asked - std::min(asked, options.warmup) : asked;
   std::string problem;
   PSClipGpu gpu;
   PSClipReader reader;
   const PSClipInfo &info = clip.info;

   bool opened = ps_clip_gpu_make(gpu, info, info.width, info.height, info.width, info.height, problem)
      && reader.open(options.clip, clip, first, problem);

   if (!opened) {
      fprintf(stderr, "%s cannot be probed: %s\n", options.clip.c_str(), problem.c_str());

      return 1;
   }

   PSClipDecoded decoded;
   auto upload = [&gpu, &decoded, &problem]() {
      return ps_clip_upload(decoded.color, gpu.scene, "color.mov", problem)
         && ps_clip_upload(decoded.depth, gpu.depth_codes, "depth.mov", problem);
   };

   if (!ps_clip_decode(reader, first, decoded, problem)) {
      fprintf(stderr, "frame %u could not be read: %s\n", first, problem.empty() ? "past the end" : problem.c_str());

      return 1;
   }

   if (effects) {
      if (!ps_render_start_runtime(options.preset)) {
         return 1;
      }

      bool needs_depth = (clip.frames[first].flags & kPSClipFrameDepthValid) != 0;
      bool settled = false;
      size_t expected_drawn = 0;

      while (!settled && std::chrono::duration<double>(Clock::now() - started).count() < options.timeout_seconds) {
         bool encoded = false;

         if (!upload() || !ps_clip_render(gpu, clip, first, true, true, options.max_frame_ms, encoded, problem)) {
            fprintf(stderr, "%s\n", problem.c_str());

            return 1;
         }

         settled = ps_clip_effects_settled(encoded, needs_depth, gpu.device, expected_drawn);

         if (!settled) {
            std::this_thread::sleep_for(std::chrono::milliseconds(16));
         }
      }

      ps_render_print_effects();
      ps_render_print_failed_effect_warnings();

      if (!settled) {
         PSFXRuntimeSummary summary = ps_fx_summary();
         fprintf(stderr, "the effects were not ready within %.0f s: %s\n", options.timeout_seconds,
                 summary.bypass_reason.empty() ? "they did not all draw" : summary.bypass_reason.c_str());

         return 1;
      }

      id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
      ps_fx_reset_history(command_buffer);
      [command_buffer commit];
      [command_buffer waitUntilCompleted];
   }

   std::vector<uint8_t> input;
   std::vector<uint8_t> output;
   std::vector<float> depth;
   bool depth_read = false;

   for (uint32_t index = first; index <= asked; index++) {
      bool have_frame = index == first || ps_clip_decode(reader, index, decoded, problem);

      if (!have_frame || !upload()) {
         fprintf(stderr, "frame %u could not be read: %s\n", index, problem.empty() ? "past the end" : problem.c_str());

         return 1;
      }

      if (index == asked) {
         input = read_scene(gpu.scene);
         depth_read = read_depth(gpu, depth);
      }

      bool encoded = false;

      if (effects && !ps_clip_render(gpu, clip, index, true, false, options.max_frame_ms, encoded, problem)) {
         fprintf(stderr, "%s\n", problem.c_str());

         return 1;
      }

      if (effects && index == asked) {
         output = read_scene(gpu.scene);
      }
   }

   const PSClipFrame &frame = clip.frames[asked];
   bool depth_valid = (frame.flags & kPSClipFrameDepthValid) != 0;
   bool written = write_file(with_suffix(options.out, ".color.rgba8"), input.data(), input.size())
      && (!depth_valid || !depth_read
          || write_file(with_suffix(options.out, ".depth.f32"), depth.data(), depth.size() * sizeof(float)))
      && (!effects || write_file(with_suffix(options.out, ".effects.rgba8"), output.data(), output.size()));

   char json[1024];
   snprintf(json, sizeof(json),
            "{\n  \"width\": %u,\n  \"height\": %u,\n  \"depthWidth\": %u,\n  \"depthHeight\": %u,\n"
            "  \"sourceWidth\": %u,\n  \"sourceHeight\": %u,\n  \"frame\": %u,\n  \"warmupFrames\": %u,\n"
            "  \"hostTimeNs\": %llu,\n  \"depthValid\": %s,\n  \"depthNear\": %.9g,\n  \"depthFar\": %.9g,\n"
            "  \"clipPlanes\": %s,\n  \"preset\": %s\n}\n",
            info.width, info.height, info.depth_width, info.depth_height, info.source_width, info.source_height, asked,
            asked - first, (unsigned long long)frame.host_time_ns, depth_valid && depth_read ? "true" : "false",
            frame.near_plane, frame.far_plane, json_text(info.clip_planes).c_str(),
            effects ? json_text(options.preset.u8string()).c_str() : "null");

   std::string json_body = json;
   written = written && write_file(with_suffix(options.out, ".json"), json_body.data(), json_body.size());

   if (!written) {
      fprintf(stderr, "could not write the probe beside %s\n", options.out.c_str());

      return 1;
   }

   printf("probe %s frame %u %ux%u depth %s%s\n", options.out.c_str(), asked, info.width, info.height,
          depth_valid && depth_read ? "yes" : "no", effects ? " with effects" : "");

   return 0;
}
