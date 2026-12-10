#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <thread>
#include <vector>

#include "PSAOEffect.h"
#include "PSAutoExposureEffect.h"
#include "PSCleanScene.h"
#include "PSCompositeBindings.h"
#include "PSDoFEffect.h"
#include "PSDoFFocusEffect.h"
#include "PSFullscreenPass.h"
#include "PSGIEffect.h"
#include "PSGpuCaps.h"
#include "PSGradeResolver.h"
#include "PSParamConvert.h"
#include "PSParamTable.h"
#include "PSParams.h"
#include "PSRenderFormats.h"
#include "PSRenderPipelineSet.h"
#include "PSRenderTarget.h"

// Renders synthetic scenes through the built-in depth effects and auto
// exposure the way the render coordinator calls them, and checks that every
// output value is finite and that the effects respond to the scene. The flare,
// god rays, SSR, bloom, the composite and the clarity, sharpening and deband
// passes are still encoded inside the coordinator; they are bound here the same
// way, in RGBA16Float so a non-finite value stays visible.
//
//   prismshade_effect_check [--width 320] [--height 180] [--sweep] [--history]
//                           [--timing [--set name=value]...]
//
// Scenes cover a stepped depth layout, the same colors at Roblox-like distances,
// black, the brightest value the color format holds, all sky and everything at
// the near plane, in the scene formats Roblox has been observed to use. This renders on the GPU; each frame is a
// few fullscreen passes on a small target.

namespace {

struct Options {
   NSUInteger width = 320;
   NSUInteger height = 180;
   bool sweep = false;
   bool history = false;
   bool timing = false;
   std::vector<std::pair<int, float>> timing_overrides;
   std::string timing_override_list;
};

struct StageTime {
   const char *name;
   double gpu_ms;
};

using StageTimes = std::vector<StageTime>;

double gpu_milliseconds(id<MTLCommandBuffer> commands) {
   return (commands.GPUEndTime - commands.GPUStartTime) * 1000.0;
}

// The checks take new targets for the bloom, composite and finishing passes on
// every call, so a pass that leaves pixels unwritten cannot pass on an earlier
// result. The timing mode keeps them across frames instead: the first use of a
// new 1920x1080 target costs more GPU time than the composite shading itself.
struct PassTiming {
   std::vector<id<MTLTexture>> targets;
   size_t next_target = 0;
   double gpu_ms = 0.0;
};

id<MTLTexture> pass_target(PassTiming *timing, id<MTLDevice> device, NSUInteger width, NSUInteger height,
                           MTLPixelFormat format = MTLPixelFormatRGBA16Float) {
   if (timing == nullptr) {
      return ps_render_target_create(device, format, width, height, NO);
   }

   if (timing->next_target == timing->targets.size()) {
      timing->targets.push_back(nil);
   }

   __strong id<MTLTexture> &target = timing->targets[timing->next_target++];
   bool matches = target != nil && target.width == width && target.height == height && target.pixelFormat == format;

   if (!matches) {
      target = ps_render_target_create(device, format, width, height, NO);
   }

   return target;
}

using ParamAdjustment = std::function<void(PSParams *params)>;

struct Scene {
   const char *name;
   std::function<void(float u, float v, float *rgba)> color;
   std::function<float(float u, float v)> depth;
};

struct Readback {
   std::vector<float> values;
   size_t channels = 0;
};

struct SSROutput {
   bool active = false;
   id<MTLTexture> reflection = nil;
   id<MTLTexture> depth = nil;
   id<MTLTexture> metadata = nil;
};

struct FrameResult {
   id<MTLTexture> flare = nil;
   id<MTLTexture> godrays = nil;
   PSAOOutput ao;
   SSROutput ssr;
   PSGIOutput gi;
   PSDoFOutput dof;
   PSParams params;
   float ev = 0.0f;
   float focus = 0.0f;
};

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

const char *format_name(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatRGB10A2Unorm:
         return "RGB10A2Unorm";
      case MTLPixelFormatRGBA16Float:
         return "RGBA16Float";
      case MTLPixelFormatBGRA8Unorm:
         return "BGRA8Unorm";
      default:
         return "other";
   }
}

float brightest_value(MTLPixelFormat format) {
   return format == MTLPixelFormatRGBA16Float ? 60000.0f : 1.0f;
}

// Reversed-Z, as Roblox writes it: 0 is the far plane (sky), 1 the near plane.
float stepped_depth(float u, float v) {
   bool is_sky = v < 0.25f;
   bool is_box = u > 0.4f && u < 0.6f && v > 0.45f && v < 0.8f;

   if (is_sky) {
      return 0.0f;
   }

   if (is_box) {
      return 0.6f;
   }

   return 0.02f + 0.2f * (v - 0.25f);
}

// Raw reversed-Z depth for a distance, with the default 0.1 near and 3000 far
// planes the shaders linearize against.
float raw_depth_at(float distance) {
   const float near_plane = 0.1f;
   const float far_plane = 3000.0f;

   return (near_plane * far_plane / distance - near_plane) / (far_plane - near_plane);
}

// Roblox-like distances: a floor from 5 studs at the bottom edge to 300 at the
// horizon, with 1/z linear in screen height as for a real ground plane, and a
// box 20 studs away standing on it, so its bottom edge meets the floor and its
// sides and top stand against floor farther away.
float distant_depth(float u, float v) {
   bool is_sky = v < 0.25f;
   float horizon = raw_depth_at(300.0f);
   float floor_raw = horizon + (raw_depth_at(5.0f) - horizon) * (v - 0.25f) / 0.75f;
   float box_raw = raw_depth_at(20.0f);
   bool is_box = u > 0.4f && u < 0.6f && v > 0.3f && floor_raw < box_raw;

   if (is_sky) {
      return 0.0f;
   }

   return is_box ? box_raw : floor_raw;
}

float floor_depth(float u, float v) {
   (void)u;

   return 0.02f + 0.2f * v;
}

std::vector<Scene> make_scenes(float brightest) {
   std::vector<Scene> scenes;

   scenes.push_back({"stepped",
                     [](float u, float v, float *rgba) {
                        bool checker = (int(u * 16.0f) + int(v * 9.0f)) % 2 == 0;
                        rgba[0] = u;
                        rgba[1] = v;
                        rgba[2] = checker ? 0.8f : 0.2f;
                        rgba[3] = 1.0f;
                     },
                     stepped_depth});
   scenes.push_back({"distant",
                     [](float u, float v, float *rgba) {
                        bool checker = (int(u * 16.0f) + int(v * 9.0f)) % 2 == 0;
                        rgba[0] = u;
                        rgba[1] = v;
                        rgba[2] = checker ? 0.8f : 0.2f;
                        rgba[3] = 1.0f;
                     },
                     distant_depth});
   scenes.push_back({"black",
                     [](float, float, float *rgba) {
                        rgba[0] = rgba[1] = rgba[2] = 0.0f;
                        rgba[3] = 1.0f;
                     },
                     floor_depth});
   scenes.push_back({"brightest",
                     [brightest](float, float, float *rgba) {
                        rgba[0] = rgba[1] = rgba[2] = brightest;
                        rgba[3] = 1.0f;
                     },
                     floor_depth});
   scenes.push_back({"all sky",
                     [](float u, float v, float *rgba) {
                        rgba[0] = 0.4f + 0.2f * u;
                        rgba[1] = 0.6f;
                        rgba[2] = 0.9f - 0.3f * v;
                        rgba[3] = 1.0f;
                     },
                     [](float, float) { return 0.0f; }});
   scenes.push_back({"all near",
                     [](float u, float v, float *rgba) {
                        rgba[0] = u;
                        rgba[1] = 1.0f - v;
                        rgba[2] = 0.5f;
                        rgba[3] = 1.0f;
                     },
                     [](float, float) { return 1.0f; }});

   return scenes;
}

Scene scene_named(const char *name) {
   for (const Scene &scene : make_scenes(1.0f)) {
      if (std::strcmp(scene.name, name) == 0) {
         return scene;
      }
   }

   std::fprintf(stderr, "FAIL: no scene named %s\n", name);
   std::abort();
}

void pixel_uv(size_t index, const Options &options, float *u, float *v) {
   size_t column = index % options.width;
   size_t row = index / options.width;

   *u = (static_cast<float>(column) + 0.5f) / static_cast<float>(options.width);
   *v = (static_cast<float>(row) + 0.5f) / static_cast<float>(options.height);
}

uint32_t pack_rgb10a2(const float *rgba) {
   auto channel = [](float value, float scale) {
      return static_cast<uint32_t>(std::lround(std::clamp(value, 0.0f, 1.0f) * scale));
   };

   return channel(rgba[0], 1023.0f) | (channel(rgba[1], 1023.0f) << 10) |
          (channel(rgba[2], 1023.0f) << 20) | (channel(rgba[3], 3.0f) << 30);
}

id<MTLTexture> make_color(id<MTLDevice> device, MTLPixelFormat format, const Options &options,
                          const Scene &scene) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                         width:options.width
                                                                                        height:options.height
                                                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModeShared;

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
   MTLRegion region = MTLRegionMake2D(0, 0, options.width, options.height);
   size_t pixel_count = options.width * options.height;
   float rgba[4];

   if (format == MTLPixelFormatRGBA16Float) {
      std::vector<__fp16> pixels(pixel_count * 4);

      for (size_t index = 0; index < pixel_count; index++) {
         float u = 0.0f;
         float v = 0.0f;

         pixel_uv(index, options, &u, &v);
         scene.color(u, v, rgba);

         for (size_t channel = 0; channel < 4; channel++) {
            pixels[index * 4 + channel] = static_cast<__fp16>(rgba[channel]);
         }
      }

      [texture replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:options.width * 8];
   } else if (format == MTLPixelFormatRGB10A2Unorm) {
      std::vector<uint32_t> pixels(pixel_count);

      for (size_t index = 0; index < pixel_count; index++) {
         float u = 0.0f;
         float v = 0.0f;

         pixel_uv(index, options, &u, &v);
         scene.color(u, v, rgba);
         pixels[index] = pack_rgb10a2(rgba);
      }

      [texture replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:options.width * 4];
   } else {
      std::vector<uint8_t> pixels(pixel_count * 4);

      for (size_t index = 0; index < pixel_count; index++) {
         float u = 0.0f;
         float v = 0.0f;

         pixel_uv(index, options, &u, &v);
         scene.color(u, v, rgba);

         const size_t order[4] = {2, 1, 0, 3};

         for (size_t channel = 0; channel < 4; channel++) {
            float value = std::clamp(rgba[order[channel]], 0.0f, 1.0f);
            pixels[index * 4 + channel] = static_cast<uint8_t>(std::lround(value * 255.0f));
         }
      }

      [texture replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:options.width * 4];
   }

   return texture;
}

// Depth formats cannot be shared with the CPU, so the values reach the private
// texture through a blit from a buffer.
id<MTLTexture> make_depth(id<MTLDevice> device, id<MTLCommandQueue> queue, const Options &options,
                          const Scene &scene) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                         width:options.width
                                                        height:options.height
                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
   size_t pixel_count = options.width * options.height;
   id<MTLBuffer> staging = [device newBufferWithLength:pixel_count * sizeof(float)
                                               options:MTLResourceStorageModeShared];
   float *values = static_cast<float *>(staging.contents);

   for (size_t index = 0; index < pixel_count; index++) {
      float u = 0.0f;
      float v = 0.0f;

      pixel_uv(index, options, &u, &v);
      values[index] = scene.depth(u, v);
   }

   id<MTLCommandBuffer> commands = [queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];

   [blit copyFromBuffer:staging
            sourceOffset:0
       sourceBytesPerRow:options.width * sizeof(float)
     sourceBytesPerImage:pixel_count * sizeof(float)
              sourceSize:MTLSizeMake(options.width, options.height, 1)
               toTexture:texture
        destinationSlice:0
        destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
   [blit endEncoding];
   [commands commit];
   [commands waitUntilCompleted];

   return texture;
}

