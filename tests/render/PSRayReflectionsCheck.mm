#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "PSFullscreenPass.h"
#include "PSParams.h"
#include "PSRayFrame.h"
#include "PSRayReflections.h"
#include "PSRenderPipelineSet.h"

// Ray traced reflections on the machine's own GPU, through the real kernels. A synthetic view
// has a floor and a pillar standing on it, the depth and color the game would have drawn for
// them, and the march's own metadata. The pillar's reflection in the floor is known from the
// geometry, so the traced result is compared with it: hybrid fills only the pixels the march
// could not resolve, full also replaces a march hit that lies behind the ray's, a world that is
// somewhere else than the depth says is not used, and a part the depth shows is not drawn is set
// aside and brought back.

namespace {

constexpr uint32_t kWidth = 64;
constexpr uint32_t kHeight = 48;
constexpr float kFovDegrees = 60.0f;
constexpr float kFloorY = -1.5f;
constexpr float kFloorReach = 100.0f;
constexpr float kPillarFront = 10.0f;
constexpr float kPillarHalfWidth = 1.0f;
constexpr float kPillarTop = 4.0f;
constexpr float kWallDepth = 3.0f;
constexpr float kFar = 1000.0f;
constexpr float kPi = 3.14159265358979f;

constexpr uint64_t kFloorKey = 1;
constexpr uint64_t kPillarKey = 2;
constexpr uint64_t kWallKey = 3;

constexpr float kStatusIneligible = 1.0f;
constexpr float kStatusUnresolved = 2.0f;
constexpr float kStatusResolved = 3.0f;

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message.c_str());
      g_failures++;
   }
}

struct Ray {
   float x;
   float y;
};

// The view-space direction through the center of a pixel, with a unit z, as the kernels build it.
Ray pixel_direction(uint32_t x, uint32_t y) {
   float tan_half = std::tan(kFovDegrees * 0.5f * kPi / 180.0f);
   float aspect = static_cast<float>(kWidth) / static_cast<float>(kHeight);
   float u = (static_cast<float>(x) + 0.5f) / static_cast<float>(kWidth);
   float v = (static_cast<float>(y) + 0.5f) / static_cast<float>(kHeight);
   Ray ray;

   ray.x = (u * 2.0f - 1.0f) * tan_half * aspect;
   ray.y = -(v * 2.0f - 1.0f) * tan_half;

   return ray;
}

enum Surface {
   SurfaceSky,
   SurfaceFloor,
   SurfacePillar,
};

struct Pixel {
   Surface surface;
   float depth;
};

Pixel scene_pixel(uint32_t x, uint32_t y) {
   Ray ray = pixel_direction(x, y);
   Pixel pixel = {SurfaceSky, kFar};

   if (ray.y < -1.0e-6f) {
      float distance = kFloorY / ray.y;
      bool reaches = distance > 0.0f && distance <= kFloorReach;

      if (reaches) {
         pixel.surface = SurfaceFloor;
         pixel.depth = distance;
      }
   }

   float front_x = ray.x * kPillarFront;
   float front_y = ray.y * kPillarFront;
   bool inside_pillar = std::fabs(front_x) <= kPillarHalfWidth && front_y >= kFloorY && front_y <= kPillarTop;

   if (inside_pillar && kPillarFront < pixel.depth) {
      pixel.surface = SurfacePillar;
      pixel.depth = kPillarFront;
   }

   return pixel;
}

// Floor pixels whose reflection lands well inside the pillar's front face, so what the ray found
// is known to be the pillar and not its edge.
bool reflects_pillar(uint32_t x, uint32_t y) {
   Pixel pixel = scene_pixel(x, y);

   if (pixel.surface != SurfaceFloor || pixel.depth < 3.0f || pixel.depth > 8.0f) {
      return false;
   }

   Ray ray = pixel_direction(x, y);
   float hit_x = ray.x * kPillarFront;
   float hit_y = kFloorY + (-ray.y) * (kPillarFront - pixel.depth);

   return std::fabs(hit_x) <= 0.6f && hit_y >= -0.8f && hit_y <= 3.5f;
}

