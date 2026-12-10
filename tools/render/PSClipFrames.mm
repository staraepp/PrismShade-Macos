#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <string>
#include <vector>

#include "PSClipFrames.h"
#include "PSExportPlan.h"
#include "PSFXRender.h"
#include "PSFXRuntime.h"
#include "PSGpuCaps.h"

namespace {

id<MTLTexture> make_clip_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height,
                                 MTLStorageMode storage, MTLTextureUsage usage) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
   descriptor.storageMode = storage;
   descriptor.usage = usage;

   return [device newTextureWithDescriptor:descriptor];
}

}  // namespace

bool ps_clip_gpu_make(PSClipGpu &gpu, const PSClipInfo &info, uint32_t width, uint32_t height, uint32_t crop_width,
                      uint32_t crop_height, std::string &problem) {
   gpu.device = MTLCreateSystemDefaultDevice();
   gpu.queue = [gpu.device newCommandQueue];

   if (gpu.device == nil || gpu.queue == nil) {
      problem = "no Metal device";

      return false;
   }

   if (!ps_gpu_is_apple_family(gpu.device)) {
      problem = std::string("clips are rendered on an Apple silicon GPU; this Mac's GPU is ")
         + gpu.device.name.UTF8String;

      return false;
   }

   NSError *error = nil;
   id<MTLLibrary> library = [gpu.device newLibraryWithSource:@(kPSClipShaderSource) options:nil error:&error];
   id<MTLFunction> unpack = [library newFunctionWithName:@"ps_clip_unpack_depth"];
   gpu.unpack_depth = unpack != nil ? [gpu.device newComputePipelineStateWithFunction:unpack error:&error] : nil;

   if (gpu.unpack_depth == nil) {
      problem = std::string("the depth decoder did not compile: ") +
         (error != nil ? error.localizedDescription.UTF8String : "unknown error");

      return false;
   }

   // The recorded frame keeps the presented frame's format when it is one an 8-bit
   // movie holds exactly, so effects compile as they did in the game.
   bool srgb = info.source_pixel_format == MTLPixelFormatBGRA8Unorm_sRGB;
   MTLPixelFormat format = srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
   MTLTextureUsage sampled_target = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   MTLTextureUsage sampled_written = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

   gpu.scene = make_clip_texture(gpu.device, format, info.width, info.height, MTLStorageModeShared, sampled_target);
   gpu.depth_codes = make_clip_texture(gpu.device, MTLPixelFormatRGBA16Unorm, info.depth_width, info.depth_height,
                                       MTLStorageModeShared, MTLTextureUsageShaderRead);
   gpu.depth = make_clip_texture(gpu.device, MTLPixelFormatR32Float, info.depth_width, info.depth_height,
                                 MTLStorageModePrivate, sampled_written);

   if (width != crop_width || height != crop_height) {
      // Scales the crop, not the whole frame, into the encoded size.
      MPSScaleTransform crop_to_encoded = {double(width) / double(crop_width), double(height) / double(crop_height),
                                           0.0, 0.0};

      gpu.scaled = make_clip_texture(gpu.device, format, width, height, MTLStorageModeShared, sampled_written);
      gpu.scale = [[MPSImageLanczosScale alloc] initWithDevice:gpu.device];
      gpu.scale.scaleTransform = &crop_to_encoded;
   }

   bool scaled_ready = (gpu.scaled != nil) == (gpu.scale != nil);

   if (gpu.scene == nil || gpu.depth_codes == nil || gpu.depth == nil || !scaled_ready) {
      problem = "the frame textures could not be made";

      return false;
   }

   return true;
}

bool ps_clip_decode(PSClipReader &reader, uint32_t index, PSClipDecoded &decoded, std::string &problem) {
   if (decoded.index == index) {
      return true;
   }

   decoded.release();

   if (reader.next_index() != index) {
      problem = "frame " + std::to_string(index) + " was asked for out of order";

      return false;
   }

   if (!reader.next(decoded.color, decoded.depth, problem)) {
      return false;
   }

   decoded.index = index;

   return true;
}