Readback read_texture(id<MTLCommandQueue> queue, id<MTLTexture> texture) {
   Readback readback;

   if (texture == nil) {
      return readback;
   }

   bool is_packed = texture.pixelFormat == MTLPixelFormatRGB10A2Unorm || texture.pixelFormat == MTLPixelFormatBGRA8Unorm;

   switch (texture.pixelFormat) {
      case MTLPixelFormatRGBA16Float:
      case MTLPixelFormatRGB10A2Unorm:
      case MTLPixelFormatBGRA8Unorm:
         readback.channels = 4;
         break;
      case MTLPixelFormatRG16Float:
         readback.channels = 2;
         break;
      case MTLPixelFormatR16Float:
      case MTLPixelFormatR32Float:
         readback.channels = 1;
         break;
      default:
         return readback;
   }

   bool is_single_float = texture.pixelFormat == MTLPixelFormatR32Float;
   size_t channel_bytes = is_single_float ? sizeof(float) : sizeof(__fp16);
   NSUInteger row_bytes = texture.width * (is_packed ? sizeof(uint32_t) : readback.channels * channel_bytes);
   id<MTLBuffer> staging = [texture.device newBufferWithLength:row_bytes * texture.height
                                                       options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> commands = [queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];

   [blit copyFromTexture:texture
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(texture.width, texture.height, 1)
                       toBuffer:staging
              destinationOffset:0
         destinationBytesPerRow:row_bytes
       destinationBytesPerImage:row_bytes * texture.height];
   [blit endEncoding];
   [commands commit];
   [commands waitUntilCompleted];

   size_t count = texture.width * texture.height * readback.channels;

   readback.values.resize(count);

   // Packed scene formats come back as RGBA in 0-1, the way a shader reads them.
   if (texture.pixelFormat == MTLPixelFormatRGB10A2Unorm) {
      const uint32_t *pixels = static_cast<const uint32_t *>(staging.contents);

      for (size_t pixel = 0; pixel < count / 4; pixel++) {
         uint32_t packed = pixels[pixel];

         readback.values[pixel * 4] = static_cast<float>(packed & 0x3ffu) / 1023.0f;
         readback.values[pixel * 4 + 1] = static_cast<float>((packed >> 10) & 0x3ffu) / 1023.0f;
         readback.values[pixel * 4 + 2] = static_cast<float>((packed >> 20) & 0x3ffu) / 1023.0f;
         readback.values[pixel * 4 + 3] = static_cast<float>(packed >> 30) / 3.0f;
      }

      return readback;
   }

   if (texture.pixelFormat == MTLPixelFormatBGRA8Unorm) {
      const uint8_t *bytes = static_cast<const uint8_t *>(staging.contents);

      for (size_t pixel = 0; pixel < count / 4; pixel++) {
         readback.values[pixel * 4] = static_cast<float>(bytes[pixel * 4 + 2]) / 255.0f;
         readback.values[pixel * 4 + 1] = static_cast<float>(bytes[pixel * 4 + 1]) / 255.0f;
         readback.values[pixel * 4 + 2] = static_cast<float>(bytes[pixel * 4]) / 255.0f;
         readback.values[pixel * 4 + 3] = static_cast<float>(bytes[pixel * 4 + 3]) / 255.0f;
      }

      return readback;
   }

   if (is_single_float) {
      const float *singles = static_cast<const float *>(staging.contents);

      for (size_t index = 0; index < count; index++) {
         readback.values[index] = singles[index];
      }

      return readback;
   }

   const __fp16 *halves = static_cast<const __fp16 *>(staging.contents);

   for (size_t index = 0; index < count; index++) {
      readback.values[index] = static_cast<float>(halves[index]);
   }

   return readback;
}

size_t count_non_finite(const Readback &readback) {
   return static_cast<size_t>(std::count_if(readback.values.begin(), readback.values.end(),
                                            [](float value) { return !std::isfinite(value); }));
}

bool varies(const Readback &readback) {
   for (size_t channel = 0; channel < readback.channels; channel++) {
      float lowest = INFINITY;
      float highest = -INFINITY;

      for (size_t index = channel; index < readback.values.size(); index += readback.channels) {
         lowest = std::min(lowest, readback.values[index]);
         highest = std::max(highest, readback.values[index]);
      }

      if (highest - lowest > 1e-3f) {
         return true;
      }
   }

   return false;
}

PSParams effect_params(unsigned int frame) {
   PSParams params;

   ps_params_defaults(&params);
   params.enabled = 1.0f;
   params.aoEnabled = 1.0f;
   params.ssrEnabled = 1.0f;
   params.ssrFrameIndex = static_cast<float>(frame);
   params.giEnabled = 1.0f;
   params.dofEnabled = 1.0f;
   params.aeEnabled = 1.0f;
   params.depthValid = 1.0f;
   params.sqrtEncoded = 1.0f;
   params.time = 0.016f * static_cast<float>(frame);
   params.sharpEnabled = 1.0f;
   params.clarityAmount = 0.5f;
   params.debandEnabled = 1.0f;
   params.flareEnabled = 1.0f;
   params.haloEnabled = 1.0f;
   params.dirtEnabled = 1.0f;
   params.flareTemporal = 0.5f;
   params.godrays = 1.0f;

   // The coordinator eases the sun toward the centroid the GPU meters and
   // reads back; here it is held where the stepped scene's sky is.
   params.godrayCurrentX = 0.5f;
   params.godrayCurrentY = 0.12f;
   params.godrayCurrentConf = 1.0f;

   return params;
}

struct FinishResult {
   id<MTLTexture> clarity;
   id<MTLTexture> sharpened;
   id<MTLTexture> debanded;
};

// The coordinator's finishing chains: sharpening into the RGBA16Float handoff and
// deband writing the scene, or, with deband off, sharpening writing the scene.
enum class FinishChain { sharpen_then_deband, sharpen_only };

// Mirrors the coordinator's terminal chain: the clarity blur at its own scale,
// sharpening from {color, clarity, depth}, then deband from {sharpened, depth}.
FinishResult render_finish(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, id<MTLTexture> color,
                           id<MTLTexture> depth, const PSParams &params, PassTiming *timing = nullptr,
                           FinishChain chain = FinishChain::sharpen_then_deband) {
   FinishResult result = {};
   id<MTLDevice> device = queue.device;
   id<MTLCommandBuffer> commands = [queue commandBuffer];

   if (timing != nullptr) {
      timing->next_target = 0;
   }

   float clarity_scale = params.clarityScale;

   if (clarity_scale < 0.25f || clarity_scale > 1.0f) {
      clarity_scale = 0.25f;
   }

   NSUInteger clarity_width = std::max<NSUInteger>(1, static_cast<NSUInteger>(static_cast<float>(color.width) * clarity_scale));
   NSUInteger clarity_height = std::max<NSUInteger>(1, static_cast<NSUInteger>(static_cast<float>(color.height) * clarity_scale));
   bool wants_clarity = params.clarityAmount > 0.0f;
   NSUInteger clarity_target_width = wants_clarity ? clarity_width : 1;
   NSUInteger clarity_target_height = wants_clarity ? clarity_height : 1;

   result.clarity = pass_target(timing, device, clarity_target_width, clarity_target_height);

   if (wants_clarity) {
      id<MTLTexture> scratch = pass_target(timing, device, clarity_width, clarity_height);

      ps_fullscreen_encode(commands, pipelines->clarity_blur_h, scratch, MTLLoadActionDontCare, color, nil, nil,
                           nil, nil, nil, nil, nil, nil, &params);
      ps_fullscreen_encode(commands, pipelines->clarity_blur_v, result.clarity, MTLLoadActionDontCare, scratch,
                           nil, nil, nil, nil, nil, nil, nil, nil, &params);
   }

   // The terminal pass writes the scene, so its target takes the scene format;
   // the other passes write the RGBA16Float handoff.
   bool sharpen_writes_scene = chain == FinishChain::sharpen_only;
   MTLPixelFormat sharpened_format = sharpen_writes_scene ? pipelines->color_format : MTLPixelFormatRGBA16Float;
   id<MTLRenderPipelineState> sharpen = sharpen_writes_scene ? pipelines->sharpen : pipelines->sharpen_hdr;

   result.sharpened = pass_target(timing, device, color.width, color.height, sharpened_format);

   id<MTLTexture> sharpen_sources[3] = {color, result.clarity, depth};

   ps_fullscreen_encode_list(commands, sharpen, result.sharpened, MTLLoadActionDontCare, sharpen_sources, 3,
                             &params);

   if (!sharpen_writes_scene) {
      result.debanded = pass_target(timing, device, color.width, color.height, pipelines->color_format);

      id<MTLTexture> deband_sources[2] = {result.sharpened, depth};

      ps_fullscreen_encode_list(commands, pipelines->deband, result.debanded, MTLLoadActionDontCare, deband_sources,
                                2, &params);
   }

   [commands commit];
   [commands waitUntilCompleted];

   expect(commands.status == MTLCommandBufferStatusCompleted, "the clarity, sharpen and deband passes failed");

   if (timing != nullptr) {
      timing->gpu_ms = gpu_milliseconds(commands);
   }

   return result;
}

float max_difference(const Readback &before, const Readback &after) {
   float largest = 0.0f;
   size_t count = std::min(before.values.size(), after.values.size());

   for (size_t index = 0; index < count; index++) {
      largest = std::max(largest, std::fabs(before.values[index] - after.values[index]));
   }

   return largest;
}

// Largest color difference once `expected` is clamped to the 0-1 a unorm
// target holds. Alpha is left out: RGB10A2 keeps two bits of it.
float max_color_difference_in_range(const Readback &expected, const Readback &actual) {
   float largest = 0.0f;
   size_t count = std::min(expected.values.size(), actual.values.size());

   for (size_t index = 0; index < count; index++) {
      bool is_alpha = index % 4 == 3;

      if (!is_alpha) {
         float held = std::clamp(expected.values[index], 0.0f, 1.0f);

         largest = std::max(largest, std::fabs(held - actual.values[index]));
      }
   }

   return largest;
}

size_t count_changed(const Readback &before, const Readback &after) {
   size_t changed = 0;
   size_t count = std::min(before.values.size(), after.values.size());

   for (size_t index = 0; index < count; index++) {
      if (std::fabs(before.values[index] - after.values[index]) > 1e-3f) {
         changed++;
      }
   }

   return changed;
}

void check_finish_outputs(id<MTLCommandQueue> queue, const FinishResult &result, const std::string &label) {
   const id<MTLTexture> textures[] = {result.clarity, result.sharpened, result.debanded};
   const char *names[] = {"clarity", "sharpened", "debanded"};

   for (size_t index = 0; index < 3; index++) {
      size_t non_finite = count_non_finite(read_texture(queue, textures[index]));

      expect(non_finite == 0, label + ": " + names[index] + " has " + std::to_string(non_finite) +
                                 " non-finite values");
   }
}

// History targets start with undefined contents in the coordinator. Here they
// start as NaN, so a blend that reads one before its first write fails the
// check instead of depending on what memory the allocation happened to reuse.
// The clear goes into the frame's command buffer, ahead of every pass that
// could read the target.
id<MTLTexture> make_history(id<MTLCommandBuffer> commands, NSUInteger width, NSUInteger height) {
   id<MTLTexture> texture = ps_render_target_create(commands.device, MTLPixelFormatRGBA16Float, width, height, NO);
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

   pass.colorAttachments[0].texture = texture;
   pass.colorAttachments[0].loadAction = MTLLoadActionClear;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[0].clearColor = MTLClearColorMake(NAN, NAN, NAN, NAN);

   [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];

   return texture;
}

const NSUInteger kSSRDepthMips = 7;

// The coordinator's SSR resources: the pack, radiance and hit targets with
// their scratch and history, and two depth pyramids that swap each frame so
// the resolve can compare against the previous frame's depth.
struct SSRState {
   NSUInteger width = 0;
   NSUInteger height = 0;
   id<MTLTexture> pack = nil;
   id<MTLTexture> target = nil;
   id<MTLTexture> scratch = nil;
   id<MTLTexture> history = nil;
   id<MTLTexture> hit_target = nil;
   id<MTLTexture> hit_scratch = nil;
   id<MTLTexture> hit_history = nil;
   id<MTLTexture> depth_pyramid[2] = {nil, nil};
   std::vector<id<MTLTexture>> depth_views[2];
   int depth_index = 0;
   bool history_primed = false;
};

void refresh_ssr(SSRState *ssr, id<MTLCommandBuffer> commands, NSUInteger width, NSUInteger height) {
   id<MTLDevice> device = commands.device;
   bool matches = ssr->target != nil && ssr->width == width && ssr->height == height;

   if (matches) {
      return;
   }

   *ssr = SSRState();
   ssr->width = width;
   ssr->height = height;
   ssr->pack = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   ssr->target = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   ssr->scratch = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   ssr->history = make_history(commands, width, height);
   ssr->hit_target = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   ssr->hit_scratch = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   ssr->hit_history = make_history(commands, width, height);

   for (int slot = 0; slot < 2; slot++) {
      MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kPSSSRDepthFormat
                                                                                            width:width
                                                                                           height:height
                                                                                        mipmapped:YES];

      descriptor.mipmapLevelCount = std::min(kSSRDepthMips, descriptor.mipmapLevelCount);
      descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      descriptor.storageMode = MTLStorageModePrivate;
      ssr->depth_pyramid[slot] = [device newTextureWithDescriptor:descriptor];

      for (NSUInteger level = 0; level < ssr->depth_pyramid[slot].mipmapLevelCount; level++) {
         ssr->depth_views[slot].push_back([ssr->depth_pyramid[slot] newTextureViewWithPixelFormat:kPSSSRDepthFormat
                                                                                      textureType:MTLTextureType2D
                                                                                           levels:NSMakeRange(level, 1)
                                                                                           slices:NSMakeRange(0, 1)]);
      }
   }
}

// Mirrors the coordinator's SSR chain: pack and depth at the SSR scale, the
// Hi-Z pyramid for hierarchical traversal, the trace into radiance and hit
// metadata, the roughness blur when it has support, and the temporal resolve
// against the swapped history. Parameters stay fixed within a run here, so the
// coordinator's history reset on a topology change never applies.
SSROutput encode_ssr(SSRState *ssr, id<MTLCommandBuffer> commands, const PSRenderPipelineSet *pipelines,
                     id<MTLTexture> color, id<MTLTexture> depth, PSParams *params) {
   SSROutput output;
   bool feature_enabled = params->enabled >= 0.5f && params->ssrEnabled >= 0.5f;
   bool has_visible_output = params->ssrIntensity > 0.0f || params->ssrDebugView > 0.5f;

   output.active = feature_enabled && has_visible_output;

   if (!output.active) {
      params->ssrEnabled = 0.0f;

      return output;
   }

   float scale = fminf(fmaxf(params->ssrRenderScale, 0.25f), 1.0f);
   NSUInteger width = std::max<NSUInteger>(1, static_cast<NSUInteger>(static_cast<float>(color.width) * scale));
   NSUInteger height = std::max<NSUInteger>(1, static_cast<NSUInteger>(static_cast<float>(color.height) * scale));
   bool temporal_accumulation = params->ssrTemporalEnabled >= 0.5f && params->ssrHistoryWeight > 0.0f;

   params->ssrRenderScale = scale;
   refresh_ssr(ssr, commands, width, height);

   if (temporal_accumulation) {
      ssr->depth_index = 1 - ssr->depth_index;
   }

   int slot = ssr->depth_index;
   id<MTLTexture> depth_write = ssr->depth_pyramid[slot];
   id<MTLTexture> depth_previous = ssr->depth_pyramid[1 - slot];
   bool variance_history_available = temporal_accumulation && ssr->history_primed;

   if (!variance_history_available) {
      params->ssrVarianceBlur = 0.0f;
   }

   MTLRenderPassDescriptor *prepare = [MTLRenderPassDescriptor renderPassDescriptor];

   prepare.colorAttachments[0].texture = ssr->pack;
   prepare.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   prepare.colorAttachments[0].storeAction = MTLStoreActionStore;
   prepare.colorAttachments[1].texture = ssr->depth_views[slot][0];
   prepare.colorAttachments[1].loadAction = MTLLoadActionDontCare;
   prepare.colorAttachments[1].storeAction = MTLStoreActionStore;

   const float prepare_args[4] = {static_cast<float>(width), static_cast<float>(height), 0.0f, 0.0f};
   id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:prepare];

   [encoder setRenderPipelineState:pipelines->ssr_prepare];
   [encoder setFragmentTexture:color atIndex:0];
   [encoder setFragmentTexture:depth atIndex:1];
   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder setFragmentBytes:prepare_args length:sizeof(prepare_args) atIndex:1];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];

   if (params->ssrTraversalMode > 0.5f) {
      for (size_t level = 1; level < ssr->depth_views[slot].size(); level++) {
         ps_fullscreen_encode(commands, pipelines->ssr_hiz, ssr->depth_views[slot][level], MTLLoadActionDontCare,
                              ssr->depth_views[slot][level - 1], nil, nil, nil, nil, nil, nil, nil, nil, params);
      }
   }

   id<MTLTexture> trace_sources[2] = {ssr->pack, depth_write};

   ps_fullscreen_encode_mrt_list(commands, pipelines->ssr_trace, ssr->target, ssr->hit_target, trace_sources, 2,
                                 params);

   float roughness = fminf(fmaxf(params->ssrRoughness, 0.0f), 1.0f);
   float base_radius = roughness * 8.0f * fmaxf(params->ssrSpatialStrength, 0.0f);
   float variance_amount = fminf(fmaxf(params->ssrVarianceBlur, 0.0f), 1.0f);
   bool spatial_support_present = base_radius * (1.0f + variance_amount * 0.5f) > 0.5f;

   if (spatial_support_present) {
      ps_fullscreen_encode(commands, pipelines->ssr_blur_h, ssr->scratch, MTLLoadActionDontCare, ssr->target,
                           depth_write, ssr->history, ssr->hit_target, nil, nil, nil, nil, nil, params);
      ps_fullscreen_encode(commands, pipelines->ssr_blur_v, ssr->target, MTLLoadActionDontCare, ssr->scratch,
                           depth_write, ssr->history, ssr->hit_target, nil, nil, nil, nil, nil, params);
   }

   output.reflection = ssr->target;
   output.depth = depth_write;
   output.metadata = ssr->hit_target;

   if (temporal_accumulation) {
      if (!ssr->history_primed) {
         params->ssrHistoryWeight = 0.0f;
      }

      id<MTLTexture> resolve_sources[6] = {
         ssr->target, ssr->history, depth_write, depth_previous, ssr->hit_target, ssr->hit_history,
      };

      ps_fullscreen_encode_mrt_list(commands, pipelines->ssr_resolve, ssr->scratch, ssr->hit_scratch,
                                    resolve_sources, 6, params);
      std::swap(ssr->history, ssr->scratch);
      std::swap(ssr->hit_history, ssr->hit_scratch);
      ssr->history_primed = true;
      output.reflection = ssr->history;
      output.metadata = ssr->hit_history;
   }

   return output;
}

