#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

#include "PSFrameGen.h"
#include "PSFrameGenPacing.h"

// Frame generation on the machine's GPU, on a scene traced here: a checkered floor, striped
// spheres at several distances and a banded sky, with reversed-Z depth and no far plane as
// Roblox draws it. The camera turns and moves between two frames; the generated frame must
// come much closer to the scene traced at the halfway pose than the newer frame does, and
// than the same interpolation told that nothing moved. Needs macOS 26 and an Apple GPU, and
// says so and passes on a Mac without them.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

const char *kSceneSource = R"(
#include <metal_stdlib>
using namespace metal;

struct SceneCamera {
   float4 rows[3];
   float2 projection;
   float near_plane;
   float pad;
};

float3 sky(float3 direction) {
   float azimuth = atan2(direction.x, -direction.z);
   float bands = 0.5f + 0.5f * sin(azimuth * 24.0f);
   float height = saturate(direction.y * 2.0f);

   return mix(float3(0.85f, 0.75f, 0.6f), float3(0.25f, 0.45f, 0.9f), height) * (0.75f + 0.25f * bands);
}

kernel void trace_scene(texture2d<float, access::write> color [[texture(0)]],
                        texture2d<float, access::write> depth [[texture(1)]],
                        constant SceneCamera &camera [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
   uint2 size = uint2(color.get_width(), color.get_height());

   if (any(gid >= size)) {
      return;
   }

   float2 uv = (float2(gid) + 0.5f) / float2(size);
   float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
   float3 ray_view = float3(ndc / camera.projection, 1.0f);
   float3x3 view_to_world = float3x3(camera.rows[0].xyz, camera.rows[1].xyz, camera.rows[2].xyz);
   float3 translation = float3(camera.rows[0].w, camera.rows[1].w, camera.rows[2].w);
   float3 origin = -(view_to_world * translation);
   float3 direction = view_to_world * ray_view;

   float best = INFINITY;
   float3 shade = sky(normalize(direction));

   if (direction.y < 0.0f) {
      float t = -origin.y / direction.y;
      float3 hit = origin + direction * t;
      float2 cell = floor(hit.xz / 4.0f);
      float checker = fmod(abs(cell.x + cell.y), 2.0f);
      float lines = step(0.92f, fract(hit.x * 0.5f)) + step(0.92f, fract(hit.z * 0.5f));

      best = t;
      shade = mix(float3(0.3f, 0.32f, 0.35f), float3(0.75f, 0.74f, 0.7f), checker) * (1.0f - 0.4f * saturate(lines));
   }

   float4 spheres[5] = {
      float4(-6.0f, 2.0f, -10.0f, 2.0f),
      float4(0.0f, 3.0f, -25.0f, 3.0f),
      float4(8.0f, 1.5f, -6.0f, 1.5f),
      float4(-14.0f, 5.0f, -60.0f, 5.0f),
      float4(3.0f, 1.0f, 2.0f, 1.0f),
   };
   float3 tints[5] = {
      float3(0.9f, 0.3f, 0.2f),
      float3(0.2f, 0.7f, 0.3f),
      float3(0.25f, 0.35f, 0.9f),
      float3(0.9f, 0.8f, 0.2f),
      float3(0.8f, 0.3f, 0.8f),
   };

   for (int index = 0; index < 5; index++) {
      float3 offset = origin - spheres[index].xyz;
      float b = dot(offset, direction);
      float c = dot(offset, offset) - spheres[index].w * spheres[index].w;
      float a = dot(direction, direction);
      float discriminant = b * b - a * c;

      if (discriminant < 0.0f) {
         continue;
      }

      float t = (-b - sqrt(discriminant)) / a;

      if (t > 0.0f && t < best) {
         float3 hit = origin + direction * t;
         float3 normal = normalize(hit - spheres[index].xyz);
         float stripes = step(0.5f, fract(normal.y * 4.0f + atan2(normal.x, normal.z) * 0.95f));
         float light = 0.35f + 0.65f * saturate(dot(normal, normalize(float3(0.4f, 0.8f, 0.3f))));

         best = t;
         shade = tints[index] * light * (0.6f + 0.4f * stripes);
      }
   }

   // The ray's view-space z is 1, so a hit's parameter is its distance along the camera's
   // forward axis, written as reversed Z without a far plane.
   float stored = isfinite(best) ? camera.near_plane / best : 0.0f;

   color.write(float4(shade, 1.0f), gid);
   depth.write(float4(stored, 0.0f, 0.0f, 1.0f), gid);
}
)";