bool resolved_column(uint32_t x) {
   return (x & 1u) == 0;
}

struct Pool {
   id<MTLBuffer> positions;
   id<MTLBuffer> indices;
};

constexpr uint32_t kFloorBaseVertex = 0;
constexpr uint32_t kCubeBaseVertex = 4;
constexpr uint32_t kWallBaseVertex = 12;
constexpr uint32_t kFloorIndexBytes = 0;
constexpr uint32_t kCubeIndexBytes = 12;
constexpr uint32_t kWallIndexBytes = 12 + 72;

Pool make_pool(id<MTLDevice> device) {
   float positions[16 * 3] = {
      -kFloorReach, 0, -kFloorReach, kFloorReach, 0, -kFloorReach, kFloorReach, 0, kFloorReach, -kFloorReach, 0, kFloorReach,
      0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      -4, -4, 0, 4, -4, 0, 4, 4, 0, -4, 4, 0,
   };

   for (uint32_t vertex = 0; vertex < 8; vertex++) {
      positions[(kCubeBaseVertex + vertex) * 3 + 0] = (vertex & 1) ? 1.0f : -1.0f;
      positions[(kCubeBaseVertex + vertex) * 3 + 1] = (vertex & 2) ? 1.0f : -1.0f;
      positions[(kCubeBaseVertex + vertex) * 3 + 2] = (vertex & 4) ? 1.0f : -1.0f;
   }

   uint16_t indices[6 + 36 + 6] = {0, 1, 2, 0, 2, 3};
   uint16_t cube[36] = {0, 1, 3, 0, 3, 2, 4, 5, 7, 4, 7, 6, 0, 1, 5, 0, 5, 4,
                        2, 3, 7, 2, 7, 6, 0, 2, 6, 0, 6, 4, 1, 3, 7, 1, 7, 5};
   uint16_t wall[6] = {0, 1, 2, 0, 2, 3};

   std::memcpy(indices + 6, cube, sizeof(cube));
   std::memcpy(indices + 6 + 36, wall, sizeof(wall));

   Pool pool;

   pool.positions = [device newBufferWithBytes:positions length:sizeof(positions) options:MTLResourceStorageModeShared];
   pool.indices = [device newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];

   return pool;
}

PSRayMesh mesh_of(const Pool &pool, uint32_t base_vertex, uint32_t index_bytes, uint32_t index_count) {
   PSRayMesh mesh = {};

   mesh.positions = pool.positions;
   mesh.indices = pool.indices;
   mesh.baseVertex = static_cast<int32_t>(base_vertex);
   mesh.indexOffset = index_bytes;
   mesh.indexCount = index_count;

   return mesh;
}

PSRayInstance instance_of(uint32_t mesh, float scale_y, float x, float y, float z, uint64_t key) {
   PSRayInstance instance = {};

   instance.mesh = mesh;

   float transform[12] = {1, 0, 0, x, 0, scale_y, 0, y, 0, 0, 1, z};

   std::memcpy(instance.objectToWorld, transform, sizeof(transform));
   instance.albedo[0] = 0.5f;
   instance.albedo[1] = 0.5f;
   instance.albedo[2] = 0.5f;
   instance.key = key;

   return instance;
}

struct FrameOptions {
   float floor_y = kFloorY;
   bool wall = false;
};

PSRayFrame make_frame(const Pool &pool, const FrameOptions &options) {
   PSRayFrame frame;

   frame.camera.valid = true;
   frame.camera.worldToView[0] = 1.0f;
   frame.camera.worldToView[5] = 1.0f;
   frame.camera.worldToView[10] = 1.0f;
   frame.camera.projectionX = 1.0f;
   frame.camera.projectionY = 1.0f;
   frame.camera.nearPlane = 0.1f;
   frame.camera.upInView[1] = 1.0f;

   frame.meshes.push_back(mesh_of(pool, kFloorBaseVertex, kFloorIndexBytes, 6));
   frame.meshes.push_back(mesh_of(pool, kCubeBaseVertex, kCubeIndexBytes, 36));
   frame.meshes.push_back(mesh_of(pool, kWallBaseVertex, kWallIndexBytes, 6));

   frame.instances.push_back(instance_of(0, 1.0f, 0, options.floor_y, 0, kFloorKey));
   frame.instances.push_back(instance_of(1, 2.75f, 0, 1.25f, 11, kPillarKey));

   if (options.wall) {
      frame.instances.push_back(instance_of(2, 1.0f, 0, 0, kWallDepth, kWallKey));
   }

   return frame;
}