struct GodrayState {
   NSUInteger width = 0;
   NSUInteger height = 0;
   id<MTLTexture> prepared = nil;
   id<MTLTexture> meter = nil;
   id<MTLTexture> target = nil;
   id<MTLTexture> scratch_a = nil;
   id<MTLTexture> scratch_b = nil;
   id<MTLTexture> history = nil;
   bool history_primed = false;
};

void refresh_godrays(GodrayState *godrays, id<MTLCommandBuffer> commands, NSUInteger width, NSUInteger height) {
   id<MTLDevice> device = commands.device;
   bool matches = godrays->target != nil && godrays->width == width && godrays->height == height;

   if (matches) {
      return;
   }

   *godrays = GodrayState();
   godrays->width = width;
   godrays->height = height;
   godrays->prepared = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, YES);
   godrays->meter = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, YES);
   godrays->target = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   godrays->scratch_a = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   godrays->scratch_b = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   godrays->history = make_history(commands, width, height);
}

// Mirrors PSGodrayMarchArgs in PSGodRays.metal.
struct GodrayMarchArgs {
   float reach;
   float lod_span;
   float phase;
   float pass;
};

void encode_godray_march(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, id<MTLTexture> target,
                         id<MTLTexture> source, const PSParams *params, const GodrayMarchArgs &args) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];

   [encoder setRenderPipelineState:pipeline];
   [encoder setFragmentTexture:source atIndex:0];
   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder setFragmentBytes:&args length:sizeof(args) atIndex:1];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// Mirrors the coordinator's god ray chain: the prepare into the radiance pack
// and the centroid meter, their mips, one or two march passes and the
// temporal resolve. The meter's readback and the sun easing it drives stay on
// the coordinator's CPU side and are not run here.
id<MTLTexture> encode_godrays(GodrayState *godrays, id<MTLCommandBuffer> commands,
                              const PSRenderPipelineSet *pipelines, id<MTLTexture> color, id<MTLTexture> depth,
                              unsigned int frame, PSParams *params) {
   bool active = params->enabled >= 0.5f && params->godrays >= 0.5f &&
                 (params->godrayIntensity > 0.0f || params->godrayDebugView > 0.5f);

   if (!active) {
      params->godrays = 0.0f;

      return nil;
   }

   float scale = params->godrayRenderScale;

   if (scale < 0.25f || scale > 1.0f) {
      scale = 0.5f;
   }

   NSUInteger width = std::max<NSUInteger>(8, static_cast<NSUInteger>(static_cast<float>(color.width) * scale));
   NSUInteger height = std::max<NSUInteger>(8, static_cast<NSUInteger>(static_cast<float>(color.height) * scale));

   refresh_godrays(godrays, commands, width, height);
   params->godrayFrameToken = static_cast<float>(frame);

   id<MTLTexture> prepare_sources[2] = {color, depth};

   ps_fullscreen_encode_mrt_list(commands, pipelines->godray_prepare, godrays->prepared, godrays->meter,
                                 prepare_sources, 2, params);

   id<MTLBlitCommandEncoder> mips = [commands blitCommandEncoder];

   [mips generateMipmapsForTexture:godrays->prepared];
   [mips generateMipmapsForTexture:godrays->meter];
   [mips endEncoding];

   int samples = std::clamp(ps_param_int(roundf(params->godraySamples)), 4, 96);
   float length = fmaxf(params->godrayLength, 0.0f);
   bool two_pass = params->godrayQuality >= 0.5f;
   NSUInteger mip_count = godrays->prepared.mipmapLevelCount;
   GodrayMarchArgs march = {};

   march.reach = two_pass ? length / static_cast<float>(samples) : length;
   march.lod_span = mip_count > 1 ? static_cast<float>(mip_count - 1) : 0.0f;
   march.phase = static_cast<float>(frame);
   march.pass = 0.0f;
   encode_godray_march(commands, pipelines->godray_march, godrays->scratch_a, godrays->prepared, params, march);

   id<MTLTexture> march_result = godrays->scratch_a;

   if (two_pass) {
      march.reach = length;
      march.lod_span = 0.0f;
      march.phase = static_cast<float>(frame) + 0.5f;
      march.pass = 1.0f;
      encode_godray_march(commands, pipelines->godray_march, godrays->scratch_b, godrays->scratch_a, params, march);
      march_result = godrays->scratch_b;
   }

   PSParams resolve_params = *params;

   if (!godrays->history_primed) {
      resolve_params.godrayTemporal = 0.0f;
   }

   id<MTLTexture> resolve_sources[3] = {march_result, godrays->history, godrays->prepared};

   ps_fullscreen_encode_list(commands, pipelines->godray_resolve, godrays->target, MTLLoadActionDontCare,
                             resolve_sources, 3, &resolve_params);

   bool temporal = params->godrayTemporal > 0.5f;

   if (temporal) {
      id<MTLBlitCommandEncoder> history_copy = [commands blitCommandEncoder];

      [history_copy copyFromTexture:godrays->target toTexture:godrays->history];
      [history_copy endEncoding];
   }

   godrays->history_primed = temporal;

   return godrays->target;
}

struct FlareState {
   NSUInteger width = 0;
   NSUInteger height = 0;
   id<MTLTexture> prepared = nil;
   id<MTLTexture> streak = nil;
   id<MTLTexture> scratch_a = nil;
   id<MTLTexture> scratch_b = nil;
   id<MTLTexture> ghosts = nil;
   id<MTLTexture> output = nil;
   id<MTLTexture> history = nil;
   bool history_primed = false;
   unsigned long long processed = 0;
};

void refresh_flare(FlareState *flare, id<MTLCommandBuffer> commands, NSUInteger width, NSUInteger height) {
   id<MTLDevice> device = commands.device;
   bool matches = flare->output != nil && flare->width == width && flare->height == height;

   if (matches) {
      return;
   }

   *flare = FlareState();
   flare->width = width;
   flare->height = height;
   flare->prepared = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, YES);
   flare->streak = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   flare->scratch_a = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   flare->scratch_b = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   flare->ghosts = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   flare->output = ps_render_target_create(device, MTLPixelFormatRGBA16Float, width, height, NO);
   flare->history = make_history(commands, width, height);
}

// Mirrors PSFlareStreakArgs in PSRenderPass.mm and FlareStreakArgs in PSFlare.metal.
struct FlareStreakArgs {
   float direction[2];
   float stride;
   float attenuation;
   float dispersion;
   float lod;
   float symmetric;
   float energy;
};

void encode_flare_pass(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, id<MTLTexture> target,
                       MTLLoadAction load_action, id<MTLTexture> const *sources, NSUInteger count,
                       const PSParams *params, const FlareStreakArgs *args) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = load_action;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

   id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];

   [encoder setRenderPipelineState:pipeline];

   for (NSUInteger index = 0; index < count; index++) {
      if (sources[index] != nil) {
         [encoder setFragmentTexture:sources[index] atIndex:index];
      }
   }

   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];

   if (args != nullptr) {
      [encoder setFragmentBytes:args length:sizeof(*args) atIndex:1];
   }

   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// Mirrors encode_flare_streak_blade: a power-of-two chain whose last pass adds
// into the streak target, cleared by the first blade.
void encode_flare_blade(FlareState *flare, id<MTLCommandBuffer> commands, const PSRenderPipelineSet *pipelines,
                        const PSParams *params, float angle_degrees, int quality, float aspect, float mip_span,
                        bool first_blade) {
   float angle = angle_degrees * 0.0174532925f;
   float squeeze = fmaxf(params->streakAspect, 0.05f);
   FlareStreakArgs args = {};

   args.direction[0] = cosf(angle) * squeeze / fmaxf(aspect, 0.01f);
   args.direction[1] = sinf(angle);
   args.dispersion = fmaxf(params->streakDispersion, 0.0f);
   args.symmetric = params->streakSymmetry >= 0.5f ? 1.0f : 0.0f;
   args.energy = 1.0f;

   float reach = fmaxf(params->streakLength, 0.0f);
   float span = 3.0f * powf(4.0f, static_cast<float>(quality - 1));
   float base_step = reach / fmaxf(span, 1.0f);
   float decay = fminf(fmaxf(params->streakAttenuation, 0.05f), 0.999f);
   float softness = fminf(fmaxf(params->streakSoftness, 0.0f), 1.0f);

   for (int pass_index = 0; pass_index < quality; pass_index++) {
      float scale = powf(4.0f, static_cast<float>(pass_index));
      bool is_last = pass_index == quality - 1;

      args.stride = base_step * scale;
      args.attenuation = powf(decay, scale);
      args.lod = pass_index == 0 ? softness * mip_span : 0.0f;

      id<MTLTexture> source = pass_index == 0 ? flare->prepared
                                              : ((pass_index % 2) == 1 ? flare->scratch_a : flare->scratch_b);
      id<MTLTexture> target = is_last ? flare->streak : ((pass_index % 2) == 0 ? flare->scratch_a : flare->scratch_b);
      id<MTLRenderPipelineState> pipeline = is_last ? pipelines->flare_streak_add : pipelines->flare_streak;
      MTLLoadAction load = is_last ? (first_blade ? MTLLoadActionClear : MTLLoadActionLoad) : MTLLoadActionDontCare;
      id<MTLTexture> sources[1] = {source};

      encode_flare_pass(commands, pipeline, target, load, sources, 1, params, &args);
   }
}

// Mirrors the coordinator's flare chain: the prepare, its mips when a stage
// reads them, the streak blades, the ghosts and halo, and the resolve with its
// history copy. The mean-level readback only feeds diagnostics and is not run.
id<MTLTexture> encode_flare(FlareState *flare, id<MTLCommandBuffer> commands, const PSRenderPipelineSet *pipelines,
                            id<MTLTexture> color, id<MTLTexture> depth, unsigned int frame, PSParams *params) {
   bool active = params->enabled >= 0.5f && params->flareEnabled >= 0.5f && params->flareIntensity > 0.0f;

   if (!active) {
      params->flareEnabled = 0.0f;

      return nil;
   }

   float scale = params->flareRenderScale;

   if (scale < 0.25f || scale > 1.0f) {
      scale = 0.25f;
   }

   NSUInteger width = std::max<NSUInteger>(4, static_cast<NSUInteger>(static_cast<float>(color.width) * scale));
   NSUInteger height = std::max<NSUInteger>(4, static_cast<NSUInteger>(static_cast<float>(color.height) * scale));

   refresh_flare(flare, commands, width, height);
   params->flareFrameToken = static_cast<float>(frame);

   id<MTLTexture> prepare_sources[2] = {color, depth};

   encode_flare_pass(commands, pipelines->flare_prepare, flare->prepared, MTLLoadActionDontCare, prepare_sources, 2,
                     params, nullptr);

   bool mips_consumed = params->ghostEnabled >= 0.5f || params->haloEnabled >= 0.5f ||
                        (params->streakEnabled >= 0.5f && params->streakAmount > 0.0f &&
                         params->streakSoftness > 0.0f);

   if (mips_consumed || flare->processed % 60 == 0) {
      id<MTLBlitCommandEncoder> mips = [commands blitCommandEncoder];

      [mips generateMipmapsForTexture:flare->prepared];
      [mips endEncoding];
   }

   float mip_span = static_cast<float>(flare->prepared.mipmapLevelCount) - 1.0f;
   float aspect = static_cast<float>(width) / static_cast<float>(std::max<NSUInteger>(height, 1));
   bool streak_active = params->streakEnabled >= 0.5f && params->streakAmount > 0.0f;

   if (streak_active) {
      int blades = static_cast<int>(fminf(fmaxf(roundf(params->streakBlades), 1.0f), 6.0f));
      int quality = static_cast<int>(fminf(fmaxf(roundf(params->streakQuality), 1.0f), 4.0f));
      float spacing = params->streakSymmetry >= 0.5f ? 360.0f / static_cast<float>(blades)
                                                     : 180.0f / static_cast<float>(blades);

      for (int blade = 0; blade < blades; blade++) {
         float blade_angle = params->streakAngle + spacing * static_cast<float>(blade) +
                             params->streakSkew * static_cast<float>(blade);

         encode_flare_blade(flare, commands, pipelines, params, blade_angle, quality, aspect, mip_span, blade == 0);
      }
   }

   bool ghosts_active = params->ghostEnabled >= 0.5f || params->haloEnabled >= 0.5f;

   if (ghosts_active) {
      id<MTLTexture> ghost_sources[1] = {flare->prepared};

      encode_flare_pass(commands, pipelines->flare_ghosts, flare->ghosts, MTLLoadActionDontCare, ghost_sources, 1,
                        params, nullptr);
   }

   PSParams resolve_params = *params;

   if (!flare->history_primed) {
      resolve_params.flareTemporal = 0.0f;
   }

   if (!streak_active) {
      resolve_params.streakAmount = 0.0f;
   }

   if (!ghosts_active) {
      resolve_params.ghostEnabled = 0.0f;
      resolve_params.haloEnabled = 0.0f;
   }

   id<MTLTexture> resolve_sources[4] = {flare->streak, flare->ghosts, flare->history, flare->prepared};

   encode_flare_pass(commands, pipelines->flare_resolve, flare->output, MTLLoadActionDontCare, resolve_sources, 4,
                     &resolve_params, nullptr);

   int debug_view = ps_param_int(roundf(params->flareDebugView));
   bool debug_image_active = debug_view >= 2 && debug_view <= 6;

   if (params->flareTemporal > 0.0f && !debug_image_active) {
      id<MTLBlitCommandEncoder> history_copy = [commands blitCommandEncoder];

      [history_copy copyFromTexture:flare->output toTexture:flare->history];
      [history_copy endEncoding];
      flare->history_primed = true;
   } else if (params->flareTemporal <= 0.0f) {
      flare->history_primed = false;
   }

   flare->processed++;

   return flare->output;
}