struct SceneCamera {
   float rows[12];
   float projection[2];
   float near_plane;
   float pad;
};

struct Pose {
   float position[3];
   float yaw;
   float pitch;
};

constexpr uint32_t kWidth = 960;
constexpr uint32_t kHeight = 540;
constexpr float kNear = 0.1f;
constexpr float kVerticalFov = 1.2217305f;

PSFrameCamera camera_for(const Pose &pose) {
   float forward[3] = {std::sin(pose.yaw) * std::cos(pose.pitch), std::sin(pose.pitch),
                       -std::cos(pose.yaw) * std::cos(pose.pitch)};
   float right[3] = {std::cos(pose.yaw), 0.0f, std::sin(pose.yaw)};
   float up[3] = {right[1] * forward[2] - right[2] * forward[1], right[2] * forward[0] - right[0] * forward[2],
                  right[0] * forward[1] - right[1] * forward[0]};
   const float *axes[3] = {right, up, forward};
   PSFrameCamera camera = {};

   for (int row = 0; row < 3; row++) {
      const float *axis = axes[row];

      camera.worldToView[row * 4 + 0] = axis[0];
      camera.worldToView[row * 4 + 1] = axis[1];
      camera.worldToView[row * 4 + 2] = axis[2];
      camera.worldToView[row * 4 + 3] = -(axis[0] * pose.position[0] + axis[1] * pose.position[1]
                                          + axis[2] * pose.position[2]);
   }

   camera.projectionY = 1.0f / std::tan(kVerticalFov * 0.5f);
   camera.projectionX = camera.projectionY * float(kHeight) / float(kWidth);
   camera.nearPlane = kNear;
   camera.verticalFovRadians = kVerticalFov;
   camera.aspect = float(kWidth) / float(kHeight);
   camera.valid = true;

   return camera;
}

Pose halfway(const Pose &from, const Pose &to) {
   Pose pose;

   for (int axis = 0; axis < 3; axis++) {
      pose.position[axis] = (from.position[axis] + to.position[axis]) * 0.5f;
   }

   pose.yaw = (from.yaw + to.yaw) * 0.5f;
   pose.pitch = (from.pitch + to.pitch) * 0.5f;

   return pose;
}

struct Gpu {
   id<MTLDevice> device;
   id<MTLCommandQueue> queue;
   id<MTLComputePipelineState> trace;
};

id<MTLTexture> make_texture(id<MTLDevice> device, MTLPixelFormat format, uint32_t width, uint32_t height) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                          width:width
                                                                                         height:height
                                                                                      mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModeShared;

   return [device newTextureWithDescriptor:descriptor];
}

struct Frame {
   id<MTLTexture> color;
   id<MTLTexture> depth;
   PSFrameCamera camera;
};

