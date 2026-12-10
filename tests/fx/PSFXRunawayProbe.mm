#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include "PSFXBuild.h"
#include "PSFXCompiler.h"
#include "PSFXUniforms.h"

// Measurements behind the effect loop cap (ADR 0066), not a check. They load the GPU, so
// they are run by hand and not by verify:
//
//   prismshade_fx_runaway_probe mxao <qUINT Shaders folder> <width> <height>
//      GPU time of stock qUINT MXAO with Sample Quality Auto and radius 13.681 as the
//      raw reversed depth comes closer to the camera. Stops once a frame takes 150 ms.
//
//   prismshade_fx_runaway_probe time <effect file> <technique> <width> <height> [include folders]
//      Median and fastest GPU time of one technique over 30 frames. With
//      PS_PROBE_PRINT_MSL set, prints the effect's generated Metal source instead.
//
//   prismshade_fx_runaway_probe stop
//      Whether a fragment loop sees a flag the CPU sets while the GPU runs it.

namespace fs = std::filesystem;

namespace {

constexpr double kStopAfterMs = 150.0;

double gpu_ms(id<MTLCommandBuffer> command_buffer) {
   return (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1000.0;
}

id<MTLTexture> make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
   descriptor.storageMode = MTLStorageModeShared;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

   return [device newTextureWithDescriptor:descriptor];
}

size_t variable_named(const PSFXUniformStore &store, const std::string &name) {
   for (size_t index = 0; index < store.variables().size(); index++) {
      if (store.variables()[index].info.name == name) {
         return index;
      }
   }

   return SIZE_MAX;
}

// ReShade.fxh's linearization for reversed input, near 1 and far 1000.
double linear_depth(double raw) {
   double depth = 1.0 - raw;

   return depth / (1000.0 - depth * 999.0);
}

int probe_mxao(id<MTLDevice> device, const fs::path &shaders, uint32_t width, uint32_t height) {
   id<MTLCommandQueue> queue = [device newCommandQueue];
   MTLPixelFormat format = MTLPixelFormatBGRA8Unorm;

   PSFXCompileRequest request;
   request.source_file = shaders / "qUINT_mxao.fx";
   request.include_paths = {shaders};
   request.buffer_width = width;
   request.buffer_height = height;
   request.color_format = ps_fx_reshade_format(format);
   request.color_bit_depth = ps_fx_format_bit_depth(format);
   request.msl_version = ps_fx_msl_version_for(device);

   PSFXCompileResult compiled = ps_fx_compile_on_large_stack(request);

   if (!compiled.success) {
      printf("does not compile:\n%s\n", compiled.errors.c_str());
      return 1;
   }

   PSFXFrameConfig config;
   config.device = device;
   config.width = width;
   config.height = height;
   config.color_format = format;
   config.msl_version = ps_fx_msl_version_for(device);
   config.texture_search_paths = {shaders.parent_path() / "Textures"};

   PSFXTextureRegistry registry;
   std::string errors;
   std::shared_ptr<PSFXBuiltEffect> built = ps_fx_build_effect(config, compiled, registry, queue, 0, errors);

   if (built == nullptr) {
      printf("does not build:\n%s\n", errors.c_str());
      return 1;
   }

   const PSFXBuiltTechnique *technique = nullptr;

   for (const PSFXBuiltTechnique &candidate : built->techniques) {
      if (candidate.name == "MXAO") {
         technique = &candidate;
      }
   }

   if (technique == nullptr) {
      printf("no MXAO technique\n");
      return 1;
   }

   PSFXFrameTargets targets;
   targets.backbuffer = make_texture(device, format, width, height);
   targets.color = make_texture(device, format, width, height);
   targets.backbuffer_srgb = [targets.backbuffer newTextureViewWithPixelFormat:ps_fx_srgb_variant(format)];
   targets.color_srgb = [targets.color newTextureViewWithPixelFormat:ps_fx_srgb_variant(format)];
   targets.empty = make_texture(device, MTLPixelFormatRGBA8Unorm, 1, 1);
   targets.stencil = registry.stencil;
   targets.depth = make_texture(device, MTLPixelFormatR32Float, width, height);

   PSFXUniformStore uniforms;
   uniforms.assign(compiled.module);

   int32_t automatic = 7;
   float radius = 13.681f;
   uniforms.set_ints(variable_named(uniforms, "MXAO_GLOBAL_SAMPLE_QUALITY_PRESET"), &automatic, 1);
   uniforms.set_floats(variable_named(uniforms, "MXAO_SAMPLE_RADIUS"), &radius, 1);

   size_t uniform_bytes = std::max<size_t>({uniforms.storage().size(), built->uniform_bytes, 16});
   std::vector<uint32_t> grey(static_cast<size_t>(width) * height, 0xff808080u);
   uint32_t random_state = 1;
   const double raws[] = {0.0, 0.01, 0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95, 0.99, 0.999, 1.0};

   printf("MXAO Auto, radius 13.681, %ux%u\n", width, height);
   printf("  raw depth  linear      Auto samples  GPU ms\n");

   for (double raw : raws) {
      std::vector<float> depth(static_cast<size_t>(width) * height, static_cast<float>(raw));
      [targets.depth replaceRegion:MTLRegionMake2D(0, 0, width, height)
                       mipmapLevel:0
                         withBytes:depth.data()
                       bytesPerRow:width * sizeof(float)];

      double slowest = 0.0;

      for (unsigned frame = 0; frame < 3; frame++) {
         [targets.backbuffer replaceRegion:MTLRegionMake2D(0, 0, width, height)
                               mipmapLevel:0
                                 withBytes:grey.data()
                               bytesPerRow:width * 4];

         PSFXFrameInputs inputs;
         inputs.frame_count = frame;
         inputs.frame_time_ms = 16.0;
         inputs.depth_ready = true;
         uniforms.update_specials(inputs, random_state);

         id<MTLBuffer> buffer = [device newBufferWithLength:uniform_bytes options:MTLResourceStorageModeShared];
         std::memcpy(buffer.contents, uniforms.storage().data(), uniforms.storage().size());
         targets.uniforms = buffer;

         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         ps_fx_encode_technique(command_buffer, *technique, targets);
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         if (command_buffer.status == MTLCommandBufferStatusError) {
            printf("  GPU error: %s\n", command_buffer.error.localizedDescription.UTF8String);
            return 1;
         }

         slowest = std::max(slowest, gpu_ms(command_buffer));
      }

      double linear = linear_depth(raw);
      printf("  %-9.3f  %-10.6f  %-12.0f  %.2f\n", raw, linear, 2.0 + std::floor(0.05 * radius / linear), slowest);

      if (slowest > kStopAfterMs) {
         printf("  stopped: a frame took over %.0f ms\n", kStopAfterMs);
         break;
      }

      // Long frames back to back starve the window server, and macOS then ends the
      // command buffer as impacting interactivity.
      std::this_thread::sleep_for(std::chrono::milliseconds(250));
   }

   return 0;
}

// Median GPU time of one technique at a frame size, on a depth gradient from far at the
// top to 0.9 at the bottom and a patterned frame.
int probe_time(id<MTLDevice> device, const fs::path &file, const std::string &name, uint32_t width,
               uint32_t height, const std::vector<fs::path> &includes) {
   id<MTLCommandQueue> queue = [device newCommandQueue];
   MTLPixelFormat format = MTLPixelFormatBGRA8Unorm;

   PSFXCompileRequest request;
   request.source_file = file;
   request.include_paths = includes;
   request.buffer_width = width;
   request.buffer_height = height;
   request.color_format = ps_fx_reshade_format(format);
   request.color_bit_depth = ps_fx_format_bit_depth(format);
   request.msl_version = ps_fx_msl_version_for(device);

   PSFXCompileResult compiled = ps_fx_compile_on_large_stack(request);

   if (!compiled.success) {
      printf("does not compile:\n%s\n", compiled.errors.c_str());
      return 1;
   }

   if (std::getenv("PS_PROBE_PRINT_MSL") != nullptr) {
      for (const auto &[entry_name, entry] : compiled.entry_points) {
         printf("// ---- %s\n%s\n", entry_name.c_str(), entry.msl.c_str());
      }

      return 0;
   }

   PSFXFrameConfig config;
   config.device = device;
   config.width = width;
   config.height = height;
   config.color_format = format;
   config.msl_version = ps_fx_msl_version_for(device);
   config.texture_search_paths = {file.parent_path().parent_path() / "Textures"};

   PSFXTextureRegistry registry;
   std::string errors;
   std::shared_ptr<PSFXBuiltEffect> built = ps_fx_build_effect(config, compiled, registry, queue, 0, errors);

   if (built == nullptr) {
      printf("does not build:\n%s\n", errors.c_str());
      return 1;
   }

   const PSFXBuiltTechnique *technique = nullptr;

   for (const PSFXBuiltTechnique &candidate : built->techniques) {
      if (candidate.name == name) {
         technique = &candidate;
      }
   }

   if (technique == nullptr) {
      printf("no technique %s\n", name.c_str());
      return 1;
   }

   PSFXFrameTargets targets;
   targets.backbuffer = make_texture(device, format, width, height);
   targets.color = make_texture(device, format, width, height);
   targets.backbuffer_srgb = [targets.backbuffer newTextureViewWithPixelFormat:ps_fx_srgb_variant(format)];
   targets.color_srgb = [targets.color newTextureViewWithPixelFormat:ps_fx_srgb_variant(format)];
   targets.empty = make_texture(device, MTLPixelFormatRGBA8Unorm, 1, 1);
   targets.stencil = registry.stencil;
   targets.depth = make_texture(device, MTLPixelFormatR32Float, width, height);

   std::vector<float> depth(static_cast<size_t>(width) * height);
   std::vector<uint32_t> pixels(static_cast<size_t>(width) * height);

   for (uint32_t y = 0; y < height; y++) {
      for (uint32_t x = 0; x < width; x++) {
         depth[y * width + x] = 0.9f * static_cast<float>(y) / static_cast<float>(height);
         uint32_t level = 40u + ((x / 16u + y / 16u) % 2u) * 120u + (x * 97u / width);
         pixels[y * width + x] = 0xff000000u | (level << 16) | ((level / 2u) << 8) | (255u - level);
      }
   }

   [targets.depth replaceRegion:MTLRegionMake2D(0, 0, width, height)
                    mipmapLevel:0
                      withBytes:depth.data()
                    bytesPerRow:width * sizeof(float)];

   PSFXUniformStore uniforms;
   uniforms.assign(compiled.module);

   size_t uniform_bytes = std::max<size_t>({uniforms.storage().size(), built->uniform_bytes, 16});
   uint32_t random_state = 1;
   std::vector<double> times;

   for (unsigned frame = 0; frame < 35; frame++) {
      [targets.backbuffer replaceRegion:MTLRegionMake2D(0, 0, width, height)
                            mipmapLevel:0
                              withBytes:pixels.data()
                            bytesPerRow:width * 4];

      PSFXFrameInputs inputs;
      inputs.frame_count = frame;
      inputs.frame_time_ms = 16.0;
      inputs.depth_ready = true;
      uniforms.update_specials(inputs, random_state);

      id<MTLBuffer> buffer = [device newBufferWithLength:uniform_bytes options:MTLResourceStorageModeShared];
      std::memcpy(buffer.contents, uniforms.storage().data(), uniforms.storage().size());
      targets.uniforms = buffer;

      id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
      ps_fx_encode_technique(command_buffer, *technique, targets);
      [command_buffer commit];
      [command_buffer waitUntilCompleted];

      if (command_buffer.status == MTLCommandBufferStatusError) {
         printf("GPU error: %s\n", command_buffer.error.localizedDescription.UTF8String);
         return 1;
      }

      if (frame >= 5) {
         times.push_back(gpu_ms(command_buffer));
      }
   }

   std::sort(times.begin(), times.end());
   printf("%s %s %ux%u: median %.3f ms, fastest %.3f ms\n", file.filename().c_str(), name.c_str(), width, height,
          times[times.size() / 2], times.front());

   return 0;
}

const char *kStopSource = R"(
#include <metal_stdlib>
using namespace metal;

struct Out { float4 position [[position]]; };

vertex Out stop_vertex(uint id [[vertex_id]]) {
   float2 uv = float2(id == 2 ? 2.0 : 0.0, id == 1 ? 2.0 : 0.0);
   Out out;
   out.position = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
   return out;
}

#define STOP_LOOP(CHECK) \
   float value = in.position.x * 0.001; \
   uint i = 0; \
   for (; i < cap; i++) { \
      if ((i & 63u) == 0u && (CHECK)) { break; } \
      value = fract(value * 1.618 + sin(value + float(i))); \
   } \
   return float4(value, float(i) / float(cap), 0.0, 1.0);

fragment float4 stop_relaxed(Out in [[stage_in]], device atomic_uint *stop [[buffer(0)]], constant uint &cap [[buffer(1)]]) {
   STOP_LOOP(atomic_load_explicit(stop, memory_order_relaxed) != 0u)
}

fragment float4 stop_rmw(Out in [[stage_in]], device atomic_uint *stop [[buffer(0)]], constant uint &cap [[buffer(1)]]) {
   STOP_LOOP(atomic_fetch_or_explicit(stop, 0u, memory_order_relaxed) != 0u)
}

fragment float4 stop_volatile(Out in [[stage_in]], volatile device uint *stop [[buffer(0)]], constant uint &cap [[buffer(1)]]) {
   STOP_LOOP(*stop != 0u)
}
)";