struct Effects {
   FlareState flare;
   GodrayState godrays;
   PSAOEffect ao = {};
   SSRState ssr;
   PSGIEffect gi = {};
   PSDoFEffect dof = {};
   PSDoFFocusEffect focus = {};
   PSAutoExposureEffect exposure = {};

   Effects() {
      focus.lock = OS_UNFAIR_LOCK_INIT;
      exposure.lock = OS_UNFAIR_LOCK_INIT;
      ps_ao_effect_reset(&ao);
      ps_gi_effect_reset(&gi);
      ps_dof_effect_reset(&dof);
      ps_dof_focus_reset(&focus);
      ps_auto_exposure_reset(&exposure);
   }
};

// Same order and gates as the render coordinator: auto exposure, the flare and god
// rays, focus metering, then AO, SSR, GI and DoF, all on the intermediate copy of the
// scene, where depth is always usable. With times, every effect gets its own command
// buffer, since the GPU reports start and end times per command buffer, and each one
// finishes before the next is committed: command buffers on one queue otherwise
// overlap on the GPU, and a time would include part of its neighbors.
FrameResult render_frame(Effects *effects, id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines,
                         id<MTLTexture> color, id<MTLTexture> depth, unsigned int frame,
                         const ParamAdjustment &adjust, StageTimes *times = nullptr) {
   FrameResult result;
   PSParams params = effect_params(frame);

   if (adjust) {
      adjust(&params);
   }
   id<MTLCommandBuffer> commands = [queue commandBuffer];
   std::vector<std::pair<const char *, id<MTLCommandBuffer>>> stages;
   auto end_stage = [&](const char *name) {
      if (times == nullptr) {
         return;
      }

      [commands commit];
      [commands waitUntilCompleted];
      stages.emplace_back(name, commands);
      commands = [queue commandBuffer];
   };

   BOOL exposure_active = params.enabled >= 0.5f && params.aeEnabled >= 0.5f;

   result.ev = ps_auto_exposure_update(&effects->exposure, commands, pipelines, color, frame, exposure_active,
                                       &params);
   params.aeCurrentEV = result.ev;
   end_stage("auto exposure");

   result.flare = encode_flare(&effects->flare, commands, pipelines, color, depth, frame, &params);
   end_stage("lens flare");
   result.godrays = encode_godrays(&effects->godrays, commands, pipelines, color, depth, frame, &params);
   end_stage("god rays");

   BOOL dof_enabled = params.enabled >= 0.5f && params.dofEnabled >= 0.5f;

   ps_dof_focus_update(&effects->focus, commands, pipelines, depth, frame, dof_enabled, &params);
   ps_dof_focus_state(&effects->focus, &params.dofCurrentFocus, &params.dofMeasuredFocus);
   result.focus = params.dofCurrentFocus;
   end_stage("focus metering");

   result.ao = ps_ao_effect_encode(&effects->ao, commands, pipelines, color, depth, color.width,
                                   color.height, YES, frame, &params);
   end_stage("AO");
   result.ssr = encode_ssr(&effects->ssr, commands, pipelines, color, depth, &params);
   end_stage("SSR");
   result.gi = ps_gi_effect_encode(&effects->gi, commands, pipelines, color, depth, color.width,
                                   color.height, YES, frame, &params);
   end_stage("GI");
   result.dof = ps_dof_effect_encode(&effects->dof, commands, pipelines, color, depth, color.width,
                                     color.height, YES, frame, &params);
   end_stage("depth of field");
   result.params = params;

   [commands commit];
   [commands waitUntilCompleted];
   stages.emplace_back("frame", commands);

   std::string label = std::string("frame ") + std::to_string(frame);

   for (const auto &[name, stage] : stages) {
      [stage waitUntilCompleted];
      expect(stage.status == MTLCommandBufferStatusCompleted,
             label + ": command buffer failed: " +
                (stage.error != nil ? stage.error.localizedDescription.UTF8String : "unknown"));

      bool is_effect = times != nullptr && std::strcmp(name, "frame") != 0;

      if (is_effect) {
         times->push_back({name, gpu_milliseconds(stage)});
      }
   }

   return result;
}

// Stand-ins are cleared once: the coordinator's 1x1 stand-in is never written,
// and undefined contents would make a failure here depend on stale memory.
id<MTLTexture> make_cleared(id<MTLCommandQueue> queue, MTLPixelFormat format, NSUInteger width, NSUInteger height) {
   id<MTLTexture> texture = ps_render_target_create(queue.device, format, width, height, NO);
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

   pass.colorAttachments[0].texture = texture;
   pass.colorAttachments[0].loadAction = MTLLoadActionClear;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

   id<MTLCommandBuffer> commands = [queue commandBuffer];

   [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
   [commands commit];
   [commands waitUntilCompleted];

   return texture;
}

id<MTLTexture> make_identity_lut(id<MTLDevice> device) {
   const NSUInteger size = 16;
   MTLTextureDescriptor *descriptor = [[MTLTextureDescriptor alloc] init];

   descriptor.textureType = MTLTextureType3D;
   descriptor.pixelFormat = MTLPixelFormatRGBA16Float;
   descriptor.width = size;
   descriptor.height = size;
   descriptor.depth = size;
   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = MTLStorageModeShared;

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
   std::vector<__fp16> texels(size * size * size * 4);
   float scale = 1.0f / static_cast<float>(size - 1);

   for (NSUInteger z = 0; z < size; z++) {
      for (NSUInteger y = 0; y < size; y++) {
         for (NSUInteger x = 0; x < size; x++) {
            size_t index = ((z * size + y) * size + x) * 4;

            texels[index] = static_cast<__fp16>(static_cast<float>(x) * scale);
            texels[index + 1] = static_cast<__fp16>(static_cast<float>(y) * scale);
            texels[index + 2] = static_cast<__fp16>(static_cast<float>(z) * scale);
            texels[index + 3] = static_cast<__fp16>(1.0f);
         }
      }
   }

   [texture replaceRegion:MTLRegionMake3D(0, 0, 0, size, size, size)
              mipmapLevel:0
                    slice:0
                withBytes:texels.data()
              bytesPerRow:size * 4 * sizeof(__fp16)
            bytesPerImage:size * size * 4 * sizeof(__fp16)];

   return texture;
}

const int kBloomMips = 5;

// Mirrors the coordinator: the grade resolved on the CPU, the bloom chain when
// bloom is on, then the composite over every effect output, with the cleared
// stand-in wherever an effect produced nothing; a caller can switch god rays on
// over the all-zero stand-in.
// Where the composite writes: the RGBA16Float handoff a finishing pass reads, or
// the scene itself when no finishing pass runs, which is the default in game.
enum class CompositeTarget { handoff, scene };

id<MTLTexture> render_composite(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, id<MTLTexture> color,
                                id<MTLTexture> depth, const FrameResult &frame, PassTiming *timing = nullptr,
                                CompositeTarget destination = CompositeTarget::handoff) {
   PSParams params = frame.params;
   id<MTLDevice> device = queue.device;
   id<MTLTexture> stand_in = make_cleared(queue, MTLPixelFormatRGBA16Float, 1, 1);
   id<MTLTexture> identity_lut = make_identity_lut(device);
   id<MTLTexture> mips[kBloomMips];
   NSUInteger mip_width = color.width;
   NSUInteger mip_height = color.height;

   ps_grade_resolve(&params);

   if (timing != nullptr) {
      timing->next_target = 0;
   }

   for (int level = 0; level < kBloomMips; level++) {
      mip_width = std::max<NSUInteger>(1, mip_width / 2);
      mip_height = std::max<NSUInteger>(1, mip_height / 2);
      mips[level] = pass_target(timing, device, mip_width, mip_height);
   }

   id<MTLCommandBuffer> commands = [queue commandBuffer];
   bool bloom_active = params.enabled >= 0.5f && params.bloomIntensity > 0.0f;

   if (bloom_active) {
      ps_fullscreen_encode(commands, pipelines->bright, mips[0], MTLLoadActionDontCare, color, nil, nil, nil, nil, nil,
                           nil, nil, nil, &params);

      for (int level = 1; level < kBloomMips; level++) {
         ps_fullscreen_encode(commands, pipelines->downsample, mips[level], MTLLoadActionDontCare, mips[level - 1], nil,
                              nil, nil, nil, nil, nil, nil, nil, &params);
      }

      for (int level = kBloomMips - 1; level > 0; level--) {
         ps_fullscreen_encode(commands, pipelines->upsample, mips[level - 1], MTLLoadActionLoad, mips[level], nil, nil,
                              nil, nil, nil, nil, nil, nil, &params);
      }
   }

   auto or_stand_in = [stand_in](id<MTLTexture> texture) { return texture != nil ? texture : stand_in; };

   id<MTLTexture> sources[PS_COMPOSITE_TEXTURE_COUNT] = {nil};
   sources[PS_COMPOSITE_TEXTURE_SOURCE] = color;
   sources[PS_COMPOSITE_TEXTURE_BLOOM] = bloom_active ? mips[0] : color;
   sources[PS_COMPOSITE_TEXTURE_DEPTH] = depth;
   sources[PS_COMPOSITE_TEXTURE_AO] = or_stand_in(frame.ao.occlusion);
   sources[PS_COMPOSITE_TEXTURE_AO_PREPARED] = or_stand_in(frame.ao.prepared);
   sources[PS_COMPOSITE_TEXTURE_SSR] = or_stand_in(frame.ssr.reflection);
   sources[PS_COMPOSITE_TEXTURE_SSR_DEPTH] = or_stand_in(frame.ssr.depth);
   sources[PS_COMPOSITE_TEXTURE_GI] = or_stand_in(frame.gi.illumination);
   sources[PS_COMPOSITE_TEXTURE_GI_DEPTH] = or_stand_in(frame.gi.depth);
   sources[PS_COMPOSITE_TEXTURE_DOF_FAR] = or_stand_in(frame.dof.far_field);
   sources[PS_COMPOSITE_TEXTURE_DOF_NEAR] = or_stand_in(frame.dof.near_field);
   sources[PS_COMPOSITE_TEXTURE_DOF_PACK] = or_stand_in(frame.dof.pack);
   sources[PS_COMPOSITE_TEXTURE_LUT_A] = identity_lut;
   sources[PS_COMPOSITE_TEXTURE_LUT_B] = identity_lut;
   sources[PS_COMPOSITE_TEXTURE_SSR_METADATA] = or_stand_in(frame.ssr.metadata);
   sources[PS_COMPOSITE_TEXTURE_FLARE] = or_stand_in(frame.flare);
   sources[PS_COMPOSITE_TEXTURE_GODRAY] = or_stand_in(frame.godrays);
   sources[PS_COMPOSITE_TEXTURE_NEURAL] = color;


   bool writes_scene = destination == CompositeTarget::scene;
   id<MTLRenderPipelineState> composite = writes_scene ? pipelines->composite : pipelines->composite_hdr;
   MTLPixelFormat target_format = writes_scene ? pipelines->color_format : MTLPixelFormatRGBA16Float;
   id<MTLTexture> target = pass_target(timing, device, color.width, color.height, target_format);

   ps_fullscreen_encode_list(commands, composite, target, MTLLoadActionDontCare, sources,
                             PS_COMPOSITE_TEXTURE_COUNT, &params);
   [commands commit];
   [commands waitUntilCompleted];

   expect(commands.status == MTLCommandBufferStatusCompleted, "the bloom and composite passes failed");

   if (timing != nullptr) {
      timing->gpu_ms = gpu_milliseconds(commands);
   }

   return target;
}

// The composite features that are off by default, switched on so a sweep of
// their parameters reaches the code they control. The LUT sizes stand in for
// the LUT service, which sets them when a table is loaded; both slots hold the
// identity table here. Depth of field fades AO, SSR, GI and the rim on defocused
// geometry, which is most of the stepped scene, and the scene sits inside the
// rim's default near fade, so both are set aside for those to reach the screen.
void enable_composite_features(PSParams *params) {
   params->bloomIntensity = 0.5f;
   params->vignette = 0.3f;
   params->grain = 0.1f;
   params->lut = 1.0f;
   params->lutSizeA = 16.0f;
   params->lutSizeB = 16.0f;
   params->cgEnabled = 1.0f;
   params->cgDither = 1.0f;
   params->rimEnabled = 1.0f;
   params->rimNearFade = 0.0f;
   params->ilEnabled = 1.0f;
   params->dofEnabled = 0.0f;
}

// Default parameters over a sqrt-encoded scene with usable depth, which the devs
// verified in game as an identity pass.
FrameResult neutral_frame() {
   FrameResult neutral = {};

   ps_params_defaults(&neutral.params);
   neutral.params.depthValid = 1.0f;
   neutral.params.sqrtEncoded = 1.0f;

   return neutral;
}

// The defaults grade as an identity pass, so with only god rays switched on
// over all-zero shafts the scene must come out unchanged.
FrameResult neutral_rays(const FrameResult &rays) {
   FrameResult neutral = neutral_frame();

   neutral.params.godrays = rays.params.godrays;
   neutral.params.godrayExposure = rays.params.godrayExposure;

   return neutral;
}

// Typed rails and speeds can ask auto exposure for any EV; the adapted value
// feeds exp2 in bloom, flare, god rays and the composite.
void check_typed_exposure_rails(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines,
                                const Options &options) {
   Scene black = scene_named("black");
   id<MTLTexture> color = make_color(queue.device, pipelines->color_format, options, black);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, black);
   Effects effects;
   FrameResult result;
   ParamAdjustment adjust = [](PSParams *params) {
      params->aeMaxEV = 1.0e6f;
      params->aeCompensation = 1.0e6f;
      params->aeSpeedUp = 1.0e6f;
      params->aeSpeedDown = 1.0e6f;
   };

   for (unsigned int frame = 1; frame <= 6; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
   }

   expect(std::isfinite(result.ev) && result.ev <= 64.0f,
          "auto exposure with typed rails adapted to " + std::to_string(result.ev) + " EV");
   std::printf("typed auto exposure rails adapted to %.3f EV\n", result.ev);
}

