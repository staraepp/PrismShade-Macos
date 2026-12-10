#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <os/lock.h>
#include <vector>

#include "PSDiagnostics.h"
#include "PSNeuralEffect.h"
#include "PSNeuralPolicy.h"
#include "PSNeuralWeights.h"

namespace {

// Must stay field-for-field identical with PSNeuralUniforms in PSNeural.metal.
struct Uniforms {
   float cameraToWorld[12];
   float previousWorldToView[12];
   float projection[4];
   float previousProjection[4];
   float material[4];
   float temporal[4];
   uint32_t sizes[4];
   uint32_t flags[4];
};

static_assert(sizeof(Uniforms) == 192, "the neural kernels read a 192-byte uniform block");

constexpr uint32_t kStatWords = 8;
constexpr uint32_t kGpuErrorLimit = 3;

const char *const kLogPath = "/tmp/prismshade_scene.txt";

void diag(const char *line) {
   ps_diag_write(kLogPath, line);
}

bool packed_weights_match() {
   unsigned char digest[CC_SHA256_DIGEST_LENGTH];
   char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
   CC_SHA256(kPSNeuralWeights, sizeof(kPSNeuralWeights), digest);
   for (unsigned index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
      std::snprintf(hex + index * 2, 3, "%02x", digest[index]);
   }

   return std::strcmp(hex, kPSNeuralPackedSHA256) == 0;
}

id<MTLTexture> make_texture(id<MTLDevice> device, NSUInteger width, NSUInteger height,
                            MTLPixelFormat format) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                         width:width
                                                        height:height
                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
   descriptor.storageMode = MTLStorageModePrivate;
   return [device newTextureWithDescriptor:descriptor];
}

id<MTLTexture> make_white_texture(id<MTLDevice> device) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                         width:1
                                                        height:1
                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = MTLStorageModeShared;
   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
   _Float16 white[4] = {1.0f, 1.0f, 1.0f, 1.0f};
   [texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
              mipmapLevel:0
                withBytes:white
              bytesPerRow:sizeof(white)];
   return texture;
}

id<MTLComputePipelineState> make_pipeline(id<MTLDevice> device, id<MTLLibrary> library,
                                          NSString *name) {
   id<MTLFunction> function = [library newFunctionWithName:name];
   if (function == nil) {
      return nil;
   }
   NSError *error = nil;
   id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function
                                                                               error:&error];
   if (pipeline == nil) {
      char line[320];
      std::snprintf(line, sizeof(line), "NEURAL pipeline %s failed: %s", name.UTF8String,
                    error != nil ? error.localizedDescription.UTF8String : "unknown error");
      diag(line);
   }
   return pipeline;
}

void camera_inverse(const PSFrameCamera &camera, float *inverse) {
   const float *view = camera.worldToView;
   std::memset(inverse, 0, sizeof(float) * 12);
   for (int row = 0; row < 3; row++) {
      inverse[row * 4 + 0] = view[row];
      inverse[row * 4 + 1] = view[4 + row];
      inverse[row * 4 + 2] = view[8 + row];
      inverse[row * 4 + 3] = -(view[row] * view[3] + view[4 + row] * view[7]
                               + view[8 + row] * view[11]);
   }
}

void camera_projection(const PSFrameCamera &camera, float near_plane, float far_plane,
                       float aspect, float *projection) {
   float tan_half = std::tan(camera.verticalFovRadians * 0.5f);
   projection[0] = tan_half * aspect;
   projection[1] = tan_half;
   projection[2] = near_plane;
   projection[3] = far_plane;
}

float matrix_delta(const float *left, const float *right) {
   float delta = 0.0f;
   for (int index = 0; index < 12; index++) {
      delta = std::max(delta, std::fabs(left[index] - right[index]));
   }
   return delta;
}

struct Impl {
   id<MTLDevice> device = nil;
   id<MTLComputePipelineState> prepare = nil;
   id<MTLComputePipelineState> infer = nil;
   id<MTLComputePipelineState> stabilize = nil;
   id<MTLBuffer> weights = nil;
   id<MTLTexture> white = nil;

   id<MTLTexture> correction = nil;
   id<MTLTexture> stable = nil;
   id<MTLTexture> previous = nil;
   id<MTLTexture> depth = nil;
   id<MTLTexture> previousDepth = nil;
   id<MTLBuffer> features = nil;
   NSUInteger width = 0;
   NSUInteger height = 0;

