#include "PSSteady.h"

#include <algorithm>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <vector>

namespace {

// Last frame's smoothed contribution weighs this much where it survives the checks.
constexpr float kHistoryWeight = 0.8f;

// Dark channels still carry a contribution: it is taken relative to their value plus this.
constexpr float kDemodulationFloor = 0.05f;

// A neighbour whose distance is off the centre's surface by this fraction counts e^-1.
constexpr float kDepthTolerance = 0.02f;

// A neighbour whose colour before the effects is this far from the centre's counts e^-1. The
// effects' noise is not in that image, so an even surface is smoothed fully while a colour
// edge, where a contribution taken per channel can be large, is not smoothed across.
constexpr float kColorTolerance = 0.25f;

const char *kSteadySource = R"(
#include <metal_stdlib>
using namespace metal;

struct SteadyConstants {
   float4 current_rows[3];
   float4 previous_rows[3];
   float2 current_projection;
   float2 previous_projection;
   float current_near;
   float previous_near;
   uint temporal;
   float history_weight;
   uint2 size;
   float demodulation_floor;
   float depth_tolerance;
   float color_tolerance;
   uint reach;
   float pad[2];
};

// Farther than any surface; marks the sky in the history's distance channel.
constant float kSkyDistance = 60000.0f;

float depth_at(texture2d<float, access::read> depth, int2 pixel, int2 size) {
   uint2 depth_size = uint2(depth.get_width(), depth.get_height());
   float2 scale = float2(depth_size) / float2(size);
   uint2 position = min(uint2((float2(pixel) + 0.5f) * scale), depth_size - 1);

   return depth.read(position).r;
}

// Distance up to the near plane's scale, which the weights divide out; 0 for the sky.
float relative_distance(float value) {
   return value > 0.0f ? 1.0f / value : 0.0f;
}

// Taken per channel relative to the colour underneath, so a darkening is the same fraction on
// every surface and averaging it never carries one surface's colour onto the next.
float3 contribution(float4 before, float4 after, float demodulation_floor) {
   return (after.rgb - before.rgb) / (before.rgb + demodulation_floor);
}

// The change in distance per pixel along one axis, from the side whose change is smaller, so
// a depth edge on one side does not tilt the surface.
float surface_slope(float left, float centre, float right) {
   bool has_left = left > 0.0f;
   bool has_right = right > 0.0f;
   float from_left = centre - left;
   float from_right = right - centre;

   if (has_left && has_right) {
      return abs(from_left) < abs(from_right) ? from_left : from_right;
   }

   return has_left ? from_left : has_right ? from_right : 0.0f;
}

// A box as wide as the effect's noise pattern with half weights at its ends, so a pattern
// repeating every 2 * reach pixels averages out exactly, times how well the neighbour's distance
// fits the centre's surface.
float neighbour_weight(int offset, int reach, float centre, float slope, float neighbour, float tolerance) {
   float box = abs(offset) == reach ? 0.5f : 1.0f;
   bool centre_is_sky = !(centre > 0.0f);
   bool neighbour_is_sky = !(neighbour > 0.0f);

   if (centre_is_sky || neighbour_is_sky) {
      return centre_is_sky == neighbour_is_sky ? box : 0.0f;
   }

   float predicted = centre + slope * float(offset);
   float error = abs(neighbour - predicted) / (centre * tolerance);

   return box * exp(-error * error);
}

float colour_weight(float4 centre, float4 neighbour, float tolerance) {
   float error = length(neighbour.rgb - centre.rgb) / tolerance;

   return exp(-error * error);
}

kernel void ps_steady_across(texture2d<float, access::read> before [[texture(0)]],
                             texture2d<float, access::read> after [[texture(1)]],
                             texture2d<float, access::read> depth [[texture(2)]],
                             texture2d<float, access::write> across [[texture(3)]],
                             constant SteadyConstants &constants [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
   int2 size = int2(constants.size);
   int2 centre = int2(gid);

   if (any(centre >= size)) {
      return;
   }

   float centre_distance = relative_distance(depth_at(depth, centre, size));
   float left = relative_distance(depth_at(depth, int2(max(centre.x - 1, 0), centre.y), size));
   float right = relative_distance(depth_at(depth, int2(min(centre.x + 1, size.x - 1), centre.y), size));
   float slope = surface_slope(left, centre_distance, right);
   float4 centre_colour = before.read(gid);
   float3 sum = float3(0.0f);
   float total = 0.0f;
   int reach = int(constants.reach);

   for (int offset = -reach; offset <= reach; offset++) {
      int2 pixel = int2(clamp(centre.x + offset, 0, size.x - 1), centre.y);
      float distance = relative_distance(depth_at(depth, pixel, size));
      float4 original = before.read(uint2(pixel));
      float weight = neighbour_weight(offset, reach, centre_distance, slope, distance, constants.depth_tolerance)
         * colour_weight(centre_colour, original, constants.color_tolerance);

      sum += weight * contribution(original, after.read(uint2(pixel)), constants.demodulation_floor);
      total += weight;
   }

   // The centre's distance goes along, so the pass down reads it here instead of from depth;
   // held below half precision's largest value, where the farthest surfaces count as one.
   across.write(float4(sum / max(total, 1e-6f), min(centre_distance, kSkyDistance)), gid);
}

kernel void ps_steady_down(texture2d<float, access::read> across [[texture(0)]],
                           texture2d<float, access::write> steadied [[texture(2)]],
                           texture2d<float, access::read> before [[texture(3)]],
                           constant SteadyConstants &constants [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
   int2 size = int2(constants.size);
   int2 centre = int2(gid);

   if (any(centre >= size)) {
      return;
   }

   float centre_distance = across.read(gid).a;
   float above = across.read(uint2(centre.x, max(centre.y - 1, 0))).a;
   float below = across.read(uint2(centre.x, min(centre.y + 1, size.y - 1))).a;
   float slope = surface_slope(above, centre_distance, below);
   float4 centre_colour = before.read(gid);
   float3 sum = float3(0.0f);
   float total = 0.0f;
   int reach = int(constants.reach);

   for (int offset = -reach; offset <= reach; offset++) {
      int2 pixel = int2(centre.x, clamp(centre.y + offset, 0, size.y - 1));
      float4 neighbour = across.read(uint2(pixel));
      float weight = neighbour_weight(offset, reach, centre_distance, slope, neighbour.a, constants.depth_tolerance)
         * colour_weight(centre_colour, before.read(uint2(pixel)), constants.color_tolerance);

      sum += weight * neighbour.rgb;
      total += weight;
   }

   steadied.write(float4(sum / max(total, 1e-6f), 0.0f), gid);
}

// Blends with last frame's result where it can be found again: reprojected through both
// cameras, at the distance expected there, and inside what the neighbourhood holds now.
kernel void ps_steady_over_time(texture2d<float, access::read> steadied [[texture(0)]],
                                texture2d<float, access::read> depth [[texture(1)]],
                                texture2d<float, access::sample> history [[texture(2)]],
                                texture2d<float, access::write> next [[texture(3)]],
                                constant SteadyConstants &constants [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
   int2 size = int2(constants.size);
   int2 centre = int2(gid);

   if (any(centre >= size)) {
      return;
   }

   float3 current = steadied.read(gid).rgb;
   float value = depth_at(depth, centre, size);
   bool is_sky = !(value > 0.0f);
   float view_distance = is_sky ? kSkyDistance : min(constants.current_near / value, kSkyDistance * 0.99f);
   float3 result = current;

   if (constants.temporal != 0) {
      float2 uv = (float2(gid) + 0.5f) / float2(size);
      float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
      float3 ray = float3(ndc / constants.current_projection, 1.0f);
      float3x3 view_to_world = float3x3(constants.current_rows[0].xyz, constants.current_rows[1].xyz,
                                        constants.current_rows[2].xyz);
      float3 current_translation = float3(constants.current_rows[0].w, constants.current_rows[1].w,
                                          constants.current_rows[2].w);
      float3x3 world_to_previous = transpose(float3x3(constants.previous_rows[0].xyz,
                                                      constants.previous_rows[1].xyz,
                                                      constants.previous_rows[2].xyz));
      float3 previous_translation = float3(constants.previous_rows[0].w, constants.previous_rows[1].w,
                                           constants.previous_rows[2].w);
      float3 previous_view;

      if (is_sky) {
         previous_view = world_to_previous * (view_to_world * ray);
      } else {
         float3 view = ray * view_distance;
         float3 world = view_to_world * (view - current_translation);
         previous_view = world_to_previous * world + previous_translation;
      }

      float2 previous_ndc = previous_view.xy * constants.previous_projection / max(previous_view.z, 1e-4f);
      float2 previous_uv = float2(previous_ndc.x * 0.5f + 0.5f, 0.5f - previous_ndc.y * 0.5f);
      bool in_front = previous_view.z > 1e-4f;
      bool on_screen = all(previous_uv >= 0.0f) && all(previous_uv <= 1.0f);

      if (in_front && on_screen) {
         constexpr sampler bilinear(filter::linear, address::clamp_to_edge, coord::normalized);
         float4 earlier = history.sample(bilinear, previous_uv);
         float expected = is_sky ? kSkyDistance : previous_view.z;
         bool same_surface = is_sky ? earlier.a >= kSkyDistance * 0.99f
                                    : abs(earlier.a - expected) <= expected * 0.05f;

         if (same_surface) {
            float3 low = current;
            float3 high = current;

            for (int y = -1; y <= 1; y++) {
               for (int x = -1; x <= 1; x++) {
                  int2 pixel = clamp(centre + int2(x, y), int2(0), size - 1);
                  float3 neighbour = steadied.read(uint2(pixel)).rgb;

                  low = min(low, neighbour);
                  high = max(high, neighbour);
               }
            }

            float3 margin = (high - low) * 0.25f + 0.01f;
            float3 kept = clamp(earlier.rgb, low - margin, high + margin);

            result = mix(current, kept, constants.history_weight);
         }
      }
   }

   next.write(float4(result, view_distance), gid);
}

struct SteadyVertex {
   float4 position [[position]];
};

vertex SteadyVertex ps_steady_vertex(uint id [[vertex_id]]) {
   float2 corner = float2(float((id << 1) & 2), float(id & 2));
   SteadyVertex out;

   out.position = float4(corner * 2.0f - 1.0f, 0.0f, 1.0f);

   return out;
}

fragment float4 ps_steady_apply(SteadyVertex in [[stage_in]],
                                texture2d<float, access::read> before [[texture(0)]],
                                texture2d<float, access::read> smoothed [[texture(1)]],
                                constant SteadyConstants &constants [[buffer(0)]]) {
   uint2 pixel = uint2(in.position.xy);
   float4 original = before.read(pixel);
   float3 added = smoothed.read(pixel).rgb * (original.rgb + constants.demodulation_floor);

   return float4(original.rgb + added, original.a);
}
)";

struct SteadyConstants {
   float current_rows[12];
   float previous_rows[12];
   float current_projection[2];
   float previous_projection[2];
   float current_near;
   float previous_near;
   uint32_t temporal;
   float history_weight;
   uint32_t size[2];
   float demodulation_floor;
   float depth_tolerance;
   float color_tolerance;
   uint32_t reach;
   float pad[2];
};

static_assert(sizeof(SteadyConstants) == 160, "matches the kernels' constant layout");

// Built in the background and read on the frame's thread, so held apart from PSSteady and kept
// alive by the build's completion handlers.
struct Pipelines {
   std::mutex mutex;
   bool library_done = false;
   std::string problem;
   id<MTLComputePipelineState> across = nil;
   id<MTLComputePipelineState> down = nil;
   id<MTLComputePipelineState> over_time = nil;
   id<MTLFunction> vertex = nil;
   id<MTLFunction> fragment = nil;
   std::map<MTLPixelFormat, id<MTLRenderPipelineState>> apply;
   std::set<MTLPixelFormat> apply_requested;
};

struct Run {
   uint64_t key = 0;
   id<MTLTexture> before = nil;
   id<MTLTexture> history[2] = {nil, nil};
   int newest = 0;
   bool has_history = false;
   PSFrameCamera previous_camera = {};
};

id<MTLTexture> make_private(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height,
                            MTLTextureUsage usage) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                         width:width
                                                                                        height:height
                                                                                     mipmapped:NO];
   descriptor.usage = usage;
   descriptor.storageMode = MTLStorageModePrivate;

   return [device newTextureWithDescriptor:descriptor];
}

bool fits(id<MTLTexture> texture, id<MTLTexture> like, MTLPixelFormat format) {
   return texture != nil && texture.width == like.width && texture.height == like.height
      && texture.pixelFormat == format;
}

void dispatch_over(id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> pipeline, NSUInteger width,
                   NSUInteger height) {
   NSUInteger group_width = pipeline.threadExecutionWidth;
   NSUInteger group_height = std::max<NSUInteger>(1, pipeline.maxTotalThreadsPerThreadgroup / group_width);
   MTLSize threads = MTLSizeMake(group_width, group_height, 1);
   MTLSize groups = MTLSizeMake((width + group_width - 1) / group_width, (height + group_height - 1) / group_height, 1);

   [encoder setComputePipelineState:pipeline];
   [encoder dispatchThreadgroups:groups threadsPerThreadgroup:threads];
}

}  // namespace