id<MTLTexture> make_texture(id<MTLDevice> device, MTLPixelFormat format, MTLTextureUsage usage) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kWidth height:kHeight mipmapped:NO];

   descriptor.usage = usage;
   descriptor.storageMode = MTLStorageModeShared;

   return [device newTextureWithDescriptor:descriptor];
}

void write_half4(id<MTLTexture> texture, const std::vector<float> &values) {
   std::vector<__fp16> halves(values.size());

   for (size_t index = 0; index < values.size(); index++) {
      halves[index] = static_cast<__fp16>(values[index]);
   }

   [texture replaceRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
              mipmapLevel:0
                withBytes:halves.data()
              bytesPerRow:kWidth * 4 * sizeof(__fp16)];
}

std::vector<float> read_half4(id<MTLTexture> texture) {
   std::vector<__fp16> halves(kWidth * kHeight * 4);

   [texture getBytes:halves.data()
         bytesPerRow:kWidth * 4 * sizeof(__fp16)
          fromRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
         mipmapLevel:0];

   std::vector<float> values(halves.size());

   for (size_t index = 0; index < halves.size(); index++) {
      values[index] = static_cast<float>(halves[index]);
   }

   return values;
}

struct Inputs {
   id<MTLTexture> pack;
   id<MTLTexture> depth;
   id<MTLTexture> meta;
   id<MTLTexture> march;
};

struct InputOptions {
   float march_hit_depth = 30.0f;
   bool wall_in_depth = false;
};

constexpr float kMarchColor[3] = {0.0f, 0.0f, 1.0f};

// Oct-encoded (0, 1, 0), which is how the march stores an upward normal.
constexpr float kUpEncoded[2] = {0.5f, 1.0f};