Frame trace(const Gpu &gpu, const Pose &pose, uint32_t depth_divisor) {
   Frame frame;

   frame.camera = camera_for(pose);
   frame.color = make_texture(gpu.device, MTLPixelFormatBGRA8Unorm, kWidth, kHeight);

   id<MTLTexture> full_depth = make_texture(gpu.device, MTLPixelFormatR32Float, kWidth, kHeight);
   SceneCamera constants = {};

   std::copy(frame.camera.worldToView, frame.camera.worldToView + 12, constants.rows);
   constants.projection[0] = frame.camera.projectionX;
   constants.projection[1] = frame.camera.projectionY;
   constants.near_plane = kNear;

   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];

   [encoder setComputePipelineState:gpu.trace];
   [encoder setTexture:frame.color atIndex:0];
   [encoder setTexture:full_depth atIndex:1];
   [encoder setBytes:&constants length:sizeof(constants) atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(kWidth, kHeight, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
   [encoder endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   if (depth_divisor == 1) {
      frame.depth = full_depth;

      return frame;
   }

   // Every depth_divisor-th texel, as a game drawing its scene smaller than the window would
   // hand over.
   uint32_t width = kWidth / depth_divisor;
   uint32_t height = kHeight / depth_divisor;
   std::vector<float> full(size_t(kWidth) * kHeight);
   std::vector<float> small(size_t(width) * height);

   [full_depth getBytes:full.data() bytesPerRow:kWidth * 4 fromRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
            mipmapLevel:0];

   for (uint32_t y = 0; y < height; y++) {
      for (uint32_t x = 0; x < width; x++) {
         small[size_t(y) * width + x] = full[size_t(y * depth_divisor + depth_divisor / 2) * kWidth
                                             + x * depth_divisor + depth_divisor / 2];
      }
   }

   frame.depth = make_texture(gpu.device, MTLPixelFormatR32Float, width, height);
   [frame.depth replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:small.data()
                  bytesPerRow:width * 4];

   return frame;
}

std::vector<uint8_t> read_color(const Gpu &gpu, id<MTLTexture> texture) {
   id<MTLTexture> readable = make_texture(gpu.device, texture.pixelFormat, uint32_t(texture.width),
                                          uint32_t(texture.height));
   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
   id<MTLBlitCommandEncoder> copy = [command_buffer blitCommandEncoder];

   [copy copyFromTexture:texture toTexture:readable];
   [copy endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   std::vector<uint8_t> pixels(texture.width * texture.height * 4);

   [readable getBytes:pixels.data() bytesPerRow:texture.width * 4
           fromRegion:MTLRegionMake2D(0, 0, texture.width, texture.height) mipmapLevel:0];

   return pixels;
}

// Mean absolute difference over RGB in levels of 255, leaving out a border where either
// frame shows what the other could not.
double mean_difference(const std::vector<uint8_t> &left, const std::vector<uint8_t> &right) {
   const uint32_t border = kWidth / 12;
   double sum = 0.0;
   size_t count = 0;

   for (uint32_t y = border; y < kHeight - border; y++) {
      for (uint32_t x = border; x < kWidth - border; x++) {
         size_t at = (size_t(y) * kWidth + x) * 4;

         for (size_t channel = 0; channel < 3; channel++) {
            sum += std::fabs(double(left[at + channel]) - double(right[at + channel]));
            count++;
         }
      }
   }

   return sum / double(count);
}

struct Result {
   PSFrameGenVerdict first;
   PSFrameGenVerdict second;
   PSFrameGenVerdict third;
   std::vector<uint8_t> generated;
};

// Three frames a sixtieth of a second apart, as MetalFX needs two before it interpolates; the
// generated frame lies between the last two.
Result generate(const Gpu &gpu, PSFrameGen *frame_gen, const Frame &oldest, const Frame &older, const Frame &newer,
                bool zero_motion) {
   Result result;

   ps_frame_gen_reset(frame_gen);
   ps_frame_gen_set_zero_motion(frame_gen, zero_motion);

   id<MTLTexture> generated = nil;
   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];

   result.first = ps_frame_gen_encode(frame_gen, command_buffer, {oldest.color, oldest.depth, oldest.camera, 1.0},
                                      &generated);
   result.second = ps_frame_gen_encode(frame_gen, command_buffer,
                                       {older.color, older.depth, older.camera, 1.0 + 1.0 / 60.0}, &generated);
   result.third = ps_frame_gen_encode(frame_gen, command_buffer,
                                      {newer.color, newer.depth, newer.camera, 1.0 + 2.0 / 60.0}, &generated);
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   expect(command_buffer.error == nil, "the frame generation command buffer completes without an error");

   if (generated != nil) {
      result.generated = read_color(gpu, generated);
   }

   return result;
}

void check_motion(const Gpu &gpu, PSFrameGen *frame_gen, uint32_t depth_divisor) {
   Pose oldest_pose = {{-1.2f, 4.8f, 21.5f}, -0.06f, -0.23f};
   Pose older_pose = {{0.0f, 5.0f, 20.0f}, 0.0f, -0.2f};
   Pose newer_pose = {{1.2f, 5.2f, 18.5f}, 0.06f, -0.17f};
   Frame oldest = trace(gpu, oldest_pose, depth_divisor);
   Frame older = trace(gpu, older_pose, depth_divisor);
   Frame newer = trace(gpu, newer_pose, depth_divisor);
   Frame middle = trace(gpu, halfway(older_pose, newer_pose), 1);

   std::vector<uint8_t> truth = read_color(gpu, middle.color);
   std::vector<uint8_t> newer_pixels = read_color(gpu, newer.color);

   Result moved = generate(gpu, frame_gen, oldest, older, newer, false);
   Result still = generate(gpu, frame_gen, oldest, older, newer, true);
   std::string depth_size = std::to_string(kWidth / depth_divisor) + "x" + std::to_string(kHeight / depth_divisor);

   bool starts_again = moved.first == PSFrameGenVerdict::first_frame || moved.first == PSFrameGenVerdict::size_changed;

   expect(starts_again, "the first frame starts the history and generates nothing");
   expect(moved.second == PSFrameGenVerdict::warming_up, "the second frame only warms the interpolator up");
   expect(moved.third == PSFrameGenVerdict::generated, std::string("the third frame generates one (") +
                                                          ps_frame_gen_verdict_text(moved.third) + ")");

   if (moved.generated.empty() || still.generated.empty()) {
      expect(false, "a generated frame came back to compare");

      return;
   }

   double generated_gap = mean_difference(moved.generated, truth);
   double still_gap = mean_difference(still.generated, truth);
   double newer_gap = mean_difference(newer_pixels, truth);

   std::printf("depth %s: generated %.2f, told nothing moved %.2f, the newer frame %.2f levels from the halfway frame\n",
               depth_size.c_str(), generated_gap, still_gap, newer_gap);

   expect(generated_gap < newer_gap * 0.6, "with depth at " + depth_size +
                                              " the generated frame is much nearer the halfway frame than the newer frame is");
   expect(generated_gap < still_gap * 0.7, "with depth at " + depth_size +
                                              " camera motion makes the generated frame better than none would");
}

void check_refusals(const Gpu &gpu, PSFrameGen *frame_gen) {
   Pose pose = {{0.0f, 5.0f, 20.0f}, 0.0f, -0.2f};
   Frame frame = trace(gpu, pose, 1);
   id<MTLTexture> generated = nil;
   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
   PSFrameCamera unknown = {};
   Pose turned = pose;

   turned.yaw = 1.2f;

   ps_frame_gen_reset(frame_gen);
   ps_frame_gen_encode(frame_gen, command_buffer, {frame.color, frame.depth, frame.camera, 1.0}, &generated);

   PSFrameGenVerdict without_camera = ps_frame_gen_encode(frame_gen, command_buffer,
                                                          {frame.color, frame.depth, unknown, 1.02}, &generated);
   PSFrameGenVerdict after_without_camera = ps_frame_gen_encode(frame_gen, command_buffer,
                                                                {frame.color, frame.depth, frame.camera, 1.04},
                                                                &generated);
   PSFrameGenVerdict without_depth = ps_frame_gen_encode(frame_gen, command_buffer,
                                                         {frame.color, nil, frame.camera, 1.06}, &generated);

   ps_frame_gen_encode(frame_gen, command_buffer, {frame.color, frame.depth, frame.camera, 1.08}, &generated);

   PSFrameGenVerdict late = ps_frame_gen_encode(frame_gen, command_buffer,
                                                {frame.color, frame.depth, frame.camera, 1.5}, &generated);
   PSFrameGenVerdict cut = ps_frame_gen_encode(frame_gen, command_buffer,
                                               {frame.color, frame.depth, camera_for(turned), 1.52}, &generated);
   PSFrameGenVerdict warming = ps_frame_gen_encode(frame_gen, command_buffer,
                                                   {frame.color, frame.depth, camera_for(turned), 1.54}, &generated);
   bool warming_has_output = generated != nil;
   PSFrameGenVerdict steady = ps_frame_gen_encode(frame_gen, command_buffer,
                                                  {frame.color, frame.depth, camera_for(turned), 1.56}, &generated);
   bool steady_has_output = generated != nil;
   Frame small = trace(gpu, pose, 2);
   id<MTLTexture> small_color = make_texture(gpu.device, MTLPixelFormatBGRA8Unorm, kWidth / 2, kHeight / 2);
   PSFrameGenVerdict resized = ps_frame_gen_encode(frame_gen, command_buffer,
                                                   {small_color, small.depth, frame.camera, 1.58}, &generated);
   bool resized_has_output = generated != nil;

   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   expect(without_camera == PSFrameGenVerdict::no_camera, "a frame without a camera generates nothing");
   expect(after_without_camera == PSFrameGenVerdict::first_frame,
          "the frame after one without a camera starts again");
   expect(without_depth == PSFrameGenVerdict::no_depth, "a frame without depth generates nothing");
   expect(late == PSFrameGenVerdict::too_far_apart, "frames far apart in time generate nothing");
   expect(cut == PSFrameGenVerdict::camera_cut, "a camera that turned 69 degrees in one frame is a cut");
   expect(warming == PSFrameGenVerdict::warming_up && !warming_has_output,
          "the frame after a cut warms the interpolator up and generates nothing");
   expect(steady == PSFrameGenVerdict::generated && steady_has_output, "the second frame after a cut generates again");
   expect(resized == PSFrameGenVerdict::size_changed && !resized_has_output,
          "a frame of another size starts again and generates nothing");
}

bool near(double value, double expected) {
   return std::fabs(value - expected) < 1e-6;
}

// Runs before the GPU checks, which a Mac without MetalFX frame interpolation skips.
void check_pacing(void) {
   PSFrameGenPacing pacing;

   ps_frame_gen_pacing_note(pacing, 10.0);
   expect(pacing.interval_seconds == 0.0, "one present gives no pace yet");

   ps_frame_gen_pacing_note(pacing, 10.0 + 1.0 / 60.0);
   expect(near(pacing.interval_seconds, 1.0 / 60.0), "the first interval is taken as it is");

   ps_frame_gen_pacing_note(pacing, 10.0 + 2.0 / 60.0 + 0.01);
   expect(pacing.interval_seconds > 1.0 / 60.0 && pacing.interval_seconds < 1.0 / 60.0 + 0.01,
          "a late present moves the pace a little, not all the way");

   ps_frame_gen_pacing_note(pacing, 11.0);
   expect(pacing.interval_seconds == 0.0, "a stall starts the pace again");

   double sixty = 1.0 / 60.0;

   expect(near(ps_frame_gen_pacing_hold(sixty, 120.0), 0.75 / 120.0), "60 on a 120 Hz display holds one refresh each");
   expect(near(ps_frame_gen_pacing_hold(sixty, 165.0), 0.75 / 165.0),
          "60 on a 165 Hz display holds one refresh each, so the pair never outlasts a game frame");
   expect(near(ps_frame_gen_pacing_hold(sixty, 240.0), 1.75 / 240.0), "60 on a 240 Hz display holds two refreshes each");
   expect(near(ps_frame_gen_pacing_hold(1.0 / 30.0, 60.0), 0.75 / 60.0), "30 on a 60 Hz display holds one refresh each");
   expect(ps_frame_gen_pacing_hold(sixty, 60.0) == 0.0, "a game as fast as the display gains nothing");
   expect(ps_frame_gen_pacing_hold(1.0 / 165.0, 165.0) == 0.0, "an uncapped game at the display rate gains nothing");
   expect(ps_frame_gen_pacing_hold(0.0, 120.0) == 0.0, "an unknown pace holds nothing");
   expect(near(ps_frame_gen_pacing_hold(sixty, 0.0), sixty * 0.45), "an unknown display holds a little under half");

   for (double refresh_hz : {75.0, 90.0, 120.0, 144.0, 165.0, 240.0}) {
      for (double game_fps : {24.0, 30.0, 40.0, 48.0, 60.0}) {
         double interval = 1.0 / game_fps;
         double hold = ps_frame_gen_pacing_hold(interval, refresh_hz);
         double refreshes_held = std::ceil(hold * refresh_hz - 1e-9);
         bool pair_fits = hold == 0.0 || refreshes_held * 2.0 / refresh_hz <= interval + 1e-9;

         expect(pair_fits, "the two images of one frame fit in it at " + std::to_string(game_fps) + " fps on "
                + std::to_string(refresh_hz) + " Hz");
      }
   }
}

}  // namespace

int main() {
   check_pacing();

   @autoreleasepool {
      Gpu gpu;

      gpu.device = MTLCreateSystemDefaultDevice();
      gpu.queue = [gpu.device newCommandQueue];

      std::string problem;
      PSFrameGen *frame_gen = ps_frame_gen_create(gpu.device, problem);

      if (frame_gen == nullptr) {
         std::printf("frame generation GPU checks skipped: %s\n", problem.c_str());

         return g_failures > 0 ? 1 : 0;
      }

      NSError *error = nil;
      id<MTLLibrary> library = [gpu.device newLibraryWithSource:@(kSceneSource) options:nil error:&error];
      id<MTLFunction> function = [library newFunctionWithName:@"trace_scene"];

      gpu.trace = function != nil ? [gpu.device newComputePipelineStateWithFunction:function error:&error] : nil;

      if (gpu.trace == nil) {
         std::fprintf(stderr, "FAIL: the test scene did not build: %s\n",
                      error != nil ? error.localizedDescription.UTF8String : "unknown error");

         return 1;
      }

      check_motion(gpu, frame_gen, 1);
      check_motion(gpu, frame_gen, 2);
      check_refusals(gpu, frame_gen);

      ps_frame_gen_destroy(frame_gen);
   }

   if (g_failures > 0) {
      std::fprintf(stderr, "%d frame generation check(s) failed\n", g_failures);

      return 1;
   }

   std::printf("frame generation checks passed\n");

   return 0;
}