struct PSSteady {
   id<MTLDevice> device = nil;
   std::shared_ptr<Pipelines> pipelines;
   id<MTLTexture> across = nil;
   id<MTLTexture> steadied = nil;
   std::vector<Run> runs;
};

const char *ps_steady_verdict_text(PSSteadyVerdict verdict) {
   switch (verdict) {
      case PSSteadyVerdict::skipped: return "not smoothed";
      case PSSteadyVerdict::spatial: return "smoothed in the image";
      case PSSteadyVerdict::over_time: return "smoothed in the image and over time";
   }

   return "unknown";
}

PSSteady *ps_steady_create(id<MTLDevice> device) {
   if (device == nil) {
      return nullptr;
   }

   PSSteady *steady = new PSSteady();
   std::shared_ptr<Pipelines> pipelines = std::make_shared<Pipelines>();

   steady->device = device;
   steady->pipelines = pipelines;

   [device newLibraryWithSource:@(kSteadySource)
                        options:nil
              completionHandler:^(id<MTLLibrary> library, NSError *error) {
                 NSError *pipeline_error = error;
                 auto build = [&](NSString *name) -> id<MTLComputePipelineState> {
                    id<MTLFunction> function = [library newFunctionWithName:name];

                    return function != nil ? [device newComputePipelineStateWithFunction:function error:&pipeline_error]
                                           : nil;
                 };
                 id<MTLComputePipelineState> across = library != nil ? build(@"ps_steady_across") : nil;
                 id<MTLComputePipelineState> down = library != nil ? build(@"ps_steady_down") : nil;
                 id<MTLComputePipelineState> over_time = library != nil ? build(@"ps_steady_over_time") : nil;
                 id<MTLFunction> vertex = [library newFunctionWithName:@"ps_steady_vertex"];
                 id<MTLFunction> fragment = [library newFunctionWithName:@"ps_steady_apply"];
                 bool complete = across != nil && down != nil && over_time != nil && vertex != nil && fragment != nil;

                 std::lock_guard<std::mutex> lock(pipelines->mutex);

                 pipelines->library_done = true;

                 if (!complete) {
                    pipelines->problem = std::string("the smoothing kernels did not build: ")
                       + (pipeline_error != nil ? pipeline_error.localizedDescription.UTF8String : "unknown error");

                    return;
                 }

                 pipelines->across = across;
                 pipelines->down = down;
                 pipelines->over_time = over_time;
                 pipelines->vertex = vertex;
                 pipelines->fragment = fragment;
              }];

   return steady;
}