Inputs make_inputs(id<MTLDevice> device, const InputOptions &options) {
   Inputs inputs;

   inputs.pack = make_texture(device, MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
   inputs.depth = make_texture(device, MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
   inputs.meta = make_texture(device, MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
   inputs.march = make_texture(device, MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);

   std::vector<float> pack(kWidth * kHeight * 4);
   std::vector<float> depth(kWidth * kHeight);
   std::vector<float> meta(kWidth * kHeight * 4);
   std::vector<float> march(kWidth * kHeight * 4);

   for (uint32_t y = 0; y < kHeight; y++) {
      for (uint32_t x = 0; x < kWidth; x++) {
         size_t index = y * kWidth + x;
         Pixel pixel = scene_pixel(x, y);
         float *color = &pack[index * 4];
         float *surface = &meta[index * 4];
         float *traced = &march[index * 4];

         color[0] = 0.5f;
         color[1] = 0.5f;
         color[2] = 0.5f;
         surface[0] = kUpEncoded[0];
         surface[1] = kUpEncoded[1];
         surface[2] = options.march_hit_depth;
         surface[3] = kStatusIneligible;
         depth[index] = pixel.depth;

         if (pixel.surface == SurfacePillar) {
            color[0] = 0.8f;
            color[1] = 0.2f;
            color[2] = 0.2f;
         } else if (pixel.surface == SurfaceSky) {
            color[0] = 0.2f;
            color[1] = 0.3f;
            color[2] = 0.6f;
         } else {
            surface[3] = resolved_column(x) ? kStatusResolved : kStatusUnresolved;

            if (resolved_column(x)) {
               traced[0] = kMarchColor[0];
               traced[1] = kMarchColor[1];
               traced[2] = kMarchColor[2];
               traced[3] = 1.0f;
            }
         }

         if (options.wall_in_depth) {
            depth[index] = std::fmin(depth[index], kWallDepth);
         }
      }
   }

   write_half4(inputs.pack, pack);
   write_half4(inputs.meta, meta);
   write_half4(inputs.march, march);
   [inputs.depth replaceRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
                   mipmapLevel:0
                     withBytes:depth.data()
                   bytesPerRow:kWidth * sizeof(float)];

   return inputs;
}

PSParams make_params(float mode, float ghost_filter) {
   PSParams params;

   ps_params_defaults(&params);
   params.aoFov = kFovDegrees;
   params.depthNear = 0.1f;
   params.depthFar = kFar;
   params.rtMode = mode;
   params.rtMaxDistance = 200.0f;
   params.rtLighting = 1.0f;
   params.rtSurfaces = 0.0f;
   params.rtResolution = 1.0f;
   params.rtVisibleTolerance = 0.04f;
   params.rtGhostFilter = ghost_filter;
   params.rtDebugView = 0.0f;

   return params;
}

struct Outcome {
   bool produced = false;
   bool reported = false;
   PSRayReflectionReport report = {};
   std::vector<float> radiance;
   std::vector<float> metadata;
};

struct Context {
   id<MTLDevice> device;
   id<MTLCommandQueue> queue;
   PSRenderPipelineSet pipelines;
};

// Traces one frame, merges the result into the march exactly as the renderer does, and waits for
// the trace's own report so the next call sees what this one learned.
Outcome run_trace(Context &context, PSRayReflections *reflections, const PSRayFrame &frame, const Inputs &inputs,
                  const PSParams &params, uint64_t frame_number) {
   Outcome outcome;
   id<MTLCommandBuffer> command_buffer = [context.queue commandBuffer];
   PSRayReflectionOutput traced =
      ps_ray_reflections_encode(reflections, command_buffer, frame, frame_number, inputs.pack, inputs.depth, inputs.meta, params);

   outcome.produced = traced.produced;

   id<MTLTexture> radiance = make_texture(context.device, MTLPixelFormatRGBA16Float,
                                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
   id<MTLTexture> metadata = make_texture(context.device, MTLPixelFormatRGBA16Float,
                                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);

   if (traced.produced) {
      id<MTLTexture> sources[4] = {inputs.march, inputs.meta, traced.color, traced.hitDepth};

      ps_fullscreen_encode_mrt_list(command_buffer, context.pipelines.rt_fill, radiance, metadata, sources, 4, &params);
   }

   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   if (command_buffer.status != MTLCommandBufferStatusCompleted) {
      std::fprintf(stderr, "the command buffer failed: %s\n", command_buffer.error.localizedDescription.UTF8String);
      g_failures++;

      return outcome;
   }

   if (traced.produced) {
      outcome.radiance = read_half4(radiance);
      outcome.metadata = read_half4(metadata);

      for (int attempt = 0; attempt < 2500 && !outcome.reported; attempt++) {
         PSRayReflectionReport report = {};

         if (ps_ray_reflections_last_report(reflections, &report) && report.frameNumber == frame_number) {
            outcome.report = report;
            outcome.reported = true;
         } else {
            [NSThread sleepForTimeInterval:0.002];
         }
      }
   }

   return outcome;
}

struct Fractions {
   size_t counted = 0;
   size_t red = 0;
   size_t blue = 0;
   size_t black = 0;
   size_t near_hit_depth = 0;
};

bool is_red(const float *pixel) {
   return pixel[0] > 0.6f && pixel[1] < 0.35f && pixel[2] < 0.35f;
}

bool is_blue(const float *pixel) {
   return pixel[2] > 0.9f && pixel[0] < 0.1f && pixel[1] < 0.1f;
}

bool is_black(const float *pixel) {
   return pixel[0] < 0.05f && pixel[1] < 0.05f && pixel[2] < 0.05f;
}

// Counts how the pillar-reflecting pixels of one column parity came out.
Fractions classify(const Outcome &outcome, bool resolved_parity) {
   Fractions fractions;

   for (uint32_t y = 0; y < kHeight; y++) {
      for (uint32_t x = 0; x < kWidth; x++) {
         if (!reflects_pillar(x, y) || resolved_column(x) != resolved_parity) {
            continue;
         }

         size_t index = y * kWidth + x;
         const float *pixel = &outcome.radiance[index * 4];

         fractions.counted++;
         fractions.red += is_red(pixel) ? 1 : 0;
         fractions.blue += is_blue(pixel) ? 1 : 0;
         fractions.black += is_black(pixel) ? 1 : 0;
         fractions.near_hit_depth += std::fabs(outcome.metadata[index * 4 + 2] - kPillarFront) < 0.5f ? 1 : 0;
      }
   }

   return fractions;
}

bool mostly(size_t part, size_t whole, double share) {
   return whole > 0 && static_cast<double>(part) >= static_cast<double>(whole) * share;
}

PSRayReflections *make_reflections(Context &context) {
   PSRayReflections *reflections = ps_ray_reflections_create(context.device, context.pipelines.library);

   expect(reflections != nullptr, "the ray traced reflections module was not created");

   return reflections;
}

void check_hybrid_fills_only_unresolved(Context &context, const Pool &pool) {
   PSRayReflections *reflections = make_reflections(context);

   if (reflections == nullptr) {
      return;
   }

   Inputs inputs = make_inputs(context.device, InputOptions());
   Outcome outcome = run_trace(context, reflections, make_frame(pool, FrameOptions()), inputs, make_params(1.0f, 1.0f), 1);

   expect(outcome.produced && outcome.reported, "hybrid: no trace was produced and reported");

   if (outcome.reported) {
      const PSRayReflectionReport &report = outcome.report;

      expect(!report.gated, "hybrid: a world that matches the depth was held back");
      expect(report.checked >= 24, "hybrid: the validation grid checked too few cells");
      expect(mostly(report.agreeing, report.checked, 0.85), "hybrid: the traced world does not agree with the depth");
      expect(report.eligible > 0 && report.hits > 0, "hybrid: no pixel was traced");
      expect(report.lightScale >= 0.04f && report.lightScale <= 1.6f, "hybrid: the light scale left its range");
   }

   Fractions unresolved = classify(outcome, false);
   Fractions resolved = classify(outcome, true);

   expect(unresolved.counted >= 20, "hybrid: the scene has too few unresolved reflecting pixels to judge");
   expect(mostly(unresolved.red, unresolved.counted, 0.9),
          "hybrid: a pixel the march could not resolve did not receive the pillar's reflection");
   expect(mostly(unresolved.near_hit_depth, unresolved.counted, 0.9),
          "hybrid: the hit depth handed on is not the pillar's depth");
   expect(mostly(resolved.blue, resolved.counted, 0.95),
          "hybrid: a pixel the march resolved was changed by the ray");

   ps_ray_reflections_destroy(reflections);
}

void check_full_replaces_farther_march_hits(Context &context, const Pool &pool) {
   PSRayReflections *reflections = make_reflections(context);

   if (reflections == nullptr) {
      return;
   }

   InputOptions far_march;
   InputOptions near_march;

   far_march.march_hit_depth = 30.0f;
   near_march.march_hit_depth = 5.0f;

   Outcome farther = run_trace(context, reflections, make_frame(pool, FrameOptions()),
                               make_inputs(context.device, far_march), make_params(2.0f, 1.0f), 1);
   Outcome nearer = run_trace(context, reflections, make_frame(pool, FrameOptions()),
                              make_inputs(context.device, near_march), make_params(2.0f, 1.0f), 2);

   Fractions replaced = classify(farther, true);
   Fractions kept = classify(nearer, true);

   expect(replaced.counted >= 20, "full: the scene has too few resolved reflecting pixels to judge");
   expect(mostly(replaced.red, replaced.counted, 0.9),
          "full: a march hit behind the ray's was not replaced by the ray");
   expect(mostly(replaced.near_hit_depth, replaced.counted, 0.9),
          "full: the replaced pixels do not carry the ray's hit depth");
   expect(mostly(kept.blue, kept.counted, 0.95),
          "full: a march hit in front of the ray's was replaced by the ray");

   ps_ray_reflections_destroy(reflections);
}

void check_displaced_world_is_not_used(Context &context, const Pool &pool) {
   PSRayReflections *reflections = make_reflections(context);

   if (reflections == nullptr) {
      return;
   }

   FrameOptions displaced;

   displaced.floor_y = kFloorY - 1.5f;

   Outcome outcome = run_trace(context, reflections, make_frame(pool, displaced), make_inputs(context.device, InputOptions()),
                               make_params(1.0f, 1.0f), 1);

   expect(outcome.produced && outcome.reported, "displaced: no trace was produced and reported");

   if (outcome.reported) {
      expect(outcome.report.gated, "displaced: a world 1.5 units off the depth was not held back");
      expect(!mostly(outcome.report.agreeing, outcome.report.checked, 0.4),
             "displaced: the validation reports agreement for a displaced world");
   }

   Fractions unresolved = classify(outcome, false);
   Fractions resolved = classify(outcome, true);

   expect(mostly(unresolved.black, unresolved.counted, 0.99), "displaced: a displaced world still produced reflections");
   expect(mostly(resolved.blue, resolved.counted, 0.99), "displaced: a displaced world changed the march's pixels");

   ps_ray_reflections_destroy(reflections);
}

void check_ghost_round_trip(Context &context, const Pool &pool) {
   PSRayReflections *reflections = make_reflections(context);

   if (reflections == nullptr) {
      return;
   }

   FrameOptions with_wall;

   with_wall.wall = true;

   PSRayFrame frame = make_frame(pool, with_wall);
   InputOptions hidden;
   InputOptions shown;

   shown.wall_in_depth = true;

   Inputs hidden_inputs = make_inputs(context.device, hidden);
   Inputs shown_inputs = make_inputs(context.device, shown);

   // The wall fills the view in the traced world and is not in the depth: it is in front of
   // everything the game drew, so it cannot be a drawn part, and it is set aside.
   Outcome first = run_trace(context, reflections, frame, hidden_inputs, make_params(1.0f, 1.0f), 1);

   expect(first.reported, "ghost: the first trace was not reported");

   if (first.reported) {
      expect(first.report.gated, "ghost: a wall the depth does not show did not close the gate");
      expect(mostly(first.report.nearer, first.report.checked, 0.8), "ghost: the wall was not counted as in front of the depth");
      expect(first.report.ghosts == 1, "ghost: the wall was not set aside");
   }

   // The next frame passes through it, agrees with the depth again and reflects the pillar.
   Outcome second = run_trace(context, reflections, frame, hidden_inputs, make_params(1.0f, 1.0f), 2);

   expect(second.reported, "ghost: the second trace was not reported");

   if (second.reported) {
      expect(!second.report.gated, "ghost: the gate stayed closed after the wall was set aside");
      expect(mostly(second.report.agreeing, second.report.checked, 0.85), "ghost: the world does not agree once the wall is set aside");
      expect(second.report.ghosts == 1, "ghost: the wall was brought back while the depth still hides it");
   }

   Fractions passed = classify(second, false);

   expect(mostly(passed.red, passed.counted, 0.9), "ghost: the reflection did not appear once the wall was set aside");

   // The game draws the wall now. The ray still passes through it for this frame, the validation
   // sees that the wall is where the depth says, and the wall is shown again.
   Outcome third = run_trace(context, reflections, frame, shown_inputs, make_params(1.0f, 1.0f), 3);

   expect(third.reported, "ghost: the third trace was not reported");

   if (third.reported) {
      expect(third.report.ghosts == 0, "ghost: the wall was not shown again when the depth drew it");

      if (third.report.ghosts != 0) {
         const PSRayReflectionReport &report = third.report;

         std::fprintf(stderr, "  third trace: agree=%u/%u nearer=%u farther=%u none=%u ghosts=%u gated=%d\n", report.agreeing,
                      report.checked, report.nearer, report.farther, report.none, report.ghosts, report.gated ? 1 : 0);
      }
   }

   Outcome fourth = run_trace(context, reflections, frame, shown_inputs, make_params(1.0f, 1.0f), 4);

   expect(fourth.reported, "ghost: the fourth trace was not reported");

   if (fourth.reported) {
      expect(!fourth.report.gated, "ghost: a wall that is drawn and in the world closed the gate");
      expect(mostly(fourth.report.agreeing, fourth.report.checked, 0.85), "ghost: the shown wall does not agree with the depth");
   }

   ps_ray_reflections_destroy(reflections);
}

void check_contradiction_drops_memory(Context &context, const Pool &pool) {
   PSRayReflections *reflections = make_reflections(context);

   if (reflections == nullptr) {
      return;
   }

   FrameOptions with_wall;

   with_wall.wall = true;

   PSRayFrame frame = make_frame(pool, with_wall);
   Inputs inputs = make_inputs(context.device, InputOptions());
   bool flushed = false;

   // With nothing allowed to be set aside, a wall the depth does not show keeps contradicting it.
   for (uint64_t frame_number = 1; frame_number <= 9 && !flushed; frame_number++) {
      Outcome outcome = run_trace(context, reflections, frame, inputs, make_params(1.0f, 0.0f), frame_number);

      expect(outcome.reported, "memory: a trace was not reported");

      if (outcome.reported) {
         expect(outcome.report.ghosts == 0, "memory: a part was set aside with the filter off");
      }

      flushed = ps_ray_reflections_take_memory_flush(reflections);
   }

   expect(flushed, "memory: a world that kept contradicting the depth did not ask for the remembered parts to be dropped");
   expect(!ps_ray_reflections_take_memory_flush(reflections), "memory: the request was not cleared once taken");
   expect(!ps_ray_reflections_failed(reflections), "memory: a contradiction turned the feature off");

   ps_ray_reflections_destroy(reflections);
}

void check_nothing_to_trace(Context &context) {
   PSRayReflections *reflections = make_reflections(context);

   if (reflections == nullptr) {
      return;
   }

   PSRayFrame empty;

   empty.camera.valid = true;
   empty.camera.worldToView[0] = 1.0f;
   empty.camera.worldToView[5] = 1.0f;
   empty.camera.worldToView[10] = 1.0f;
   empty.camera.upInView[1] = 1.0f;

   Outcome outcome = run_trace(context, reflections, empty, make_inputs(context.device, InputOptions()),
                               make_params(1.0f, 1.0f), 1);

   expect(!outcome.produced, "empty: a frame with no geometry produced reflections");

   ps_ray_reflections_destroy(reflections);
}

}

int main() {
   @autoreleasepool {
      std::setvbuf(stdout, nullptr, _IOLBF, 0);

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::fprintf(stderr, "FAIL: no Metal device\n");

         return 1;
      }

      if (!device.supportsRaytracing) {
         std::printf("SKIP: this device cannot trace rays\n");

         return 0;
      }

      Context context;

      context.device = device;
      context.queue = [device newCommandQueue];
      context.pipelines = {};

      ps_render_pipeline_set_reset(&context.pipelines);

      BOOL prepared = ps_render_pipeline_set_prepare(&context.pipelines, device, MTLPixelFormatRGBA16Float);

      expect(prepared && !context.pipelines.build_failed && context.pipelines.rt_fill != nil && context.pipelines.library != nil,
             "the shader pipelines did not build");

      if (prepared) {
         Pool pool = make_pool(device);

         check_hybrid_fills_only_unresolved(context, pool);
         check_full_replaces_farther_march_hits(context, pool);
         check_displaced_world_is_not_used(context, pool);
         check_ghost_round_trip(context, pool);
         check_contradiction_drops_memory(context, pool);
         check_nothing_to_trace(context);
      }

      if (g_failures != 0) {
         std::fprintf(stderr, "%d ray traced reflection check(s) failed\n", g_failures);

         return 1;
      }

      std::printf("OK: ray traced reflections fill, gate, set aside and bring back parts as expected\n");

      return 0;
   }
}
