#include "PSFrameGen.h"

#import <MetalFX/MetalFX.h>

// MetalFX frame interpolation first shipped in the macOS 26 SDK. A build made with an older SDK
// has no such types, so it is made without them and reports frame generation as unavailable.
#ifndef PS_METALFX_FRAME_INTERPOLATION
#if defined(__MAC_26_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0
#define PS_METALFX_FRAME_INTERPOLATION 1
#else
#define PS_METALFX_FRAME_INTERPOLATION 0
#endif
#endif

#include <algorithm>
#include <cmath>

namespace {

// Farther apart than this, two frames are not neighbours: the game stalled or loaded.
[[maybe_unused]] constexpr double kMaximumSecondsBetweenFrames = 0.1;

// A camera that turns or moves this much between two frames has cut to another view.
[[maybe_unused]] constexpr float kCutCosine = 0.7071068f;
[[maybe_unused]] constexpr float kCutDistance = 64.0f;
[[maybe_unused]] constexpr float kCutProjectionRatio = 1.25f;

// Roblox's projection has no far plane; MetalFX takes a finite one.
[[maybe_unused]] constexpr float kFarPlane = 100000.0f;

const char *kMotionSource = R"(
#include <metal_stdlib>
using namespace metal;

struct PSFrameGenMotionConstants {
   float4 current_rows[3];
   float4 previous_rows[3];
   float2 current_projection;
   float2 previous_projection;
   float current_near;
   uint zero_motion;
   uint2 size;
};

// Where each pixel of the newer frame was in the older one, as a fraction of the frame,
// from its depth and both cameras. Depth is reversed with no far plane, so a pixel at
// view distance z holds near / z and the sky holds 0, a direction only.
kernel void ps_frame_gen_motion(texture2d<float, access::read> depth [[texture(0)]],
                                texture2d<float, access::write> motion [[texture(1)]],
                                constant PSFrameGenMotionConstants &constants [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
   if (any(gid >= constants.size)) {
      return;
   }

   float2 uv = (float2(gid) + 0.5f) / float2(constants.size);

   if (constants.zero_motion != 0) {
      motion.write(float4(0.0f), gid);

      return;
   }

   float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
   float3 ray = float3(ndc / constants.current_projection, 1.0f);
   // A float3x3 made from the view axes holds them as columns, which is the inverse of the
   // rotation the rows describe: it takes a view vector to world space.
   float3x3 view_to_world = float3x3(constants.current_rows[0].xyz, constants.current_rows[1].xyz,
                                     constants.current_rows[2].xyz);
   float3 current_translation = float3(constants.current_rows[0].w, constants.current_rows[1].w,
                                       constants.current_rows[2].w);
   float3x3 world_to_previous = transpose(float3x3(constants.previous_rows[0].xyz,
                                                   constants.previous_rows[1].xyz,
                                                   constants.previous_rows[2].xyz));
   float3 previous_translation = float3(constants.previous_rows[0].w, constants.previous_rows[1].w,
                                        constants.previous_rows[2].w);

   float value = depth.read(gid).r;
   bool is_sky = !(value > 0.0f);
   float3 previous_view;

   if (is_sky) {
      previous_view = world_to_previous * (view_to_world * ray);
   } else {
      float3 view = ray * (constants.current_near / value);
      float3 world = view_to_world * (view - current_translation);
      previous_view = world_to_previous * world + previous_translation;
   }

   bool in_front = previous_view.z > 1e-4f;

   if (!in_front) {
      motion.write(float4(0.0f), gid);

      return;
   }

   float2 previous_ndc = previous_view.xy * constants.previous_projection / previous_view.z;
   float2 previous_uv = float2(previous_ndc.x * 0.5f + 0.5f, 0.5f - previous_ndc.y * 0.5f);

   motion.write(float4(previous_uv - uv, 0.0f, 0.0f), gid);
}
)";

struct MotionConstants {
   float current_rows[12];
   float previous_rows[12];
   float current_projection[2];
   float previous_projection[2];
   float current_near;
   uint32_t zero_motion;
   uint32_t size[2];
};

bool is_usable_depth_format(MTLPixelFormat format) {
   return format == MTLPixelFormatR32Float || format == MTLPixelFormatDepth32Float;
}

float dot3(const float *left, const float *right) {
   return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

// The camera's position in world space: minus the axes' transpose times the translation.
void camera_position(const PSFrameCamera &camera, float position[3]) {
   const float *rows = camera.worldToView;

   for (int axis = 0; axis < 3; axis++) {
      position[axis] = -(rows[axis] * rows[3] + rows[4 + axis] * rows[7] + rows[8 + axis] * rows[11]);
   }
}

[[maybe_unused]] bool is_cut(const PSFrameCamera &previous, const PSFrameCamera &current) {
   float facing = dot3(previous.worldToView + 8, current.worldToView + 8);
   float previous_position[3];
   float current_position[3];

   camera_position(previous, previous_position);
   camera_position(current, current_position);

   float moved[3] = {current_position[0] - previous_position[0], current_position[1] - previous_position[1],
                     current_position[2] - previous_position[2]};
   float distance = std::sqrt(dot3(moved, moved));
   float zoom = current.projectionY / previous.projectionY;
   bool turned = facing < kCutCosine;
   bool jumped = distance > kCutDistance;
   bool zoomed = zoom > kCutProjectionRatio || zoom < 1.0f / kCutProjectionRatio;

   return turned || jumped || zoomed;
}

}  // namespace

struct PSFrameGen {
   id<MTLDevice> device = nil;
   id<MTLComputePipelineState> motion_pipeline = nil;
   id interpolator = nil;