void ps_steady_destroy(PSSteady *steady) {
   delete steady;
}

bool ps_steady_ready(PSSteady *steady, MTLPixelFormat format) {
   if (steady == nullptr) {
      return false;
   }

   std::shared_ptr<Pipelines> pipelines = steady->pipelines;
   std::lock_guard<std::mutex> lock(pipelines->mutex);

   if (pipelines->apply.count(format) != 0) {
      return true;
   }

   bool can_request = pipelines->fragment != nil && pipelines->apply_requested.count(format) == 0;

   if (!can_request) {
      return false;
   }

   pipelines->apply_requested.insert(format);

   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
   descriptor.vertexFunction = pipelines->vertex;
   descriptor.fragmentFunction = pipelines->fragment;
   descriptor.colorAttachments[0].pixelFormat = format;
   // The effects' alpha stays as they left it.
   descriptor.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;

   [steady->device newRenderPipelineStateWithDescriptor:descriptor
                                      completionHandler:^(id<MTLRenderPipelineState> pipeline, NSError *error) {
                                         std::lock_guard<std::mutex> done(pipelines->mutex);

                                         if (pipeline != nil) {
                                            pipelines->apply[format] = pipeline;
                                         } else {
                                            pipelines->problem = std::string("the smoothing pass did not build: ")
                                               + (error != nil ? error.localizedDescription.UTF8String
                                                               : "unknown error");
                                         }
                                      }];

   return false;
}