struct StopRun {
   double gpu = 0.0;
   double wall = 0.0;
};

StopRun run_stop(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline,
                 id<MTLTexture> target, uint32_t cap, int set_after_ms) {
   id<MTLBuffer> stop = [device newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
   std::memset(stop.contents, 0, sizeof(uint32_t));

   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];
   [encoder setFragmentBuffer:stop offset:0 atIndex:0];
   [encoder setFragmentBytes:&cap length:sizeof(cap) atIndex:1];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];

   if (set_after_ms == -2) {
      reinterpret_cast<std::atomic<uint32_t> *>(stop.contents)->store(1, std::memory_order_relaxed);
   }

   auto start = std::chrono::steady_clock::now();
   [command_buffer commit];

   if (set_after_ms >= 0) {
      std::this_thread::sleep_for(std::chrono::milliseconds(set_after_ms));
      reinterpret_cast<std::atomic<uint32_t> *>(stop.contents)->store(1, std::memory_order_relaxed);
   }

   [command_buffer waitUntilCompleted];

   StopRun run;
   run.gpu = gpu_ms(command_buffer);
   run.wall = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();

   return run;
}

int probe_stop_with(id<MTLDevice> device, id<MTLLibrary> library, NSString *fragment) {
   NSError *error = nil;
   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
   descriptor.vertexFunction = [library newFunctionWithName:@"stop_vertex"];
   descriptor.fragmentFunction = [library newFunctionWithName:fragment];
   descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;

   id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];

   if (pipeline == nil) {
      printf("no pipeline: %s\n", error.localizedDescription.UTF8String);
      return 1;
   }

   id<MTLCommandQueue> queue = [device newCommandQueue];
   id<MTLTexture> target = make_texture(device, MTLPixelFormatRGBA8Unorm, 512, 512);

   // Size the loop so one frame takes about 600 ms when nothing stops it.
   uint32_t cap = 256;
   StopRun calibration = run_stop(device, queue, pipeline, target, cap, -1);

   while (calibration.gpu < 60.0 && cap < (1u << 30)) {
      cap *= 2;
      calibration = run_stop(device, queue, pipeline, target, cap, -1);
   }

   cap = static_cast<uint32_t>(std::min(double(1u << 30), cap * 600.0 / std::max(calibration.gpu, 1.0)));

   printf("%s: loop of %u iterations a pixel on 512x512\n", fragment.UTF8String, cap);

   StopRun before = run_stop(device, queue, pipeline, target, cap, -2);
   printf("  flag set before the frame:   GPU %.1f ms\n", before.gpu);

   StopRun unstopped = run_stop(device, queue, pipeline, target, cap, -1);
   printf("  nothing stops it:            GPU %.1f ms\n", unstopped.gpu);

   for (int after : {5, 20, 60, 150, 300}) {
      StopRun stopped = run_stop(device, queue, pipeline, target, cap, after);
      printf("  CPU sets the flag at %3d ms: GPU %.1f ms\n", after, stopped.gpu);
   }

   return 0;
}