namespace {

// The decoder's own 8-bit output truncates, which left a quarter to a third of a level
// off red and blue on Roblox frames. The 16-bit samples are rounded instead, so a frame
// recorded from 8 bits comes back without that bias.
void round_to_bgra8(const uint8_t *rows, size_t stride, size_t width, size_t height, std::vector<uint8_t> &out) {
   out.resize(width * height * 4);

   for (size_t y = 0; y < height; y++) {
      const uint16_t *source = reinterpret_cast<const uint16_t *>(rows + y * stride);
      uint8_t *target = out.data() + y * width * 4;

      for (size_t x = 0; x < width; x++) {
         const uint16_t *rgba = source + x * 4;

         target[x * 4 + 0] = uint8_t((uint32_t(rgba[2]) * 255u + 32767u) / 65535u);
         target[x * 4 + 1] = uint8_t((uint32_t(rgba[1]) * 255u + 32767u) / 65535u);
         target[x * 4 + 2] = uint8_t((uint32_t(rgba[0]) * 255u + 32767u) / 65535u);
         target[x * 4 + 3] = uint8_t((uint32_t(rgba[3]) * 255u + 32767u) / 65535u);
      }
   }
}

}  // namespace

bool ps_clip_upload(CVPixelBufferRef buffer, id<MTLTexture> texture, const char *name, std::string &problem) {
   size_t width = CVPixelBufferGetWidth(buffer);
   size_t height = CVPixelBufferGetHeight(buffer);

   if (width != texture.width || height != texture.height) {
      problem = std::string(name) + "'s frames are " + std::to_string(width) + "x" + std::to_string(height) +
         ", not the size clip.json gives";

      return false;
   }

   bool sixteen_bit_samples = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBALE;
   bool eight_bit_texture = texture.pixelFormat == MTLPixelFormatBGRA8Unorm
      || texture.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;

   CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);

   if (sixteen_bit_samples && eight_bit_texture) {
      static thread_local std::vector<uint8_t> rounded;
      round_to_bgra8(static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(buffer)),
                     CVPixelBufferGetBytesPerRow(buffer), width, height, rounded);
      CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
      [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
                 mipmapLevel:0
                   withBytes:rounded.data()
                 bytesPerRow:width * 4];

      return true;
   }

   [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
              mipmapLevel:0
                withBytes:CVPixelBufferGetBaseAddress(buffer)
              bytesPerRow:CVPixelBufferGetBytesPerRow(buffer)];
   CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);

   return true;
}

bool ps_clip_render(PSClipGpu &gpu, const PSClip &clip, uint32_t index, bool effects, bool priming, double max_frame_ms,
                    bool &encoded, std::string &problem) {
   const PSClipFrame &frame = clip.frames[index];
   bool depth_valid = (frame.flags & kPSClipFrameDepthValid) != 0;
   bool scales = gpu.scale != nil && !priming;

   encoded = false;

   if (!effects && !scales) {
      return true;
   }

   id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];

   if (effects) {
      if (depth_valid) {
         id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];
         [encoder setComputePipelineState:gpu.unpack_depth];
         [encoder setTexture:gpu.depth_codes atIndex:0];
         [encoder setTexture:gpu.depth atIndex:1];
         [encoder dispatchThreads:MTLSizeMake(gpu.depth.width, gpu.depth.height, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
         [encoder endEncoding];
      }

      PSFXFrameClock clock = ps_export_frame_clock(clip, index);
      clock.frame_time_ms = priming ? 0.0 : clock.frame_time_ms;
      ps_fx_set_frame_clock(clock);

      PSFXClipPlanes planes = {frame.near_plane, frame.far_plane};
      encoded = ps_fx_render(command_buffer, PSFXStage::after_ui, gpu.scene, depth_valid ? gpu.depth : nil, planes,
                             ++gpu.epoch);
   }

   if (scales) {
      [gpu.scale encodeToCommandBuffer:command_buffer sourceTexture:gpu.scene destinationTexture:gpu.scaled];
   }

   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   double gpu_ms = (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1000.0;
   bool failed = command_buffer.status == MTLCommandBufferStatusError;
   bool too_slow = max_frame_ms > 0.0 && gpu_ms > max_frame_ms;

   if (failed || too_slow) {
      char text[256];
      snprintf(text, sizeof(text), "stopped at frame %u: %s (%.1f ms on the GPU)", index,
               failed ? command_buffer.error.localizedDescription.UTF8String : "a frame was too slow", gpu_ms);
      problem = text;

      return false;
   }

   return true;
}

bool ps_clip_effects_settled(bool encoded, bool needs_depth, id<MTLDevice> device, size_t &ready) {
   PSFXRuntimeSummary summary = ps_fx_summary();
   bool pending = summary.compiling_count > 0;

   ready = 0;

   for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
      if (!technique.enabled) {
         continue;
      }

      bool built = technique.status == PSFXEffectStatus::ready;
      bool finished = built || technique.status == PSFXEffectStatus::failed;

      ready += built ? 1 : 0;
      pending = pending || !finished;
   }

   if (pending || (needs_depth && !ps_fx_depth_ready(device))) {
      return false;
   }

   return ready == 0 || (encoded && summary.techniques_last_frame == ready);
}