   unsigned int last_token = UINT_MAX;
   uint64_t cadence_frame = 0;
   uint64_t serial = 0;
   uint64_t encoded = 0;
   std::atomic<uint64_t> generation{0};
   std::atomic<bool> history_ready{false};
   std::atomic<bool> reset_requested{false};
   PSFrameCamera previous_camera = {};
   float previous_projection[4] = {};
   bool has_previous_camera = false;

   os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
   std::vector<id<MTLBuffer>> stats_free;
   std::vector<id<MTLCounterSampleBuffer>> timing_free;
   bool timing_unavailable = false;
   MTLTimestamp calibration_cpu = 0;
   MTLTimestamp calibration_gpu = 0;
   ps_neural::AdaptivePolicy policy;
   std::atomic<float> average_ms{0.0f};
   std::atomic<float> grade_average_ms{0.0f};
   std::atomic<bool> failed{false};
   std::atomic<uint32_t> gpu_errors{0};
};

void prepare_targets(Impl &impl, NSUInteger width, NSUInteger height) {
   bool dimensions_match = impl.width == width && impl.height == height;
   bool targets_exist = impl.correction != nil && impl.stable != nil && impl.previous != nil;
   targets_exist = targets_exist && impl.depth != nil && impl.previousDepth != nil;
   targets_exist = targets_exist && impl.features != nil;
   if (dimensions_match && targets_exist) {
      return;
   }

   impl.generation.fetch_add(1);
   impl.correction = make_texture(impl.device, width, height, MTLPixelFormatRGBA16Float);
   impl.stable = make_texture(impl.device, width, height, MTLPixelFormatRGBA16Float);
   impl.previous = make_texture(impl.device, width, height, MTLPixelFormatRGBA16Float);
   impl.depth = make_texture(impl.device, width, height, MTLPixelFormatR32Float);
   impl.previousDepth = make_texture(impl.device, width, height, MTLPixelFormatR32Float);
   impl.features = [impl.device newBufferWithLength:width * height * 16 * sizeof(float)
                                            options:MTLResourceStorageModePrivate];
   impl.width = width;
   impl.height = height;
   impl.last_token = UINT_MAX;
   impl.cadence_frame = 0;
   impl.history_ready.store(false);
   impl.has_previous_camera = false;

   char line[160];
   std::snprintf(line, sizeof(line), "NEURAL target %lux%lu", (unsigned long)width, (unsigned long)height);
   diag(line);
}

id<MTLBuffer> acquire_stats(Impl &impl) {
   id<MTLBuffer> buffer = nil;
   os_unfair_lock_lock(&impl.lock);
   if (!impl.stats_free.empty()) {
      buffer = impl.stats_free.back();
      impl.stats_free.pop_back();
   }
   os_unfair_lock_unlock(&impl.lock);
   if (buffer == nil) {
      buffer = [impl.device newBufferWithLength:kStatWords * sizeof(uint32_t)
                                       options:MTLResourceStorageModeShared];
   }
   if (buffer != nil) {
      std::memset(buffer.contents, 0, kStatWords * sizeof(uint32_t));
   }
   return buffer;
}

void release_stats(Impl &impl, id<MTLBuffer> buffer) {
   if (buffer == nil) {
      return;
   }
   os_unfair_lock_lock(&impl.lock);
   if (impl.stats_free.size() < 8) {
      impl.stats_free.push_back(buffer);
   }
   os_unfair_lock_unlock(&impl.lock);
}

id<MTLCounterSampleBuffer> acquire_timing(Impl &impl) {
   if (impl.timing_unavailable) {
      return nil;
   }
   id<MTLCounterSampleBuffer> buffer = nil;
   os_unfair_lock_lock(&impl.lock);
   if (!impl.timing_free.empty()) {
      buffer = impl.timing_free.back();
      impl.timing_free.pop_back();
   }
   os_unfair_lock_unlock(&impl.lock);
   if (buffer != nil) {
      return buffer;
   }

   id<MTLCounterSet> timestamp_set = nil;
   for (id<MTLCounterSet> candidate in impl.device.counterSets) {
      if ([candidate.name isEqualToString:MTLCommonCounterSetTimestamp]) {
         timestamp_set = candidate;
         break;
      }
   }
   bool can_sample = timestamp_set != nil
      && [impl.device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary];
   if (!can_sample) {
      impl.timing_unavailable = true;
      return nil;
   }
   MTLCounterSampleBufferDescriptor *descriptor = [[MTLCounterSampleBufferDescriptor alloc] init];
   descriptor.counterSet = timestamp_set;
   descriptor.storageMode = MTLStorageModeShared;
   descriptor.sampleCount = 2;
   buffer = [impl.device newCounterSampleBufferWithDescriptor:descriptor error:nil];
   if (buffer == nil) {
      impl.timing_unavailable = true;
   } else if (impl.calibration_cpu == 0) {
      [impl.device sampleTimestamps:&impl.calibration_cpu gpuTimestamp:&impl.calibration_gpu];
   }
   return buffer;
}