std::string ps_steady_problem(PSSteady *steady) {
   if (steady == nullptr) {
      return "no Metal device";
   }

   std::lock_guard<std::mutex> lock(steady->pipelines->mutex);

   return steady->pipelines->problem;
}

bool ps_steady_begin(PSSteady *steady, id<MTLCommandBuffer> command_buffer, id<MTLTexture> scene, uint32_t group,
                     uint64_t group_key) {
   if (steady == nullptr || command_buffer == nil || scene == nil || !ps_steady_ready(steady, scene.pixelFormat)) {
      return false;
   }

   if (steady->runs.size() <= group) {
      steady->runs.resize(group + 1);
   }

   Run &run = steady->runs[group];

   if (run.key != group_key) {
      run.key = group_key;
      run.has_history = false;
   }

   if (!fits(run.before, scene, scene.pixelFormat)) {
      run.before = make_private(steady->device, scene.pixelFormat, scene.width, scene.height, MTLTextureUsageShaderRead);
   }

   if (run.before == nil) {
      return false;
   }

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:scene toTexture:run.before];
   [blit endEncoding];

   return true;
}

PSSteadyVerdict ps_steady_finish(PSSteady *steady, id<MTLCommandBuffer> command_buffer, id<MTLTexture> scene,
                                 id<MTLTexture> depth, const PSFrameCamera &camera, uint32_t group,
                                 uint32_t pattern_pixels) {
   bool has_run = steady != nullptr && group < steady->runs.size() && steady->runs[group].before != nil;

   if (!has_run || command_buffer == nil || scene == nil || depth == nil) {
      return PSSteadyVerdict::skipped;
   }

   Pipelines &pipelines = *steady->pipelines;
   id<MTLComputePipelineState> across_pipeline = nil;
   id<MTLComputePipelineState> down_pipeline = nil;
   id<MTLComputePipelineState> over_time_pipeline = nil;
   id<MTLRenderPipelineState> apply_pipeline = nil;

   {
      std::lock_guard<std::mutex> lock(pipelines.mutex);
      auto found = pipelines.apply.find(scene.pixelFormat);

      across_pipeline = pipelines.across;
      down_pipeline = pipelines.down;
      over_time_pipeline = pipelines.over_time;
      apply_pipeline = found != pipelines.apply.end() ? found->second : nil;
   }

   if (apply_pipeline == nil) {
      return PSSteadyVerdict::skipped;
   }

   Run &run = steady->runs[group];
   MTLTextureUsage scratch_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

   if (!fits(steady->across, scene, MTLPixelFormatRGBA16Float)) {
      steady->across = make_private(steady->device, MTLPixelFormatRGBA16Float, scene.width, scene.height, scratch_usage);
      steady->steadied = make_private(steady->device, MTLPixelFormatRGBA16Float, scene.width, scene.height,
                                      scratch_usage);
   }

   for (int index = 0; index < 2; index++) {
      if (!fits(run.history[index], scene, MTLPixelFormatRGBA16Float)) {
         run.history[index] = make_private(steady->device, MTLPixelFormatRGBA16Float, scene.width, scene.height,
                                           scratch_usage);
         run.has_history = false;
      }
   }

   bool has_textures = steady->across != nil && steady->steadied != nil && run.history[0] != nil
      && run.history[1] != nil && run.before.width == scene.width && run.before.height == scene.height;

   if (!has_textures) {
      return PSSteadyVerdict::skipped;
   }

   bool temporal = run.has_history && camera.valid && run.previous_camera.valid && camera.nearPlane > 0.0f;
   SteadyConstants constants = {};

   std::copy(camera.worldToView, camera.worldToView + 12, constants.current_rows);
   std::copy(run.previous_camera.worldToView, run.previous_camera.worldToView + 12, constants.previous_rows);
   constants.current_projection[0] = camera.projectionX;
   constants.current_projection[1] = camera.projectionY;
   constants.previous_projection[0] = run.previous_camera.projectionX;
   constants.previous_projection[1] = run.previous_camera.projectionY;
   constants.current_near = camera.valid ? camera.nearPlane : 1.0f;
   constants.previous_near = run.previous_camera.nearPlane;
   constants.temporal = temporal ? 1u : 0u;
   constants.history_weight = kHistoryWeight;
   constants.size[0] = static_cast<uint32_t>(scene.width);
   constants.size[1] = static_cast<uint32_t>(scene.height);
   constants.demodulation_floor = kDemodulationFloor;
   constants.depth_tolerance = kDepthTolerance;
   constants.color_tolerance = kColorTolerance;
   constants.reach = std::clamp<uint32_t>(pattern_pixels / 2, 1, 4);

   id<MTLTexture> earlier = run.history[run.newest];
   id<MTLTexture> next = run.history[1 - run.newest];
   id<MTLComputeCommandEncoder> compute = [command_buffer computeCommandEncoder];

   [compute setBytes:&constants length:sizeof(constants) atIndex:0];

   [compute setTexture:run.before atIndex:0];
   [compute setTexture:scene atIndex:1];
   [compute setTexture:depth atIndex:2];
   [compute setTexture:steady->across atIndex:3];
   dispatch_over(compute, across_pipeline, scene.width, scene.height);

   [compute setTexture:steady->across atIndex:0];
   [compute setTexture:steady->steadied atIndex:2];
   [compute setTexture:run.before atIndex:3];
   dispatch_over(compute, down_pipeline, scene.width, scene.height);

   [compute setTexture:steady->steadied atIndex:0];
   [compute setTexture:depth atIndex:1];
   [compute setTexture:earlier atIndex:2];
   [compute setTexture:next atIndex:3];
   dispatch_over(compute, over_time_pipeline, scene.width, scene.height);
   [compute endEncoding];

   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = scene;
   pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> render = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [render setRenderPipelineState:apply_pipeline];
   [render setFragmentTexture:run.before atIndex:0];
   [render setFragmentTexture:next atIndex:1];
   [render setFragmentBytes:&constants length:sizeof(constants) atIndex:0];
   [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [render endEncoding];

   run.newest = 1 - run.newest;
   run.has_history = true;
   run.previous_camera = camera;

   return temporal ? PSSteadyVerdict::over_time : PSSteadyVerdict::spatial;
}

void ps_steady_reset(PSSteady *steady) {
   if (steady == nullptr) {
      return;
   }

   for (Run &run : steady->runs) {
      run.has_history = false;
   }
}