// Switched off, auto exposure releases toward 0 EV instead of metering, so the
// black scene that adapts upward with it on has to stay at 0.
void check_exposure_off(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene black = scene_named("black");
   id<MTLTexture> color = make_color(queue.device, pipelines->color_format, options, black);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, black);
   Effects effects;
   FrameResult result;
   ParamAdjustment adjust = [](PSParams *params) { params->aeEnabled = 0.0f; };

   for (unsigned int frame = 1; frame <= 6; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
   }

   expect(std::fabs(result.ev) < 1e-3f, "auto exposure switched off adapted to " + std::to_string(result.ev) + " EV");
}

// An effect that cannot draw with everything it needs has to report itself inactive: the
// coordinator binds a 1x1 stand-in with undefined contents where its output would be, and
// the composite samples it for any effect still switched on in the parameters.
struct UnavailableCase {
   const char *name;
   id<MTLRenderPipelineState> PSRenderPipelineSet::*missing;
};

void check_unavailable_outputs(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines,
                               const Options &options) {
   Scene scene = scene_named("distant");
   id<MTLTexture> color = make_color(queue.device, pipelines->color_format, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   PSParams params = effect_params(1);
   const UnavailableCase cases[] = {
      {"AO", &PSRenderPipelineSet::ao_blur_v},
      {"GI", &PSRenderPipelineSet::gi_blur_v},
      {"depth of field", &PSRenderPipelineSet::dof_near_fill},
   };

   for (bool complete : {true, false}) {
      for (const UnavailableCase &failing : cases) {
         PSRenderPipelineSet used = *pipelines;

         if (!complete) {
            used.*(failing.missing) = nil;
         }

         Effects effects;
         id<MTLCommandBuffer> commands = [queue commandBuffer];
         PSAOOutput ao = ps_ao_effect_encode(&effects.ao, commands, &used, color, depth, color.width,
                                             color.height, YES, 1, &params);
         PSGIOutput gi = ps_gi_effect_encode(&effects.gi, commands, &used, color, depth, color.width,
                                             color.height, YES, 1, &params);
         PSDoFOutput dof = ps_dof_effect_encode(&effects.dof, commands, &used, color, depth, color.width,
                                                color.height, YES, 1, &params);

         [commands commit];
         [commands waitUntilCompleted];

         bool ao_drawn = ao.active && ao.occlusion != nil && ao.prepared != nil;
         bool gi_drawn = gi.active && gi.illumination != nil && gi.depth != nil;
         bool dof_drawn = dof.active && dof.pack != nil && dof.far_field != nil && dof.near_field != nil;
         bool ao_claims_output = ao.active && !ao_drawn;
         bool gi_claims_output = gi.active && !gi_drawn;
         bool dof_claims_output = dof.active && !dof_drawn;
         std::string situation = complete ? std::string("with every pipeline")
                                          : std::string("without the ") + failing.name + " pipeline";

         if (complete) {
            expect(ao_drawn && gi_drawn && dof_drawn, situation + ": an effect did not draw");
         }

         expect(!ao_claims_output, situation + ": AO reports itself active with no output");
         expect(!gi_claims_output, situation + ": GI reports itself active with no output");
         expect(!dof_claims_output, situation + ": depth of field reports itself active with no output");
      }
   }
}

// A window resize reallocates every effect target mid-run, and new targets
// start undefined (NaN for the history targets the check owns). Every output
// has to grow with the window and come back to its first size, and the frames
// after each resize have to stay finite and still respond to the scene.
void check_resize(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Options larger = options;

   // Doubled so reduced-scale effects cross a 64-pixel allocation block too.
   larger.width = options.width * 2;
   larger.height = options.height * 2;

   const Options *sizes[] = {&options, &larger, &options};
   const char *names[] = {"flare", "god rays", "AO occlusion", "SSR reflection", "GI illumination", "DoF far field"};
   const size_t output_count = sizeof(names) / sizeof(names[0]);
   const size_t step_count = sizeof(sizes) / sizeof(sizes[0]);
   NSUInteger widths[step_count][output_count] = {};
   Scene scene = scene_named("stepped");
   Effects effects;
   unsigned int frame = 0;

   for (size_t step = 0; step < step_count; step++) {
      const Options *size = sizes[step];
      id<MTLTexture> color = make_color(queue.device, pipelines->color_format, *size, scene);
      id<MTLTexture> depth = make_depth(queue.device, queue, *size, scene);
      FrameResult result;

      for (int repeat = 0; repeat < 4; repeat++) {
         result = render_frame(&effects, queue, pipelines, color, depth, ++frame, nullptr);
      }

      std::string label = "resize to " + std::to_string(size->width) + "x" + std::to_string(size->height);
      id<MTLTexture> textures[] = {result.flare, result.godrays, result.ao.occlusion, result.ssr.reflection,
                                   result.gi.illumination, result.dof.far_field};

      for (size_t index = 0; index < output_count; index++) {
         std::string name = label + ": " + names[index];

         if (textures[index] == nil) {
            expect(false, name + " is missing");
            continue;
         }

         Readback readback = read_texture(queue, textures[index]);

         widths[step][index] = textures[index].width;
         expect(count_non_finite(readback) == 0, name + " has non-finite values");
         expect(varies(readback), name + " does not respond to the scene");
      }
   }

   for (size_t index = 0; index < output_count; index++) {
      bool grew = widths[1][index] > widths[0][index];
      bool shrank_back = widths[2][index] == widths[0][index];

      expect(grew, std::string(names[index]) + " kept its " + std::to_string(widths[0][index]) +
                      "-wide target after the window grew");
      expect(shrank_back, std::string(names[index]) + " did not return to its first size after the window shrank");
   }

   std::printf("resized %lux%lu to %lux%lu and back\n", static_cast<unsigned long>(options.width),
               static_cast<unsigned long>(options.height), static_cast<unsigned long>(larger.width),
               static_cast<unsigned long>(larger.height));
}

// Standard deviation of the first channel, which is the whole signal in a gray scene.
float spread(const Readback &readback) {
   double sum = 0.0;
   double sum_squares = 0.0;
   size_t count = 0;

   for (size_t index = 0; index < readback.values.size(); index += readback.channels) {
      double value = readback.values[index];

      sum += value;
      sum_squares += value * value;
      count++;
   }

   if (count == 0) {
      return 0.0f;
   }

   double mean = sum / static_cast<double>(count);

   return static_cast<float>(std::sqrt(std::max(0.0, sum_squares / static_cast<double>(count) - mean * mean)));
}

// The other scenes hold linear gradients and hard edges, where the sharpen
// kernel finds almost nothing and its ringing clamp holds edges in place, so
// clarity carries the sharpening checks there. A mid-gray grating a few pixels
// across, on near geometry, is detail it has to strengthen.
void check_sharpen_detail(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene detail = {"detail",
                   [](float u, float v, float *rgba) {
                      float grating = std::sin(u * 628.3f) * std::sin(v * 377.0f);

                      rgba[0] = rgba[1] = rgba[2] = 0.45f + 0.08f * grating;
                      rgba[3] = 1.0f;
                   },
                   [](float, float) { return raw_depth_at(10.0f); }};
   id<MTLTexture> color = make_color(queue.device, pipelines->color_format, options, detail);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, detail);
   PSParams params = effect_params(1);

   params.clarityAmount = 0.0f;
   params.dofEnabled = 0.0f;
   params.sharpAmount = 0.0f;

   Readback source = read_texture(queue, color);
   Readback off = read_texture(queue, render_finish(queue, pipelines, color, depth, params).sharpened);

   params.sharpAmount = 1.0f;

   Readback on = read_texture(queue, render_finish(queue, pipelines, color, depth, params).sharpened);

   float unsharpened_drift = max_difference(source, off);
   float gain = spread(on) / std::max(spread(off), 1e-6f);

   expect(unsharpened_drift <= 1e-3f, "sharpening at zero changed fine detail by " + std::to_string(unsharpened_drift));
   expect(gain >= 1.25f, "sharpening at 1 raised the contrast of fine detail only " + std::to_string(gain) + " times");
   std::printf("sharpening at 1 raised fine detail contrast %.2f times\n", gain);
}

float band_free_ramp(float u) {
   return 0.30f + 0.06f * u;
}

// A gentle gray ramp rounded to 8-bit steps, about 21 pixels a band at the
// check's size, above a hard 0.25 edge deband must leave alone. Deband runs
// with its defaults, dithering included, on near geometry.
void check_deband_banding(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene banded = {"banded",
                   [](float u, float v, float *rgba) {
                      bool is_edge_half = v > 0.5f;
                      float banded_ramp = std::round(band_free_ramp(u) * 255.0f) / 255.0f;
                      float edge = u > 0.5f ? 0.55f : 0.30f;

                      rgba[0] = rgba[1] = rgba[2] = is_edge_half ? edge : banded_ramp;
                      rgba[3] = 1.0f;
                   },
                   [](float, float) { return raw_depth_at(10.0f); }};
   id<MTLTexture> color = make_color(queue.device, pipelines->color_format, options, banded);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, banded);
   PSParams params = effect_params(1);

   params.clarityAmount = 0.0f;
   params.sharpAmount = 0.0f;
   params.dofEnabled = 0.0f;

   Readback source = read_texture(queue, color);
   Readback debanded = read_texture(queue, render_finish(queue, pipelines, color, depth, params).debanded);
   NSUInteger width = color.width;
   NSUInteger height = color.height;
   // Rows well inside the ramp half, clear of deband's reach into the edge half.
   NSUInteger ramp_rows = height / 2 - 30;
   double banded_error = 0.0;
   double debanded_error = 0.0;

   for (NSUInteger y = 0; y < ramp_rows; y++) {
      for (NSUInteger x = 0; x < width; x++) {
         size_t at = (y * width + x) * 4;
         float ramp = band_free_ramp((static_cast<float>(x) + 0.5f) / static_cast<float>(width));

         banded_error += std::fabs(source.values[at] - ramp);
         debanded_error += std::fabs(debanded.values[at] - ramp);
      }
   }

   NSUInteger edge_row = height * 3 / 4;
   size_t left = (edge_row * width + width / 2 - 3) * 4;
   size_t right = (edge_row * width + width / 2 + 2) * 4;
   float edge_before = source.values[right] - source.values[left];
   float edge_after = debanded.values[right] - debanded.values[left];
   double error_ratio = debanded_error / std::max(banded_error, 1e-9);

   expect(error_ratio <= 0.8, "deband left " + std::to_string(error_ratio) + " of the 8-bit banding error");
   expect(std::fabs(edge_after - edge_before) <= 0.01f,
          "deband moved a hard 0.25 edge to " + std::to_string(edge_after));
   std::printf("deband left %.2f of the banding error and a 0.25 edge at %.4f\n", error_ratio, edge_after);
}

// Mean of one channel over a screen-space rectangle of a target that covers the
// screen, as the composite samples AO over its whole allocation.
float region_mean(const Readback &readback, id<MTLTexture> texture, size_t channel, float u0, float u1, float v0,
                  float v1) {
   double sum = 0.0;
   size_t count = 0;

   for (NSUInteger y = 0; y < texture.height; y++) {
      float v = (static_cast<float>(y) + 0.5f) / static_cast<float>(texture.height);

      for (NSUInteger x = 0; x < texture.width; x++) {
         float u = (static_cast<float>(x) + 0.5f) / static_cast<float>(texture.width);
         bool inside = u >= u0 && u <= u1 && v >= v0 && v <= v1;

         if (inside) {
            sum += readback.values[(y * texture.width + x) * readback.channels + channel];
            count++;
         }
      }
   }

   return count == 0 ? NAN : static_cast<float>(sum / static_cast<double>(count));
}

// In the scene at Roblox-like distances the box's base meets the floor near
// v 0.43. AO has to darken that crease against floor at the same distance
// beside it, and leave open floor, a plane seen at grazing angles, unoccluded;
// a wrong reconstructed normal shades the whole floor instead.
void check_ao_geometry(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene scene = scene_named("distant");
   id<MTLTexture> color = make_color(queue.device, pipelines->color_format, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   Effects effects;
   FrameResult result;
   ParamAdjustment adjust = [](PSParams *params) { params->dofEnabled = 0.0f; };

   for (unsigned int frame = 1; frame <= 4; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
   }

   id<MTLTexture> ao = result.ao.occlusion;
   Readback readback = read_texture(queue, ao);

   if (readback.values.empty()) {
      expect(false, "AO occlusion could not be read");

      return;
   }

   const size_t visibility = 3;
   float crease = region_mean(readback, ao, visibility, 0.45f, 0.55f, 0.40f, 0.46f);
   float beside = region_mean(readback, ao, visibility, 0.05f, 0.15f, 0.40f, 0.46f);
   float open_left = region_mean(readback, ao, visibility, 0.03f, 0.30f, 0.27f, 0.97f);
   float open_right = region_mean(readback, ao, visibility, 0.70f, 0.97f, 0.27f, 0.97f);

   expect(crease <= beside - 0.02f, "AO left the box's base at " + std::to_string(crease) +
                                       " visibility against " + std::to_string(beside) + " beside it");
   expect(std::min(open_left, open_right) >= 0.98f,
          "AO shaded open floor to " + std::to_string(std::min(open_left, open_right)) + " visibility");
   std::printf("AO visibility: box base %.3f, floor beside it %.3f, open floor %.3f\n", crease, beside,
               std::min(open_left, open_right));
}

// Mean squared horizontal difference over a screen rectangle, the detail a blur
// removes; a blurred step keeps its total change, so absolute differences would
// not show it.
float region_detail(const Readback &readback, NSUInteger width, NSUInteger height, float u0, float u1, float v0,
                    float v1) {
   double sum = 0.0;
   size_t count = 0;

   for (NSUInteger y = 0; y < height; y++) {
      float v = (static_cast<float>(y) + 0.5f) / static_cast<float>(height);

      for (NSUInteger x = 0; x + 1 < width; x++) {
         float u = (static_cast<float>(x) + 0.5f) / static_cast<float>(width);
         bool inside = u >= u0 && u <= u1 && v >= v0 && v <= v1;

         if (!inside) {
            continue;
         }

         size_t at = (y * width + x) * 4;

         for (size_t channel = 0; channel < 3; channel++) {
            double difference = readback.values[at + 4 + channel] - readback.values[at + channel];

            sum += difference * difference;
         }

         count++;
      }
   }

   return count == 0 ? NAN : static_cast<float>(sum / static_cast<double>(count));
}

// Depth of field focused by hand on the box 20 studs away in the scene at
// Roblox-like distances, at a speed that reaches the focus at once, has to keep
// the box as detailed as without it and blur the floor far behind and close in
// front. Focus eases in wall-clock time, which autofocus would leave mid-way.
void check_dof_focus(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene scene = scene_named("distant");
   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   Effects effects;
   FrameResult result;
   ParamAdjustment focus_on_box = [](PSParams *params) {
      params->dofFocusMode = 0.0f;
      params->dofFocusDistance = 20.0f;
      params->dofAutoSpeed = 1.0e4f;
   };

   for (unsigned int frame = 1; frame <= 4; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, focus_on_box);
   }

   FrameResult without = result;

   without.params.dofEnabled = 0.0f;

   Readback defocused = read_texture(queue, render_composite(queue, pipelines, color, depth, result));
   Readback sharp = read_texture(queue, render_composite(queue, pipelines, color, depth, without));
   auto kept = [&](float u0, float u1, float v0, float v1) {
      float before = region_detail(sharp, color.width, color.height, u0, u1, v0, v1);

      return region_detail(defocused, color.width, color.height, u0, u1, v0, v1) / std::max(before, 1e-9f);
   };
   float box = kept(0.42f, 0.58f, 0.31f, 0.41f);
   float far_floor = kept(0.05f, 0.35f, 0.26f, 0.30f);
   float near_floor = kept(0.05f, 0.95f, 0.88f, 0.98f);

   expect(box >= 0.9f, "depth of field focused on the box kept " + std::to_string(box) + " of its detail");
   expect(far_floor <= 0.5f, "depth of field kept " + std::to_string(far_floor) + " of the far floor's detail");
   expect(near_floor <= 0.5f, "depth of field kept " + std::to_string(near_floor) + " of the near floor's detail");
   std::printf("depth of field at %.1f studs kept detail: box %.2f, far floor %.2f, near floor %.2f\n",
               result.params.dofCurrentFocus, box, far_floor, near_floor);
}