   MTLPixelFormat color_format = MTLPixelFormatInvalid;
   MTLPixelFormat depth_format = MTLPixelFormatInvalid;
   NSUInteger color_width = 0;
   NSUInteger color_height = 0;
   NSUInteger depth_width = 0;
   NSUInteger depth_height = 0;

   id<MTLTexture> history[2] = {nil, nil};
   id<MTLTexture> motion = nil;
   id<MTLTexture> output = nil;
   int newest = 0;

   bool has_previous = false;
   uint32_t frames_seen = 0;
   PSFrameCamera previous_camera = {};
   double previous_seconds = 0.0;
   bool zero_motion = false;
};

const char *ps_frame_gen_verdict_text(PSFrameGenVerdict verdict) {
   switch (verdict) {
      case PSFrameGenVerdict::generated: return "generated";
      case PSFrameGenVerdict::first_frame: return "no earlier frame to start from";
      case PSFrameGenVerdict::warming_up: return "the interpolator is still taking in its first frames";
      case PSFrameGenVerdict::unsupported: return "frame generation is not available";
      case PSFrameGenVerdict::no_depth: return "the frame has no usable depth";
      case PSFrameGenVerdict::no_camera: return "the frame's camera is not known";
      case PSFrameGenVerdict::camera_cut: return "the camera cut to another view";
      case PSFrameGenVerdict::size_changed: return "the frame changed size or format";
      case PSFrameGenVerdict::too_far_apart: return "the frames are too far apart in time";
      case PSFrameGenVerdict::failed: return "a texture or the interpolator could not be made";
   }

   return "unknown";
}

PSFrameGen *ps_frame_gen_create(id<MTLDevice> device, std::string &problem) {
   if (device == nil) {
      problem = "no Metal device";

      return nullptr;
   }

#if PS_METALFX_FRAME_INTERPOLATION
   if (@available(macOS 26.0, *)) {
      if (![MTLFXFrameInterpolatorDescriptor supportsDevice:device]) {
         problem = std::string("MetalFX frame interpolation does not support ") + device.name.UTF8String;

         return nullptr;
      }
   } else {
      problem = "frame generation needs macOS 26 or later";

      return nullptr;
   }
#else
   problem = "this build was made without the macOS 26 SDK, which frame generation needs";

   return nullptr;
#endif

   NSError *error = nil;
   id<MTLLibrary> library = [device newLibraryWithSource:@(kMotionSource) options:nil error:&error];
   id<MTLFunction> function = [library newFunctionWithName:@"ps_frame_gen_motion"];
   id<MTLComputePipelineState> pipeline = function != nil
      ? [device newComputePipelineStateWithFunction:function error:&error] : nil;

   if (pipeline == nil) {
      problem = std::string("the motion kernel did not build: ")
         + (error != nil ? error.localizedDescription.UTF8String : "unknown error");

      return nullptr;
   }

   PSFrameGen *frame_gen = new PSFrameGen();

   frame_gen->device = device;
   frame_gen->motion_pipeline = pipeline;

   return frame_gen;
}

void ps_frame_gen_destroy(PSFrameGen *frame_gen) {
   delete frame_gen;
}

void ps_frame_gen_reset(PSFrameGen *frame_gen) {
   if (frame_gen != nullptr) {
      frame_gen->has_previous = false;
      frame_gen->frames_seen = 0;
   }
}

id<MTLTexture> ps_frame_gen_motion(PSFrameGen *frame_gen) {
   return frame_gen != nullptr ? frame_gen->motion : nil;
}

void ps_frame_gen_set_zero_motion(PSFrameGen *frame_gen, bool zero_motion) {
   if (frame_gen != nullptr) {
      frame_gen->zero_motion = zero_motion;
   }
}

#if PS_METALFX_FRAME_INTERPOLATION

namespace {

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

// Makes the interpolator and its textures for frames of this shape. False leaves the module
// without them, so every later frame of the same shape asks again.
bool prepare(PSFrameGen &frame_gen, id<MTLTexture> color, id<MTLTexture> depth) API_AVAILABLE(macos(26.0)) {
   MTLFXFrameInterpolatorDescriptor *descriptor = [MTLFXFrameInterpolatorDescriptor new];

   descriptor.colorTextureFormat = color.pixelFormat;
   descriptor.outputTextureFormat = color.pixelFormat;
   descriptor.depthTextureFormat = depth.pixelFormat;
   descriptor.motionTextureFormat = MTLPixelFormatRG16Float;
   descriptor.inputWidth = depth.width;
   descriptor.inputHeight = depth.height;
   descriptor.outputWidth = color.width;
   descriptor.outputHeight = color.height;

#if defined(__MAC_27_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_27_0
   if (@available(macOS 27.0, *)) {
      descriptor.requiresPrevColorTexture = YES;
   }
#endif

   id<MTLFXFrameInterpolator> interpolator = [descriptor newFrameInterpolatorWithDevice:frame_gen.device];

   frame_gen.interpolator = interpolator;
   frame_gen.color_format = color.pixelFormat;
   frame_gen.depth_format = depth.pixelFormat;
   frame_gen.color_width = color.width;
   frame_gen.color_height = color.height;
   frame_gen.depth_width = depth.width;
   frame_gen.depth_height = depth.height;
   frame_gen.has_previous = false;

   if (interpolator == nil) {
      return false;
   }

   MTLTextureUsage color_usage = interpolator.colorTextureUsage | MTLTextureUsageShaderRead;
   MTLTextureUsage motion_usage = interpolator.motionTextureUsage | MTLTextureUsageShaderWrite
      | MTLTextureUsageShaderRead;
   MTLTextureUsage output_usage = interpolator.outputTextureUsage | MTLTextureUsageShaderRead;

   for (int slot = 0; slot < 2; slot++) {
      frame_gen.history[slot] = make_private(frame_gen.device, color.pixelFormat, color.width, color.height,
                                             color_usage);
   }

   frame_gen.motion = make_private(frame_gen.device, MTLPixelFormatRG16Float, depth.width, depth.height,
                                   motion_usage);
   frame_gen.output = make_private(frame_gen.device, color.pixelFormat, color.width, color.height, output_usage);

   bool complete = frame_gen.history[0] != nil && frame_gen.history[1] != nil && frame_gen.motion != nil
      && frame_gen.output != nil;

   if (!complete) {
      frame_gen.interpolator = nil;
   }

   return complete;
}

void encode_motion(PSFrameGen &frame_gen, id<MTLCommandBuffer> command_buffer, id<MTLTexture> depth,
                   const PSFrameCamera &current, const PSFrameCamera &previous) {
   MotionConstants constants = {};

   std::copy(current.worldToView, current.worldToView + 12, constants.current_rows);
   std::copy(previous.worldToView, previous.worldToView + 12, constants.previous_rows);
   constants.current_projection[0] = current.projectionX;
   constants.current_projection[1] = current.projectionY;
   constants.previous_projection[0] = previous.projectionX;
   constants.previous_projection[1] = previous.projectionY;
   constants.current_near = current.nearPlane;
   constants.zero_motion = frame_gen.zero_motion ? 1u : 0u;
   constants.size[0] = static_cast<uint32_t>(depth.width);
   constants.size[1] = static_cast<uint32_t>(depth.height);

   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];
   NSUInteger group_width = frame_gen.motion_pipeline.threadExecutionWidth;
   NSUInteger group_height = std::max<NSUInteger>(1, frame_gen.motion_pipeline.maxTotalThreadsPerThreadgroup
                                                        / group_width);