void release_timing(Impl &impl, id<MTLCounterSampleBuffer> buffer) {
   if (buffer == nil) {
      return;
   }
   os_unfair_lock_lock(&impl.lock);
   if (impl.timing_free.size() < 8) {
      impl.timing_free.push_back(buffer);
   }
   os_unfair_lock_unlock(&impl.lock);
}

float timed_milliseconds(Impl &impl, id<MTLCounterSampleBuffer> buffer) {
   NSData *data = [buffer resolveCounterRange:NSMakeRange(0, 2)];
   if (data == nil || data.length < 2 * sizeof(MTLCounterResultTimestamp)) {
      return -1.0f;
   }
   const MTLCounterResultTimestamp *samples = static_cast<const MTLCounterResultTimestamp *>(data.bytes);
   if (samples[0].timestamp == MTLCounterErrorValue || samples[1].timestamp == MTLCounterErrorValue
       || samples[1].timestamp < samples[0].timestamp) {
      return -1.0f;
   }
   MTLTimestamp cpu_now = 0;
   MTLTimestamp gpu_now = 0;
   [impl.device sampleTimestamps:&cpu_now gpuTimestamp:&gpu_now];
   double cpu_span = static_cast<double>(cpu_now - impl.calibration_cpu);
   double gpu_span = static_cast<double>(gpu_now - impl.calibration_gpu);
   if (gpu_span <= 0.0 || cpu_span < 5.0e7) {
      return -1.0f;
   }
   double nanoseconds = static_cast<double>(samples[1].timestamp - samples[0].timestamp)
      * cpu_span / gpu_span;
   return static_cast<float>(nanoseconds / 1.0e6);
}

} // namespace

struct PSNeuralEffect {
   std::shared_ptr<Impl> impl;
};

PSNeuralEffect *ps_neural_effect_create(id<MTLDevice> device, id<MTLLibrary> library) {
   if (device == nil || library == nil || !packed_weights_match()) {
      diag("NEURAL model or shader library unavailable");
      return nullptr;
   }

   auto effect = new PSNeuralEffect();
   effect->impl = std::make_shared<Impl>();
   Impl &impl = *effect->impl;
   impl.device = device;
   impl.prepare = make_pipeline(device, library, @"ps_neural_prepare");
   impl.infer = make_pipeline(device, library, @"ps_neural_infer");
   impl.stabilize = make_pipeline(device, library, @"ps_neural_stabilize");
   if (impl.prepare == nil || impl.infer == nil || impl.stabilize == nil) {
      delete effect;
      return nullptr;
   }

   impl.weights = [device newBufferWithBytes:kPSNeuralWeights
                                      length:sizeof(kPSNeuralWeights)
                                     options:MTLResourceStorageModeShared];
   impl.white = make_white_texture(device);
   if (impl.weights == nil || impl.white == nil) {
      delete effect;
      return nullptr;
   }

   char line[256];
   std::snprintf(line, sizeof(line), "NEURAL model loaded sha256=%s hidden=%u weights=%u",
                 kPSNeuralSourceSHA256, kPSNeuralHiddenChannels, kPSNeuralWeightCount);
   diag(line);
   return effect;
}

void ps_neural_effect_destroy(PSNeuralEffect *effect) {
   delete effect;
}