// SSR reflects the box in the floor just in front of its base, the way a mirror
// image sits below an object, and nothing in open floor, whose reflected rays
// leave over the far floor into the sky. The box is red and the rest gray so a
// reflected color says what the ray hit; reflections come back in linear light.
void check_ssr_reflection(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene scene = scene_named("distant");

   scene.color = [](float u, float v, float *rgba) {
      bool is_box = distant_depth(u, v) == raw_depth_at(20.0f);
      bool is_sky = v < 0.25f;

      rgba[0] = is_box ? 1.0f : (is_sky ? 0.5f : 0.3f);
      rgba[1] = is_box ? 0.05f : (is_sky ? 0.6f : 0.3f);
      rgba[2] = is_box ? 0.05f : (is_sky ? 0.9f : 0.3f);
      rgba[3] = 1.0f;
   };

   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   Effects effects;
   FrameResult result;
   ParamAdjustment adjust = [](PSParams *params) { params->dofEnabled = 0.0f; };

   for (unsigned int frame = 1; frame <= 16; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
   }

   id<MTLTexture> ssr = result.ssr.reflection;
   Readback readback = read_texture(queue, ssr);

   if (readback.values.empty()) {
      expect(false, "the SSR reflection could not be read");

      return;
   }

   auto mean = [&](size_t channel, float u0, float u1) { return region_mean(readback, ssr, channel, u0, u1, 0.43f, 0.50f); };
   float red = mean(0, 0.45f, 0.55f);
   float other = std::max(mean(1, 0.45f, 0.55f), mean(2, 0.45f, 0.55f));
   float confidence = mean(3, 0.45f, 0.55f);
   float open_confidence = mean(3, 0.05f, 0.25f);

   expect(confidence >= 0.5f && red >= 0.5f && red >= 5.0f * other,
          "SSR reflected (" + std::to_string(red) + ", " + std::to_string(other) + ") at " +
             std::to_string(confidence) + " confidence in front of the red box");
   expect(open_confidence <= 0.1f,
          "SSR reflected something at " + std::to_string(open_confidence) + " confidence in open floor");
   std::printf("SSR in front of the box: red %.3f against %.3f at %.3f confidence; open floor %.3f\n", red, other,
               confidence, open_confidence);
}

// God rays over open sky with a pillar of geometry left of the sun, colored like
// the sky so only its depth sets it apart: sky the pillar stands between and
// the sun has to get fewer shafts than the same sky mirrored across the sun,
// where nothing stands in the way.
void check_godray_occlusion(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   auto is_pillar = [](float u) { return u > 0.28f && u < 0.34f; };
   Scene scene = {"pillar",
                  [](float, float, float *rgba) {
                     rgba[0] = rgba[1] = rgba[2] = 0.8f;
                     rgba[3] = 1.0f;
                  },
                  [is_pillar](float u, float) { return is_pillar(u) ? raw_depth_at(30.0f) : 0.0f; }};
   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   Effects effects;
   FrameResult result;
   // Auto exposure adapts in wall-clock time and scales the shafts.
   ParamAdjustment adjust = [](PSParams *params) {
      params->dofEnabled = 0.0f;
      params->aeEnabled = 0.0f;
   };

   for (unsigned int frame = 1; frame <= 16; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
   }

   id<MTLTexture> rays = result.godrays;
   Readback readback = read_texture(queue, rays);

   if (readback.values.empty()) {
      expect(false, "god rays produced nothing over open sky");

      return;
   }

   float shadowed = region_mean(readback, rays, 0, 0.10f, 0.20f, 0.20f, 0.80f);
   float open = region_mean(readback, rays, 0, 0.80f, 0.90f, 0.20f, 0.80f);

   expect(open >= 0.01f, "god rays over open sky reached only " + std::to_string(open));
   expect(shadowed <= 0.95f * open, "god rays behind the pillar reached " + std::to_string(shadowed) +
                                       " against " + std::to_string(open) + " in open sky");
   std::printf("god rays behind a pillar %.4f, in open sky %.4f\n", shadowed, open);
}

// Mean flare ghost brightness around a point, from a black scene with one
// bright spot.
struct GhostReading {
   float at_mirror;
   float at_other_mirror;
};

GhostReading read_ghosts(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options,
                         float source_u) {
   Scene scene = {"spot",
                  [source_u](float u, float v, float *rgba) {
                     float across = (u - source_u) * 1.78f;
                     float down = v - 0.35f;
                     bool is_spot = across * across + down * down < 0.04f * 0.04f;

                     // Linear 9 once decoded, well past the bright-pass threshold.
                     rgba[0] = rgba[1] = rgba[2] = is_spot ? 3.0f : 0.0f;
                     rgba[3] = 1.0f;
                  },
                  [](float, float) { return raw_depth_at(50.0f); }};
   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   Effects effects;
   FrameResult result;
   ParamAdjustment ghosts_only = [](PSParams *params) {
      params->dofEnabled = 0.0f;
      params->aeEnabled = 0.0f;
      params->flareTemporal = 0.0f;
      params->streakEnabled = 0.0f;
      params->haloEnabled = 0.0f;
      params->dirtEnabled = 0.0f;
   };

   for (unsigned int frame = 1; frame <= 4; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, ghosts_only);
   }

   Readback readback = read_texture(queue, result.flare);
   GhostReading reading = {0.0f, 0.0f};

   if (readback.values.empty()) {
      return reading;
   }

   float mirror_u = 1.0f - source_u;
   float other_mirror_u = source_u;

   reading.at_mirror = region_mean(readback, result.flare, 1, mirror_u - 0.08f, mirror_u + 0.08f, 0.57f, 0.73f);
   reading.at_other_mirror = region_mean(readback, result.flare, 1, other_mirror_u - 0.08f, other_mirror_u + 0.08f,
                                         0.57f, 0.73f);

   return reading;
}

// Lens flare ghosts sit across the screen center from the bright source that
// casts them. A spot left of center and the same spot mirrored right each
// have to light the point opposite themselves and leave the point opposite the
// other nearly dark.
void check_flare_ghosts(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   for (float source_u : {0.25f, 0.75f}) {
      GhostReading reading = read_ghosts(queue, pipelines, options, source_u);
      std::string label = "flare ghosts of a spot at u " + std::to_string(source_u).substr(0, 4);

      expect(reading.at_mirror >= 0.005f, label + " reached " + std::to_string(reading.at_mirror) +
                                             " across the center");
      expect(reading.at_mirror >= 10.0f * reading.at_other_mirror,
             label + " were " + std::to_string(reading.at_mirror) + " across the center and " +
                std::to_string(reading.at_other_mirror) + " on the spot's own side");
      std::printf("%s: %.4f across the center, %.4f on its own side\n", label.c_str(), reading.at_mirror,
                  reading.at_other_mirror);
   }
}

// Bloom spreads a bright spot into a glow around it and leaves the rest of a
// dim scene alone. The composite at defaults with bloom at 0.5 is compared
// with the same composite without it.
void check_bloom_glow(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene scene = {"spot",
                  [](float u, float v, float *rgba) {
                     float across = (u - 0.5f) * 1.78f;
                     float down = v - 0.5f;
                     bool is_spot = across * across + down * down < 0.03f * 0.03f;

                     rgba[0] = rgba[1] = rgba[2] = is_spot ? 3.0f : 0.05f;
                     rgba[3] = 1.0f;
                  },
                  [](float, float) { return raw_depth_at(50.0f); }};
   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   FrameResult frame = neutral_frame();

   frame.params.bloomIntensity = 0.5f;

   id<MTLTexture> bloomed_target = render_composite(queue, pipelines, color, depth, frame);
   Readback bloomed = read_texture(queue, bloomed_target);

   frame.params.bloomIntensity = 0.0f;

   Readback plain = read_texture(queue, render_composite(queue, pipelines, color, depth, frame));
   auto glow = [&](float u0, float u1, float v0, float v1) {
      return region_mean(bloomed, bloomed_target, 1, u0, u1, v0, v1) -
             region_mean(plain, bloomed_target, 1, u0, u1, v0, v1);
   };
   float beside = glow(0.54f, 0.58f, 0.47f, 0.53f);
   float far = glow(0.85f, 0.95f, 0.05f, 0.15f);

   expect(beside >= 0.1f, "bloom brightened the dim scene beside a bright spot by only " + std::to_string(beside));
   expect(std::fabs(far) <= 0.01f, "bloom moved a far corner of the scene by " + std::to_string(far));
   std::printf("bloom beside a bright spot +%.3f, in a far corner %+.4f\n", beside, far);
}

// Grade amount fades the whole grade, white balance, mixer and offset
// included: at 0 a red offset leaves the composite as it is without one, and at
// 1 it reddens the scene.
void check_grade_amount(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene scene = {"gray",
                  [](float, float, float *rgba) {
                     rgba[0] = rgba[1] = rgba[2] = 0.25f;
                     rgba[3] = 1.0f;
                  },
                  [](float, float) { return raw_depth_at(50.0f); }};
   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, options, scene);
   FrameResult frame = neutral_frame();

   frame.params.cgEnabled = 1.0f;
   frame.params.cgAmount = 0.0f;

   id<MTLTexture> target = render_composite(queue, pipelines, color, depth, frame);
   Readback ungraded = read_texture(queue, target);

   frame.params.cgOffsetR = 0.1f;

   Readback faded = read_texture(queue, render_composite(queue, pipelines, color, depth, frame));

   frame.params.cgAmount = 1.0f;

   Readback graded = read_texture(queue, render_composite(queue, pipelines, color, depth, frame));
   float faded_change = max_difference(ungraded, faded);
   float red_gain = region_mean(graded, target, 0, 0.0f, 1.0f, 0.0f, 1.0f) -
                    region_mean(ungraded, target, 0, 0.0f, 1.0f, 0.0f, 1.0f);

   expect(faded_change <= 1e-3f, "a red offset at grade amount 0 changed the scene by " + std::to_string(faded_change));
   expect(red_gain >= 0.02f, "a red offset at grade amount 1 raised red by only " + std::to_string(red_gain));
   std::printf("grade amount 0 with a red offset changes %.5f, amount 1 raises red %.3f\n", faded_change, red_gain);
}