   [encoder setComputePipelineState:frame_gen.motion_pipeline];
   [encoder setTexture:depth atIndex:0];
   [encoder setTexture:frame_gen.motion atIndex:1];
   [encoder setBytes:&constants length:sizeof(constants) atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(depth.width, depth.height, 1)
      threadsPerThreadgroup:MTLSizeMake(group_width, group_height, 1)];
   [encoder endEncoding];
}

}  // namespace

#endif

PSFrameGenVerdict ps_frame_gen_encode(PSFrameGen *frame_gen, id<MTLCommandBuffer> command_buffer,
                                      const PSFrameGenFrame &frame, id<MTLTexture> *generated) {
   *generated = nil;

   if (frame_gen == nullptr || command_buffer == nil || frame.color == nil) {
      return PSFrameGenVerdict::unsupported;
   }

   bool depth_is_usable = frame.depth != nil && frame.depth.sampleCount == 1
      && is_usable_depth_format(frame.depth.pixelFormat);

   if (!depth_is_usable) {
      frame_gen->has_previous = false;

      return PSFrameGenVerdict::no_depth;
   }

   if (!frame.camera.valid) {
      frame_gen->has_previous = false;

      return PSFrameGenVerdict::no_camera;
   }

#if PS_METALFX_FRAME_INTERPOLATION
   if (@available(macOS 26.0, *)) {
      bool same_shape = frame_gen->interpolator != nil && frame.color.pixelFormat == frame_gen->color_format
         && frame.color.width == frame_gen->color_width && frame.color.height == frame_gen->color_height
         && frame.depth.pixelFormat == frame_gen->depth_format && frame.depth.width == frame_gen->depth_width
         && frame.depth.height == frame_gen->depth_height;
      PSFrameGenVerdict verdict = PSFrameGenVerdict::generated;

      if (!same_shape) {
         bool had_shape = frame_gen->color_width != 0;

         if (!prepare(*frame_gen, frame.color, frame.depth)) {
            return PSFrameGenVerdict::failed;
         }

         verdict = had_shape ? PSFrameGenVerdict::size_changed : PSFrameGenVerdict::first_frame;
      } else if (!frame_gen->has_previous) {
         verdict = PSFrameGenVerdict::first_frame;
      } else if (frame.seconds - frame_gen->previous_seconds > kMaximumSecondsBetweenFrames
                 || frame.seconds <= frame_gen->previous_seconds) {
         verdict = PSFrameGenVerdict::too_far_apart;
      } else if (is_cut(frame_gen->previous_camera, frame.camera)) {
         verdict = PSFrameGenVerdict::camera_cut;
      } else if (frame_gen->frames_seen < 2) {
         verdict = PSFrameGenVerdict::warming_up;
      }

      int current = 1 - frame_gen->newest;
      id<MTLBlitCommandEncoder> copy = [command_buffer blitCommandEncoder];

      [copy copyFromTexture:frame.color toTexture:frame_gen->history[current]];
      [copy endEncoding];

      // The interpolator sees every frame, so it holds the one before the next. A frame that
      // starts a sequence goes in with its history reset and against itself, and what comes
      // out is thrown away.
      bool generates = verdict == PSFrameGenVerdict::generated;
      bool continues = generates || verdict == PSFrameGenVerdict::warming_up;
      int previous = continues ? frame_gen->newest : current;
      PSFrameCamera camera = frame.camera;
      PSFrameCamera previous_camera = continues ? frame_gen->previous_camera : camera;
      double seconds_between = continues ? frame.seconds - frame_gen->previous_seconds : 1.0 / 60.0;
      id<MTLFXFrameInterpolator> interpolator = frame_gen->interpolator;

      encode_motion(*frame_gen, command_buffer, frame.depth, camera, previous_camera);

      interpolator.colorTexture = frame_gen->history[current];
      interpolator.prevColorTexture = frame_gen->history[previous];
      interpolator.depthTexture = frame.depth;
      interpolator.motionTexture = frame_gen->motion;
      interpolator.outputTexture = frame_gen->output;
      interpolator.motionVectorScaleX = static_cast<float>(frame.depth.width);
      interpolator.motionVectorScaleY = static_cast<float>(frame.depth.height);
      interpolator.deltaTime = static_cast<float>(seconds_between);
      interpolator.nearPlane = camera.nearPlane;
      interpolator.farPlane = kFarPlane;
      interpolator.fieldOfView = camera.verticalFovRadians * 180.0f / static_cast<float>(M_PI);
      interpolator.aspectRatio = camera.projectionY / camera.projectionX;
      interpolator.jitterOffsetX = 0.0f;
      interpolator.jitterOffsetY = 0.0f;
      interpolator.depthReversed = YES;
      interpolator.shouldResetHistory = !continues;
      [interpolator encodeToCommandBuffer:command_buffer];

      if (generates) {
         *generated = frame_gen->output;
      }

      frame_gen->newest = current;
      frame_gen->has_previous = true;
      frame_gen->frames_seen = continues ? frame_gen->frames_seen + 1 : 1;
      frame_gen->previous_camera = frame.camera;
      frame_gen->previous_seconds = frame.seconds;

      return verdict;
   }
#endif

   return PSFrameGenVerdict::unsupported;
}