int probe_stop(id<MTLDevice> device) {
   NSError *error = nil;
   id<MTLLibrary> library = [device newLibraryWithSource:@(kStopSource) options:nil error:&error];

   if (library == nil) {
      printf("does not compile: %s\n", error.localizedDescription.UTF8String);
      return 1;
   }

   int failures = 0;

   for (NSString *fragment in @[ @"stop_relaxed", @"stop_rmw", @"stop_volatile" ]) {
      failures += probe_stop_with(device, library, fragment);
   }

   return failures;
}

}  // namespace

int main(int argc, char **argv) {
   @autoreleasepool {
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         printf("no Metal device\n");
         return 1;
      }

      printf("GPU %s\n", device.name.UTF8String);

      bool wants_mxao = argc == 5 && std::strcmp(argv[1], "mxao") == 0;
      bool wants_stop = argc == 2 && std::strcmp(argv[1], "stop") == 0;

      if (wants_mxao) {
         return probe_mxao(device, argv[2], static_cast<uint32_t>(std::atoi(argv[3])),
                           static_cast<uint32_t>(std::atoi(argv[4])));
      }

      if (wants_stop) {
         return probe_stop(device);
      }

      if (argc >= 6 && std::strcmp(argv[1], "time") == 0) {
         std::vector<fs::path> includes;

         for (int index = 6; index < argc; index++) {
            includes.emplace_back(argv[index]);
         }

         return probe_time(device, argv[2], argv[3], static_cast<uint32_t>(std::atoi(argv[4])),
                           static_cast<uint32_t>(std::atoi(argv[5])), includes);
      }

      printf("usage: %s mxao <qUINT Shaders folder> <width> <height> | stop\n", argv[0]);
      return 2;
   }
}