// A scene that reaches the composite again without being rendered again, as the Home screen
// does, holds the last grade, because the grade is written into the scene. Grading in place
// compounds a red offset each time; grading from the copy taken before the first grade, as
// the coordinator does for a repeated render, gives the same image every time.
void check_static_scene_grade(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Scene scene = {"gray",
                  [](float, float, float *rgba) {
                     rgba[0] = rgba[1] = rgba[2] = 0.25f;
                     rgba[3] = 1.0f;
                  },
                  [](float, float) { return raw_depth_at(50.0f); }};
   id<MTLDevice> device = queue.device;
   id<MTLTexture> depth = make_depth(device, queue, options, scene);
   FrameResult frame = neutral_frame();

   frame.params.cgEnabled = 1.0f;
   frame.params.cgAmount = 1.0f;
   frame.params.cgOffsetR = 0.1f;

   auto copy = [&](id<MTLTexture> from, id<MTLTexture> to) {
      id<MTLCommandBuffer> commands = [queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];

      [blit copyFromTexture:from toTexture:to];
      [blit endEncoding];
      [commands commit];
      [commands waitUntilCompleted];
   };
   auto red_of = [&](id<MTLTexture> texture) {
      Readback readback = read_texture(queue, texture);

      return region_mean(readback, texture, 0, 0.0f, 1.0f, 0.0f, 1.0f);
   };

   const int repeats = 4;
   float in_place[repeats];
   float from_copy[repeats];

   id<MTLTexture> graded_in_place = make_color(device, MTLPixelFormatRGBA16Float, options, scene);

   for (int repeat = 0; repeat < repeats; repeat++) {
      id<MTLTexture> output = render_composite(queue, pipelines, graded_in_place, depth, frame);

      copy(output, graded_in_place);
      in_place[repeat] = red_of(graded_in_place);
   }

   id<MTLTexture> shown = make_color(device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> clean_copy = make_color(device, MTLPixelFormatRGBA16Float, options, scene);
   PSCleanScene clean;
   const uint64_t epoch = 5;

   for (int repeat = 0; repeat < repeats; repeat++) {
      if (!ps_clean_scene_holds(clean, (__bridge const void *)shown, epoch)) {
         copy(shown, clean_copy);
         ps_clean_scene_record(clean, (__bridge const void *)shown, epoch);
      }

      id<MTLTexture> output = render_composite(queue, pipelines, clean_copy, depth, frame);

      copy(output, shown);
      from_copy[repeat] = red_of(shown);
   }

   float drift = in_place[repeats - 1] - in_place[0];
   float from_copy_drift = std::fabs(from_copy[repeats - 1] - from_copy[0]);

   expect(drift >= 0.15f, "known bad: grading a graded scene again moved red by only " + std::to_string(drift));
   expect(from_copy_drift <= 1e-3f,
          "grading a repeated scene from its copy moved red by " + std::to_string(from_copy_drift));
   expect(std::fabs(from_copy[0] - in_place[0]) <= 1e-3f, "the first grade differs with and without the copy");
   std::printf("static scene graded %d times: red %.3f to %.3f in place, %.3f to %.3f from the copy\n", repeats,
               in_place[0], in_place[repeats - 1], from_copy[0], from_copy[repeats - 1]);
}

struct SceneOutcome {
   float ev = 0.0f;
};

SceneOutcome check_scene(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines,
                         MTLPixelFormat format, const Options &options, const Scene &scene) {
   std::string label = std::string(format_name(format)) + " " + scene.name;
   id<MTLDevice> device = queue.device;
   id<MTLTexture> color = make_color(device, format, options, scene);
   id<MTLTexture> depth = make_depth(device, queue, options, scene);
   Effects effects;
   FrameResult result;
   const unsigned int frame_count = 8;

   for (unsigned int frame = 1; frame <= frame_count; frame++) {
      result = render_frame(&effects, queue, pipelines, color, depth, frame, nullptr);
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
   }

   PSParams params = effect_params(frame_count);

   expect(result.flare != nil && result.godrays != nil && result.ao.active && result.ssr.active && result.gi.active && result.dof.active,
          label + ": an effect did not run");
   expect(std::isfinite(result.ev), label + ": auto exposure EV is not finite");
   expect(result.ev >= params.aeMinEV - 1e-3f && result.ev <= params.aeMaxEV + 1e-3f,
          label + ": auto exposure EV left its rails");
   expect(std::isfinite(result.focus), label + ": DoF focus is not finite");

   struct Output {
      const char *name;
      id<MTLTexture> texture;
   };

   const Output outputs[] = {
      {"flare", result.flare}, {"god rays", result.godrays},
      {"AO occlusion", result.ao.occlusion}, {"AO prepared", result.ao.prepared},
      {"SSR reflection", result.ssr.reflection}, {"SSR depth", result.ssr.depth},
      {"SSR metadata", result.ssr.metadata},
      {"GI illumination", result.gi.illumination}, {"GI depth", result.gi.depth},
      {"DoF pack", result.dof.pack}, {"DoF far field", result.dof.far_field},
      {"DoF near field", result.dof.near_field},
   };

   bool is_stepped = std::strcmp(scene.name, "stepped") == 0;
   bool has_detail = is_stepped || std::strcmp(scene.name, "distant") == 0;

   for (const Output &output : outputs) {
      Readback readback = read_texture(queue, output.texture);
      size_t non_finite = count_non_finite(readback);

      expect(!readback.values.empty(), label + ": " + output.name + " could not be read");
      expect(non_finite == 0, label + ": " + output.name + " has " + std::to_string(non_finite) +
                                 " non-finite values");

      if (has_detail) {
         expect(varies(readback), label + ": " + output.name + " does not respond to the scene");
      }
   }

   if (format == MTLPixelFormatRGBA16Float) {
      PSParams finish_params = effect_params(frame_count);

      // DoF takes sharpening off defocused geometry, which is most of this scene.
      finish_params.dofEnabled = 0.0f;

      FinishResult finish = render_finish(queue, pipelines, color, depth, finish_params);

      check_finish_outputs(queue, finish, label);

      if (is_stepped) {
         size_t sharpened = count_changed(read_texture(queue, color), read_texture(queue, finish.sharpened));

         expect(sharpened > 0, label + ": sharpening changed no pixel");
      }

      size_t composite_non_finite = count_non_finite(read_texture(queue, render_composite(queue, pipelines, color,
                                                                                            depth, result)));

      expect(composite_non_finite == 0, label + ": the composite has " + std::to_string(composite_non_finite) +
                                           " non-finite values");

      Effects featured_effects;
      FrameResult featured;
      ParamAdjustment all_features = [](PSParams *params) { enable_composite_features(params); };

      for (unsigned int frame = 1; frame <= 2; frame++) {
         featured = render_frame(&featured_effects, queue, pipelines, color, depth, frame, all_features);
      }

      size_t featured_non_finite = count_non_finite(read_texture(queue, render_composite(queue, pipelines, color,
                                                                                           depth, featured)));

      expect(featured_non_finite == 0, label + ": the composite with every feature on has " +
                                          std::to_string(featured_non_finite) + " non-finite values");

      if (is_stepped) {
         Readback source = read_texture(queue, color);
         FrameResult graded = result;

         graded.params.exposure = 1.0f;

         size_t exposed = count_changed(source, read_texture(queue, render_composite(queue, pipelines, color, depth,
                                                                                        graded)));

         expect(exposed > 0, label + ": one stop of exposure changed no pixel");

         FrameResult overexposed = result;

         overexposed.params.exposure = 200.0f;

         Readback blown = read_texture(queue, render_composite(queue, pipelines, color, depth, overexposed));
         size_t black = 0;

         for (size_t index = 0; index + 3 < blown.values.size(); index += 4) {
            bool is_black = blown.values[index] == 0.0f && blown.values[index + 1] == 0.0f &&
                            blown.values[index + 2] == 0.0f;

            black += is_black ? 1 : 0;
         }

         // The stepped scene has no black pixel, so an overexposed one must not
         // have any either: a NaN inside the grade comes out of saturate as 0.
         expect(black == 0, label + ": 200 EV of exposure turned " + std::to_string(black) +
                                " pixels black instead of white");

         FrameResult rays = result;

         rays.params.godrays = 1.0f;
         rays.params.godrayExposure = 200.0f;

         // Zero shafts times an infinite gain is NaN, which would black out the
         // scene the same way.
         size_t darkened = count_changed(source, read_texture(queue, render_composite(queue, pipelines, color,
                                                                                       depth, neutral_rays(rays))));

         expect(darkened == 0, label + ": 200 EV of god ray exposure over no shafts changed " +
                                   std::to_string(darkened) + " pixels");

         float drift = max_difference(source, read_texture(queue, render_composite(queue, pipelines, color, depth,
                                                                                      neutral_frame())));

         // One half-float step near 1.0 is 0.000488; the devs verified the grade at
         // defaults as an identity pass in game.
         expect(drift <= 1e-3f, label + ": the composite at defaults changed the scene by " +
                                   std::to_string(drift));
      }
   }

   // Whichever pass comes last writes the scene through the pipeline built for
   // the scene format: the composite at the defaults, sharpening when deband is
   // off. RGBA16Float is left out: no such scene has been observed in game, and
   // the composite saturates what it writes there.
   bool is_packed_scene = format == MTLPixelFormatRGB10A2Unorm || format == MTLPixelFormatBGRA8Unorm;

   if (is_packed_scene) {
      float step = format == MTLPixelFormatRGB10A2Unorm ? 1.0f / 1023.0f : 1.0f / 255.0f;
      Readback source = read_texture(queue, color);
      Readback written = read_texture(queue, render_composite(queue, pipelines, color, depth, neutral_frame(),
                                                              nullptr, CompositeTarget::scene));
      float drift = max_difference(source, written);

      expect(!written.values.empty() && written.values.size() == source.values.size(),
             label + ": the composite written to the scene could not be read");
      expect(drift <= step, label + ": the composite at defaults changed the scene it writes by " +
                               std::to_string(drift));

      PSParams finish_params = effect_params(frame_count);

      // DoF takes sharpening off defocused geometry, which is most of this scene.
      finish_params.dofEnabled = 0.0f;

      Readback handoff = read_texture(queue, render_finish(queue, pipelines, color, depth, finish_params).sharpened);
      Readback sharpened = read_texture(queue, render_finish(queue, pipelines, color, depth, finish_params, nullptr,
                                                             FinishChain::sharpen_only)
                                                  .sharpened);

      // The handoff is rounded to half floats, so the two agree within a step
      // and a half rather than half a step.
      float sharpen_drift = max_color_difference_in_range(handoff, sharpened);

      expect(sharpened.values.size() == source.values.size(),
             label + ": sharpening written to the scene could not be read");
      expect(sharpen_drift <= 1.5f * step, label + ": sharpening written to the scene differs from the handoff by " +
                                               std::to_string(sharpen_drift));

      if (is_stepped) {
         expect(count_changed(source, sharpened) > 0, label + ": sharpening written to the scene changed no pixel");
      }
   }

   std::printf("%-12s %-10s ev=%7.3f focus=%9.3f\n", format_name(format), scene.name, result.ev,
               result.focus);

   SceneOutcome outcome;
   outcome.ev = result.ev;

   return outcome;
}

// The stepped scene after its box moved right and the sun side of the sky warmed,
// so every temporal effect sees the change.
Scene moved_scene() {
   Scene moved = scene_named("stepped");

   moved.name = "moved";
   moved.depth = [](float u, float v) { return stepped_depth(u - 0.25f, v); };
   moved.color = [](float u, float v, float *rgba) {
      bool checker = (int(u * 16.0f) + int(v * 9.0f)) % 2 == 0;
      bool is_box = u > 0.65f && u < 0.85f && v > 0.45f && v < 0.8f;
      bool is_sky = v < 0.25f;

      rgba[0] = is_box ? 1.0f : (is_sky ? std::min(u + 0.3f, 1.0f) : u);
      rgba[1] = is_box ? 0.1f : v;
      rgba[2] = checker ? 0.8f : 0.2f;
      rgba[3] = 1.0f;
   };

   return moved;
}

struct HistoryOutput {
   const char *name;
   std::function<id<MTLTexture>(const FrameResult &)> texture;
   bool checked;
};

// Stale history: the stepped scene for 12 frames, then the moved one, compared
// frame by frame with a run that saw only the moved scene, at the same frame
// numbers so animated jitter lines up. Auto exposure and depth of field are
// off; auto exposure adapts in wall-clock time and depth of field fades the
// depth effects. Prints how many frames each temporal output takes to match
// again, and fails when one has not within 48 frames, which catches history
// that is never rejected. SSR is reported only: its reactive mask compares
// against the history it then weights, so it can settle into a different
// steady state after a change (docs/PLAYBOOK.md).
void check_history(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   id<MTLDevice> device = queue.device;
   Scene before = scene_named("stepped");
   Scene after = moved_scene();
   id<MTLTexture> color_before = make_color(device, MTLPixelFormatRGBA16Float, options, before);
   id<MTLTexture> depth_before = make_depth(device, queue, options, before);
   id<MTLTexture> color_after = make_color(device, MTLPixelFormatRGBA16Float, options, after);
   id<MTLTexture> depth_after = make_depth(device, queue, options, after);
   ParamAdjustment adjust = [](PSParams *params) {
      params->aeEnabled = 0.0f;
      params->dofEnabled = 0.0f;
   };
   const HistoryOutput outputs[] = {
      {"flare", [](const FrameResult &frame) { return frame.flare; }, true},
      {"god rays", [](const FrameResult &frame) { return frame.godrays; }, true},
      {"AO", [](const FrameResult &frame) { return frame.ao.occlusion; }, true},
      {"GI", [](const FrameResult &frame) { return frame.gi.illumination; }, true},
      {"SSR", [](const FrameResult &frame) { return frame.ssr.reflection; }, false},
   };
   const size_t output_count = std::size(outputs);
   const unsigned int change_frame = 12;
   const unsigned int deadline = 48;
   const unsigned int watched_frames = 60;
   std::vector<unsigned int> settled_after(output_count, 0);
   std::vector<size_t> first_difference(output_count, 0);
   std::vector<size_t> last_difference(output_count, 0);
   Effects fresh;
   Effects changed;

   for (unsigned int frame = 1; frame <= change_frame + watched_frames; frame++) {
      bool scene_changed = frame > change_frame;
      FrameResult reference = render_frame(&fresh, queue, pipelines, color_after, depth_after, frame, adjust);
      FrameResult result = render_frame(&changed, queue, pipelines, scene_changed ? color_after : color_before,
                                        scene_changed ? depth_after : depth_before, frame, adjust);

      if (!scene_changed) {
         continue;
      }

      unsigned int since_change = frame - change_frame;

      for (size_t index = 0; index < output_count; index++) {
         size_t changed_values = count_changed(read_texture(queue, outputs[index].texture(reference)),
                                               read_texture(queue, outputs[index].texture(result)));

         if (since_change == 1) {
            first_difference[index] = changed_values;
         }

         if (changed_values != 0) {
            settled_after[index] = since_change + 1;
         }

         last_difference[index] = changed_values;
      }
   }

   for (size_t index = 0; index < output_count; index++) {
      const HistoryOutput &output = outputs[index];
      bool settled = last_difference[index] == 0;

      if (settled) {
         std::printf("history %-8s %zu values off after the change, settled after %u frames\n", output.name,
                     first_difference[index], settled_after[index]);
      } else {
         std::printf("history %-8s %zu values off after the change, %zu still off after %u frames\n", output.name,
                     first_difference[index], last_difference[index], watched_frames);
      }

      bool on_time = settled && settled_after[index] <= deadline;

      if (output.checked) {
         expect(on_time, std::string(output.name) + " did not match a fresh start within " + std::to_string(deadline) +
                            " frames of the scene change");
      }
   }
}

typedef struct {
   const char *name;
   int slot;
   int flags;
} ParamRow;

#define PS_EFFECT_CHECK_ROW(name, slot, flags) {name, slot, flags},

const ParamRow kParamRows[] = {PS_PARAM_TABLE(PS_EFFECT_CHECK_ROW)};

bool is_saved_param_of(const ParamRow &row, const std::vector<const char *> &prefixes) {
   bool is_saved = row.flags == PS_PARAM_SAVED;

   for (const char *prefix : prefixes) {
      size_t length = std::strlen(prefix);
      bool has_prefix = std::strncmp(row.name, prefix, length) == 0;

      // Only a name that starts with the whole prefix is long enough to read past it.
      if (!is_saved || !has_prefix) {
         continue;
      }

      if (std::isupper(static_cast<unsigned char>(row.name[length])) != 0) {
         return true;
      }
   }

   return false;
}

// The sun position is volatile, but the coordinator derives it on the CPU from
// saved values: in the fixed source mode a typed anchor becomes the sun as is.
bool is_sun_param(const ParamRow &row) {
   return std::strncmp(row.name, "godrayCurrent", std::strlen("godrayCurrent")) == 0;
}

const float kExtremes[] = {0.0f, -1.0f, 1.0e6f, -1.0e6f, 1.0e18f, -1.0e18f, 3.0e38f, -3.0e38f};

// A config can carry any finite value for a saved parameter, so each one the
// depth effects read is pushed to the edges of float, one at a time. Every loop
// these shaders run is clamped, so none of these values can stall the GPU.
void sweep_params(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options,
                  const Scene &scene) {
   id<MTLDevice> device = queue.device;
   id<MTLTexture> color = make_color(device, pipelines->color_format, options, scene);
   id<MTLTexture> depth = make_depth(device, queue, options, scene);
   int swept = 0;

   for (const ParamRow &row : kParamRows) {
      bool is_effect_param = is_saved_param_of(
         row, {"flare", "streak", "ghost", "halo", "dirt", "godray", "ao", "ssr", "gi", "dof", "ae"});

      if (!is_effect_param && !is_sun_param(row)) {
         continue;
      }

      for (float extreme : kExtremes) {
         Effects effects;
         FrameResult result;
         int slot = row.slot;
         ParamAdjustment adjust = [slot, extreme](PSParams *params) {
            reinterpret_cast<float *>(params)[slot] = extreme;
         };

         for (unsigned int frame = 1; frame <= 3; frame++) {
            result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
         }

         char label[128];
         std::snprintf(label, sizeof(label), "sweep %s %s=%g", scene.name, row.name, static_cast<double>(extreme));

         expect(std::isfinite(result.ev), std::string(label) + ": auto exposure EV is not finite");
         expect(std::isfinite(result.focus), std::string(label) + ": DoF focus is not finite");

         const id<MTLTexture> textures[] = {result.flare, result.godrays, result.ao.occlusion,
                                           result.ao.prepared, result.ssr.reflection, result.ssr.depth,
                                           result.ssr.metadata, result.gi.illumination, result.gi.depth,
                                           result.dof.pack, result.dof.far_field, result.dof.near_field};
         const char *names[] = {"flare", "god rays", "AO occlusion", "AO prepared", "SSR reflection",
                                "SSR depth", "SSR metadata", "GI illumination", "GI depth", "DoF pack",
                                "DoF far field", "DoF near field"};

         for (size_t index = 0; index < 12; index++) {
            if (textures[index] == nil) {
               continue;
            }

            size_t non_finite = count_non_finite(read_texture(queue, textures[index]));

            expect(non_finite == 0, std::string(label) + ": " + names[index] + " has " +
                                       std::to_string(non_finite) + " non-finite values");
         }

         swept++;
      }
   }

   std::printf("swept %d depth effect parameter values in %s\n", swept, scene.name);
}

// The same for the clarity, sharpening and deband passes, whose loops are
// fixed or clamped as well.
void sweep_finish_params(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options,
                         const Scene &scene) {
   id<MTLDevice> device = queue.device;
   id<MTLTexture> color = make_color(device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(device, queue, options, scene);
   int swept = 0;

   for (const ParamRow &row : kParamRows) {
      if (!is_saved_param_of(row, {"sharp", "clarity", "deband"})) {
         continue;
      }

      for (float extreme : kExtremes) {
         PSParams params = effect_params(1);

         reinterpret_cast<float *>(&params)[row.slot] = extreme;

         char label[128];
         std::snprintf(label, sizeof(label), "sweep %s %s=%g", scene.name, row.name, static_cast<double>(extreme));

         check_finish_outputs(queue, render_finish(queue, pipelines, color, depth, params), label);
         swept++;
      }
   }

   std::printf("swept %d clarity, sharpen and deband parameter values in %s\n", swept, scene.name);
}

// Every saved parameter through the depth effects, bloom and the composite, the
// path a typed value or a config takes to the screen, with every composite
// feature on.
void sweep_composite_params(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options,
                            const Scene &scene) {
   id<MTLDevice> device = queue.device;
   id<MTLTexture> color = make_color(device, MTLPixelFormatRGBA16Float, options, scene);
   id<MTLTexture> depth = make_depth(device, queue, options, scene);
   int swept = 0;

   for (const ParamRow &row : kParamRows) {
      if (row.flags != PS_PARAM_SAVED) {
         continue;
      }

      bool is_dof_param = std::strncmp(row.name, "dof", 3) == 0;

      for (float extreme : kExtremes) {
         Effects effects;
         FrameResult result;
         int slot = row.slot;
         ParamAdjustment adjust = [slot, extreme, is_dof_param](PSParams *params) {
            enable_composite_features(params);
            params->dofEnabled = is_dof_param ? 1.0f : 0.0f;
            reinterpret_cast<float *>(params)[slot] = extreme;
         };

         for (unsigned int frame = 1; frame <= 2; frame++) {
            result = render_frame(&effects, queue, pipelines, color, depth, frame, adjust);
         }

         size_t non_finite = count_non_finite(read_texture(queue, render_composite(queue, pipelines, color, depth,
                                                                                    result)));
         char label[128];

         std::snprintf(label, sizeof(label), "sweep %s %s=%g", scene.name, row.name, static_cast<double>(extreme));
         expect(non_finite == 0, std::string(label) + ": the composite has " + std::to_string(non_finite) +
                                    " non-finite values");
         swept++;
      }
   }

   std::printf("swept %d parameter values through the composite in %s\n", swept, scene.name);
}

// GPU time of every built-in effect at 1920x1080 in RGB10A2, the size and format
// of the in-game scenes observed so far, on the scene at Roblox-like distances
// with every effect and composite feature on. Each effect runs alone in its own
// command buffer, and the GPU idles between them here, so it may run at a lower
// clock than in a game: a baseline to compare changes on the host, not a budget
// for a game frame. --set values apply on top, so the cost of one setting is the
// difference between two runs.
void check_timing(id<MTLCommandQueue> queue, const PSRenderPipelineSet *pipelines, const Options &options) {
   Options size;

   size.width = 1920;
   size.height = 1080;

   Scene scene = scene_named("distant");
   id<MTLTexture> color = make_color(queue.device, MTLPixelFormatRGB10A2Unorm, size, scene);
   id<MTLTexture> depth = make_depth(queue.device, queue, size, scene);
   const unsigned int warm_up_frames = 16;
   const unsigned int measured_frames = 64;
   std::vector<const char *> names;
   std::vector<std::vector<double>> samples;
   Effects effects;
   PassTiming composite_timing;
   PassTiming finish_timing;
   ParamAdjustment apply_overrides = [&options](PSParams *params) {
      for (const auto &[slot, value] : options.timing_overrides) {
         reinterpret_cast<float *>(params)[slot] = value;
      }
   };

   for (unsigned int frame = 1; frame <= warm_up_frames + measured_frames; frame++) {
      StageTimes times;
      FrameResult result = render_frame(&effects, queue, pipelines, color, depth, frame, apply_overrides, &times);
      FrameResult composited = result;

      enable_composite_features(&composited.params);
      composited.params.dofEnabled = result.params.dofEnabled;
      apply_overrides(&composited.params);
      render_composite(queue, pipelines, color, depth, composited, &composite_timing);
      render_finish(queue, pipelines, color, depth, result.params, &finish_timing);
      times.push_back({"bloom and composite", composite_timing.gpu_ms});
      times.push_back({"clarity, sharpen, deband", finish_timing.gpu_ms});

      if (frame <= warm_up_frames) {
         continue;
      }

      if (names.empty()) {
         for (const StageTime &stage : times) {
            names.push_back(stage.name);
         }

         samples.resize(names.size());
      }

      for (size_t index = 0; index < times.size() && index < samples.size(); index++) {
         samples[index].push_back(times[index].gpu_ms);
      }
   }

   // An empty command buffer reads about 0.0001 ms on the host, and the smallest
   // stage, focus metering, about 0.04 ms. Every stage runs with the check's own
   // settings; a --set value can switch one off.
   const double ran_ms = 0.005;
   bool every_stage_expected = options.timing_overrides.empty();
   double total_median = 0.0;

   std::printf("GPU ms at 1920x1080 RGB10A2, median (max) of %u frames%s%s:\n", measured_frames,
               options.timing_override_list.empty() ? "" : ", with", options.timing_override_list.c_str());

   for (size_t index = 0; index < samples.size(); index++) {
      std::vector<double> &values = samples[index];

      std::sort(values.begin(), values.end());

      double median = values[values.size() / 2];
      double largest = values.back();

      bool ran = median > ran_ms;

      total_median += median;
      std::printf("   %-26s %6.3f (%6.3f)%s\n", names[index], median, largest, ran ? "" : " not run");
      expect(ran || !every_stage_expected,
             std::string(names[index]) + " took no more GPU time than an empty command buffer");
   }

   std::printf("   %-26s %6.3f\n", "sum of medians", total_median);
}

// A saved parameter by its stable name and a finite value, as a config gives it.
bool parse_override(const std::string &assignment, Options *options) {
   size_t equals = assignment.find('=');

   if (equals == std::string::npos) {
      return false;
   }

   std::string name = assignment.substr(0, equals);
   std::string text = assignment.substr(equals + 1);
   char *end = nullptr;
   float value = std::strtof(text.c_str(), &end);
   bool parsed = !text.empty() && end != nullptr && *end == '\0' && std::isfinite(value);

   for (const ParamRow &row : kParamRows) {
      bool is_saved_row = row.flags == PS_PARAM_SAVED && name == row.name;

      if (is_saved_row && parsed) {
         options->timing_overrides.emplace_back(row.slot, value);
         options->timing_override_list += " " + assignment;

         return true;
      }
   }

   return false;
}

bool parse_options(int argc, char **argv, Options *options) {
   for (int index = 1; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (argument == "--width" && has_value) {
         options->width = static_cast<NSUInteger>(std::max(64, std::atoi(argv[++index])));
      } else if (argument == "--height" && has_value) {
         options->height = static_cast<NSUInteger>(std::max(64, std::atoi(argv[++index])));
      } else if (argument == "--sweep") {
         options->sweep = true;
      } else if (argument == "--history") {
         options->history = true;
      } else if (argument == "--timing") {
         options->timing = true;
      } else if (argument == "--set" && has_value && parse_override(argv[index + 1], options)) {
         index++;
      } else {
         std::fprintf(stderr, "usage: prismshade_effect_check [--width 320] [--height 180] [--sweep] [--history]\n"
                              "                               [--timing [--set savedParam=value]...]\n");

         return false;
      }
   }

   bool overrides_without_timing = !options->timing_overrides.empty() && !options->timing;

   if (overrides_without_timing) {
      std::fprintf(stderr, "--set applies to --timing only\n");

      return false;
   }

   return true;
}

}

// What a texture the CPU writes (LUTs, overlay images) is made with on this GPU, checked
// by writing a texel through the CPU and reading it back.
void check_cpu_written_storage(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   MTLStorageMode mode = ps_cpu_written_texture_storage(device);
   bool apple_family = ps_gpu_is_apple_family(device);

   expect(mode == (apple_family ? MTLStorageModeShared : MTLStorageModeManaged),
          "a CPU-written texture is not Shared on Apple GPUs and Managed on the others");

   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         width:2
                                                                                        height:2
                                                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = mode;

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];

   expect(texture != nil, "a texture in the CPU-written storage mode could not be made");

   if (texture == nil) {
      return;
   }

   const uint8_t written[16] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};
   uint8_t read[16] = {};

   [texture replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:written bytesPerRow:8];

   if (mode == MTLStorageModeManaged) {
      id<MTLCommandBuffer> commands = [queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];

      [blit synchronizeResource:texture];
      [blit endEncoding];
      [commands commit];
      [commands waitUntilCompleted];
   }

   [texture getBytes:read bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0];

   expect(std::memcmp(written, read, sizeof(written)) == 0, "the CPU-written texture did not read back what was written");
}