void ps_neural_effect_reset(PSNeuralEffect *effect) {
   if (effect == nullptr) {
      return;
   }
   Impl &impl = *effect->impl;
   impl.generation.fetch_add(1);
   impl.correction = nil;
   impl.stable = nil;
   impl.previous = nil;
   impl.depth = nil;
   impl.previousDepth = nil;
   impl.features = nil;
   impl.width = 0;
   impl.height = 0;
   impl.last_token = UINT_MAX;
   impl.cadence_frame = 0;
   impl.history_ready.store(false);
   impl.has_previous_camera = false;
   impl.reset_requested.store(false);
   impl.average_ms.store(0.0f);
   impl.grade_average_ms.store(0.0f);
   os_unfair_lock_lock(&impl.lock);
   impl.policy = ps_neural::AdaptivePolicy();
   os_unfair_lock_unlock(&impl.lock);
}

PSNeuralOutput ps_neural_effect_encode(PSNeuralEffect *effect,
                                       id<MTLCommandBuffer> command_buffer,
                                       id<MTLTexture> source,
                                       id<MTLTexture> depth,
                                       id<MTLTexture> visibility,
                                       NSUInteger scene_width,
                                       NSUInteger scene_height,
                                       BOOL depth_usable,
                                       unsigned int present_token,
                                       const PSFrameCamera *camera,
                                       const PSParams *params) {
   PSNeuralOutput output = {};
   bool arguments_valid = effect != nullptr && command_buffer != nil && source != nil;
   arguments_valid = arguments_valid && depth != nil && params != nullptr && scene_width > 0 && scene_height > 0;
   if (!arguments_valid) {
      return output;
   }

   bool dimensions_valid = scene_width <= UINT32_MAX && scene_height <= UINT32_MAX;
   dimensions_valid = dimensions_valid && scene_width <= UINT32_MAX / 16 / scene_height;
   if (!dimensions_valid) {
      return output;
   }

   Impl &impl = *effect->impl;
   bool enabled = params->enabled >= 0.5f && params->neuralEnabled >= 0.5f;
   bool camera_valid = camera != nullptr && camera->valid;
   if (!enabled || !depth_usable || !camera_valid || impl.failed.load()) {
      ps_neural_effect_reset(effect);
      return output;
   }

   bool adaptive = params->neuralAdaptive >= 0.5f;
   int bucket = 1;
   int frequency = 1;
   os_unfair_lock_lock(&impl.lock);
   if (adaptive) {
      bucket = impl.policy.bucket();
      frequency = impl.policy.frequency();
   }
   os_unfair_lock_unlock(&impl.lock);
   if (!adaptive) {
      float requested_frequency = std::isfinite(params->neuralFrequency)
         ? std::clamp(params->neuralFrequency, 1.0f, 3.0f) : 1.0f;
      frequency = static_cast<int>(std::round(requested_frequency));
   }

   float scale = adaptive ? (bucket == 0 ? 0.333333f : (bucket == 1 ? 0.5f : 0.666667f))
                          : std::clamp(params->neuralRenderScale, 0.25f, 1.0f);
   NSUInteger width = std::max<NSUInteger>(1, static_cast<NSUInteger>(static_cast<float>(scene_width) * scale + 0.5f));
   NSUInteger height = std::max<NSUInteger>(1, static_cast<NSUInteger>(static_cast<float>(scene_height) * scale + 0.5f));
   prepare_targets(impl, width, height);
   if (impl.correction == nil || impl.stable == nil || impl.previous == nil || impl.depth == nil
       || impl.previousDepth == nil || impl.features == nil) {
      return output;
   }

   if (impl.reset_requested.exchange(false)) {
      impl.history_ready.store(false);
   }

   if (impl.encoded > 0 && impl.last_token == present_token && impl.correction != nil) {
      output.active = YES;
      output.correction = impl.previous != nil ? impl.previous : impl.correction;
      output.width = width;
      output.height = height;
      return output;
   }

   float inverse[12];
   camera_inverse(*camera, inverse);
   float matrix_change = impl.has_previous_camera ? matrix_delta(camera->worldToView, impl.previous_camera.worldToView) : 1.0f;
   float position_delta = 0.0f;
   if (impl.has_previous_camera) {
      float previous_inverse[12];
      camera_inverse(impl.previous_camera, previous_inverse);
      position_delta = std::sqrt((inverse[3] - previous_inverse[3]) * (inverse[3] - previous_inverse[3])
                                 + (inverse[7] - previous_inverse[7]) * (inverse[7] - previous_inverse[7])
                                 + (inverse[11] - previous_inverse[11]) * (inverse[11] - previous_inverse[11]));
   }
   bool camera_moving = matrix_change > 1.0e-4f;
   bool camera_cut = !impl.has_previous_camera || position_delta > 0.3f || matrix_change > 0.1f;
   bool history_valid = impl.history_ready.load() && impl.has_previous_camera && !camera_cut;
   uint64_t cadence_frame = impl.cadence_frame++;
   bool infer = camera_moving || !history_valid
      || cadence_frame % static_cast<uint64_t>(frequency) == 0;

   if (!infer) {
      output.active = impl.previous != nil;
      output.correction = impl.previous;
      output.width = width;
      output.height = height;
      impl.last_token = present_token;
      return output;
   }

   float near_plane = std::max(camera->nearPlane, 1.0e-3f);
   float far_plane = std::max(params->depthFar, near_plane + 1.0f);
   float aspect = static_cast<float>(scene_width) / std::max(static_cast<float>(scene_height), 1.0f);
   Uniforms uniforms = {};
   std::memcpy(uniforms.cameraToWorld, inverse, sizeof(inverse));
   if (history_valid) {
      std::memcpy(uniforms.previousWorldToView, impl.previous_camera.worldToView,
                  sizeof(impl.previous_camera.worldToView));
      std::memcpy(uniforms.previousProjection, impl.previous_projection, sizeof(impl.previous_projection));
   }
   camera_projection(*camera, near_plane, far_plane, aspect, uniforms.projection);
   uniforms.material[0] = params->neuralRoughness;
   uniforms.material[1] = params->neuralMetallic;
   uniforms.material[2] = 1.0f;
   uniforms.material[3] = params->neuralStrictRange;
   uniforms.temporal[0] = std::clamp(params->neuralHistoryWeight, 0.0f, 0.95f);
   uniforms.temporal[1] = camera_moving ? 1.0f : 0.0f;
   uniforms.temporal[2] = history_valid ? 0.0f : 1.0f;
   uniforms.temporal[3] = params->neuralDebugView;
   uniforms.sizes[0] = static_cast<uint32_t>(width);
   uniforms.sizes[1] = static_cast<uint32_t>(height);
   uniforms.sizes[2] = static_cast<uint32_t>(scene_width);
   uniforms.sizes[3] = static_cast<uint32_t>(scene_height);
   uniforms.flags[0] = history_valid ? 1u : 0u;
   uniforms.flags[1] = visibility != nil ? 1u : 0u;
   uniforms.flags[2] = 1u;
   uniforms.flags[3] = params->sqrtEncoded >= 0.5f ? 1u : 0u;

   id<MTLBuffer> stats = acquire_stats(impl);
   if (stats == nil) {
      diag("NEURAL diagnostic buffer allocation failed");
      return output;
   }

   id<MTLCounterSampleBuffer> timing = acquire_timing(impl);
   MTLComputePassDescriptor *pass = [MTLComputePassDescriptor computePassDescriptor];
   if (timing != nil) {
      pass.sampleBufferAttachments[0].sampleBuffer = timing;
      pass.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0;
      pass.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1;
   }
   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoderWithDescriptor:pass];
   if (encoder == nil) {
      release_timing(impl, timing);
      release_stats(impl, stats);
      return output;
   }

   encoder.label = @"trained neural lighting";

   [encoder setComputePipelineState:impl.prepare];
   [encoder setTexture:source atIndex:0];
   [encoder setTexture:depth atIndex:1];
   [encoder setTexture:visibility != nil ? visibility : impl.white atIndex:2];
   [encoder setTexture:impl.depth atIndex:3];
   [encoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];
   [encoder setBuffer:impl.features offset:0 atIndex:1];
   [encoder setBuffer:stats offset:0 atIndex:2];
   [encoder dispatchThreads:MTLSizeMake(width, height, 1)
    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

   [encoder setComputePipelineState:impl.infer];
   [encoder setBuffer:impl.features offset:0 atIndex:0];
   [encoder setBuffer:impl.weights offset:0 atIndex:1];
   [encoder setTexture:impl.correction atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(width, height, 1)
    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

   id<MTLTexture> result = impl.correction;
   if (params->neuralTemporal >= 0.5f) {
      [encoder setComputePipelineState:impl.stabilize];
      [encoder setTexture:impl.correction atIndex:0];
      [encoder setTexture:history_valid ? impl.previous : impl.correction atIndex:1];
      [encoder setTexture:impl.depth atIndex:2];
      [encoder setTexture:history_valid ? impl.previousDepth : impl.depth atIndex:3];
      [encoder setTexture:impl.stable atIndex:4];
      [encoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];
      [encoder dispatchThreads:MTLSizeMake(width, height, 1)
       threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
      result = impl.stable;
   }
   [encoder endEncoding];

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:result
              sourceSlice:0
               sourceLevel:0
              sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(width, height, 1)
               toTexture:impl.previous
        destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
   [blit copyFromTexture:impl.depth
              sourceSlice:0
               sourceLevel:0
              sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(width, height, 1)
               toTexture:impl.previousDepth
        destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
   [blit endEncoding];

   impl.previous_camera = *camera;
   camera_projection(*camera, near_plane, far_plane, aspect, impl.previous_projection);
   impl.has_previous_camera = true;
   impl.history_ready.store(true);
   impl.last_token = present_token;
   impl.serial++;
   impl.encoded++;

   uint64_t submission_generation = impl.generation.load();
   uint64_t submission_serial = impl.serial;
   uint64_t submission_encoded = impl.encoded;
   float camera_x = inverse[3];
   float camera_y = inverse[7];
   float camera_z = inverse[11];
   std::shared_ptr<Impl> retained = effect->impl;
   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      Impl &completed = *retained;
      if (completed.generation.load() != submission_generation) {
         if (timing != nil) {
            release_timing(completed, timing);
         }
         release_stats(completed, stats);
         return;
      }

      if (finished.status == MTLCommandBufferStatusError) {
         uint32_t errors = completed.gpu_errors.fetch_add(1) + 1;
         completed.history_ready.store(false);
         char line[240];
         std::snprintf(line, sizeof(line), "NEURAL command buffer failed errors=%u: %s", errors,
                       finished.error != nil ? finished.error.localizedDescription.UTF8String : "unknown error");
         diag(line);
         if (errors >= kGpuErrorLimit) {
            completed.failed.store(true);
         }
      }

      float milliseconds = timing != nil ? timed_milliseconds(completed, timing) : -1.0f;
      float grade_milliseconds = -1.0f;
      if (finished.status == MTLCommandBufferStatusCompleted
          && finished.GPUEndTime > finished.GPUStartTime) {
         grade_milliseconds = static_cast<float>((finished.GPUEndTime - finished.GPUStartTime) * 1000.0);
      }

      if (milliseconds >= 0.0f) {
         float previous = completed.average_ms.load();
         completed.average_ms.store(previous <= 0.0f ? milliseconds : previous + (milliseconds - previous) * 0.1f);
      }
      if (grade_milliseconds >= 0.0f) {
         float previous_grade = completed.grade_average_ms.load();
         completed.grade_average_ms.store(previous_grade <= 0.0f ? grade_milliseconds
            : previous_grade + (grade_milliseconds - previous_grade) * 0.1f);
         if (adaptive) {
            os_unfair_lock_lock(&completed.lock);
            bool changed = completed.policy.observe(submission_serial, grade_milliseconds, true, true, true);
            os_unfair_lock_unlock(&completed.lock);
            if (changed) {
               completed.reset_requested.store(true);
            }
         }
      }

      if (timing != nil) {
         release_timing(completed, timing);
      }

      if (submission_encoded <= 3 || submission_encoded % 300 == 0) {
         const uint32_t *counts = static_cast<const uint32_t *>(stats.contents);
         char line[512];
         std::snprintf(line, sizeof(line),
                       "NEURAL frame=%llu target=%lux%lu frequency=%d valid=%u rejected=%u sky=%u "
                       "rejectPos=%u rejectAlbedo=%u rejectMaterial=%u rejectVector=%u "
                       "camera=%.2f,%.2f,%.2f near=%.3f far=%.1f "
                       "gpu=%.2fms gpuAvg=%.2fms gradeGpu=%.2fms gradeAvg=%.2fms model=%s",
                       static_cast<unsigned long long>(submission_serial), (unsigned long)width,
                       (unsigned long)height, frequency,
                       counts[0], counts[1], counts[2], counts[3], counts[4], counts[5], counts[6],
                       camera_x, camera_y, camera_z,
                       near_plane, far_plane, milliseconds, completed.average_ms.load(),
                       grade_milliseconds, completed.grade_average_ms.load(), kPSNeuralSourceSHA256);
         diag(line);
      }
      release_stats(completed, stats);
   }];

   output.active = YES;
   output.correction = result;
   output.width = width;
   output.height = height;
   return output;
}