int main(int argc, char **argv) {
   @autoreleasepool {
      Options options;

      // Line buffered, so a run logged to a file keeps its progress if it stops.
      std::setvbuf(stdout, nullptr, _IOLBF, 0);

      if (!parse_options(argc, argv, &options)) {
         return 2;
      }

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::fprintf(stderr, "FAIL: no Metal device\n");

         return 1;
      }

      id<MTLCommandQueue> queue = [device newCommandQueue];

      check_cpu_written_storage(device, queue);

      const MTLPixelFormat formats[] = {MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRGBA16Float,
                                        MTLPixelFormatBGRA8Unorm};

      for (MTLPixelFormat format : formats) {
         PSRenderPipelineSet pipelines = {};

         ps_render_pipeline_set_reset(&pipelines);

         BOOL prepared = ps_render_pipeline_set_prepare(&pipelines, device, format);

         expect(prepared && !pipelines.build_failed,
                std::string(format_name(format)) + ": the shader pipelines did not build");

         if (!prepared) {
            continue;
         }

         float black_ev = 0.0f;
         float bright_ev = 0.0f;

         for (const Scene &scene : make_scenes(brightest_value(format))) {
            SceneOutcome outcome = check_scene(queue, &pipelines, format, options, scene);

            if (std::strcmp(scene.name, "black") == 0) {
               black_ev = outcome.ev;
            } else if (std::strcmp(scene.name, "brightest") == 0) {
               bright_ev = outcome.ev;
            }
         }

         expect(black_ev > bright_ev,
                std::string(format_name(format)) + ": auto exposure did not brighten black over the brightest scene");

         if (format == MTLPixelFormatRGB10A2Unorm) {
            check_typed_exposure_rails(queue, &pipelines, options);
            check_exposure_off(queue, &pipelines, options);
            check_resize(queue, &pipelines, options);
            check_unavailable_outputs(queue, &pipelines, options);
            check_ao_geometry(queue, &pipelines, options);
            check_ssr_reflection(queue, &pipelines, options);
            check_godray_occlusion(queue, &pipelines, options);
            check_flare_ghosts(queue, &pipelines, options);
            check_bloom_glow(queue, &pipelines, options);
            check_grade_amount(queue, &pipelines, options);
            check_static_scene_grade(queue, &pipelines, options);
         }

         if (format == MTLPixelFormatRGBA16Float) {
            check_dof_focus(queue, &pipelines, options);
            check_sharpen_detail(queue, &pipelines, options);
            check_deband_banding(queue, &pipelines, options);
         }

         if (options.timing && format == MTLPixelFormatRGB10A2Unorm) {
            check_timing(queue, &pipelines, options);
         }

         if (options.history && format == MTLPixelFormatRGBA16Float) {
            check_history(queue, &pipelines, options);
         }

         // The stepped scene and the one at Roblox-like distances: radii, fades
         // and thicknesses are in world units.
         for (const Scene &scene : {scene_named("stepped"), scene_named("distant")}) {
            if (options.sweep && format == MTLPixelFormatRGB10A2Unorm) {
               sweep_params(queue, &pipelines, options, scene);
            }

            if (options.sweep && format == MTLPixelFormatRGBA16Float) {
               sweep_finish_params(queue, &pipelines, options, scene);
               sweep_composite_params(queue, &pipelines, options, scene);
            }
         }
      }

      if (g_failures != 0) {
         std::fprintf(stderr, "%d effect check(s) failed\n", g_failures);

         return 1;
      }

      std::printf("OK: built-in effect outputs finite in every scene\n");

      return 0;
   }
}
