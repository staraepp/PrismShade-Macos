#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <os/lock.h>
#include <vector>

#include "PSDiagnostics.h"
#include "PSRayReflections.h"
#include "PSRayScene.h"

namespace {

// Must stay field-for-field identical with RTUniforms in PSRayTrace.metal.
struct Uniforms {
   float view[4];
   float up[4];
   float shade0[4];
   float shade1[4];
   uint32_t sizes[4];
   uint32_t modes[4];
   uint32_t sampling[4];
};

static_assert(sizeof(Uniforms) == 112, "the trace kernels read a 112-byte uniform block");

constexpr uint32_t kStatWords = 16;
constexpr uint32_t kStatAgree = 0;
constexpr uint32_t kStatNearer = 1;
constexpr uint32_t kStatFarther = 2;
constexpr uint32_t kStatNone = 3;
constexpr uint32_t kStatChecked = 4;
constexpr uint32_t kStatHit = 5;
constexpr uint32_t kStatMiss = 6;
constexpr uint32_t kStatTilted = 7;
constexpr uint32_t kStatVisibleLuma = 8;
constexpr uint32_t kStatAlbedoLuma = 9;
constexpr uint32_t kStatGated = 10;
constexpr uint32_t kStatEligible = 11;

constexpr uint32_t kValidationCell = 4;
constexpr uint32_t kValidationMinimum = 24;
constexpr uint32_t kLightStep = 16;
constexpr float kFloorFacing = 0.8f;
constexpr float kOriginBiasBase = 0.04f;
constexpr float kOriginBiasScale = 0.003f;
constexpr float kAmbientShare = 0.55f;
constexpr float kDistanceFadeStart = 0.7f;

// The trace is steered to cost between these many milliseconds of GPU time by changing how many
// rays a frame casts, every kGovernorPeriod traces, unless the devs pinned the resolution.
constexpr float kBudgetHighMs = 2.4f;
constexpr float kBudgetLowMs = 1.4f;
constexpr uint64_t kGovernorPeriod = 20;
constexpr uint32_t kMinimumPixels = 40000;
constexpr uint32_t kMaximumPixels = 1000000;
constexpr uint32_t kStartingPixels = 150000;

// A trace this slow for this many in a row at the smallest size is not going to get cheaper.
constexpr float kBreakerMs = 8.0f;
constexpr uint32_t kBreakerTraces = 90;
constexpr uint32_t kGpuErrorLimit = 3;

constexpr float kLightScaleStart = 0.45f;
constexpr float kLightScaleFollow = 0.04f;
constexpr float kLightScaleMinimum = 0.04f;
constexpr float kLightScaleMaximum = 1.6f;

constexpr uint32_t kGhostMinimum = 8;
constexpr uint32_t kGhostRatio = 2;
constexpr uint32_t kGhostLogLimit = 3;
constexpr uint32_t kGhostLogTotal = 60;
constexpr uint32_t kGhostCeiling = 20000;
constexpr uint32_t kFlushStreak = 8;
constexpr uint32_t kStaleFrames = 3;

constexpr float kMinimumScale = 0.25f;
constexpr float kPi = 3.14159265358979f;

const char *const kLogPath = "/tmp/prismshade_geometry.txt";

void diag(const char *line) {
   ps_diag_write(kLogPath, line);
}

struct Impl {
   id<MTLDevice> device = nil;
   id<MTLComputePipelineState> trace = nil;
   id<MTLComputePipelineState> validate = nil;
   PSRayScene *scene = nullptr;

   id<MTLTexture> color = nil;
   id<MTLTexture> hit = nil;
   uint32_t width = 0;
   uint32_t height = 0;
   uint64_t color_frame = 0;

   os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
   std::vector<id<MTLBuffer>> stats_free;
   std::vector<id<MTLBuffer>> parts_free;
   std::vector<id<MTLCounterSampleBuffer>> timing_free;
   bool timing_unavailable = false;
   MTLTimestamp calibration_cpu = 0;
   MTLTimestamp calibration_gpu = 0;

   std::atomic<float> light_scale{kLightScaleStart};
   std::atomic<uint32_t> pixel_budget{kStartingPixels};
   std::atomic<float> gpu_average_ms{0.0f};
   std::atomic<bool> failed{false};
   std::atomic<bool> flush_requested{false};
   std::atomic<uint32_t> contradiction_streak{0};
   std::atomic<uint32_t> slow_streak{0};
   std::atomic<uint32_t> gpu_errors{0};
   std::atomic<uint32_t> last_gated{0};
   std::atomic<uint32_t> ghost_logs{0};
   std::atomic<uint64_t> governed{0};
   std::atomic<uint64_t> skips{0};
   std::atomic<uint32_t> skip_streak{0};

   PSRayReflectionReport report = {};
   bool have_report = false;
   uint64_t encoded = 0;

   ~Impl() {
      ps_ray_scene_destroy(scene);
   }
};

}

struct PSRayReflections {
   std::shared_ptr<Impl> impl;
};

namespace {

void note_skipped(Impl &impl, const char *reason, uint64_t frame) {
   impl.skips.fetch_add(1);

   if (impl.skip_streak.fetch_add(1) == 0) {
      char line[200];

      std::snprintf(line, sizeof(line), "RAYTRACE skipped frame=%llu reason=%s",
                    static_cast<unsigned long long>(frame), reason);
      diag(line);
   }
}

void note_traced(Impl &impl, uint64_t frame) {
   uint32_t streak = impl.skip_streak.exchange(0);

   if (streak >= 3) {
      char line[200];

      std::snprintf(line, sizeof(line), "RAYTRACE resumed frame=%llu after=%u frames",
                    static_cast<unsigned long long>(frame), streak);
      diag(line);
   }
}

id<MTLBuffer> acquire_shared(Impl &impl, std::vector<id<MTLBuffer>> &pool, NSUInteger length) {
   id<MTLBuffer> buffer = nil;

   os_unfair_lock_lock(&impl.lock);

   for (size_t index = 0; index < pool.size(); index += 1) {
      if (pool[index].length >= length) {
         buffer = pool[index];
         pool.erase(pool.begin() + static_cast<long>(index));

         break;
      }
   }

   os_unfair_lock_unlock(&impl.lock);

   if (buffer == nil) {
      buffer = [impl.device newBufferWithLength:std::max<NSUInteger>(length, 4096)
                                        options:MTLResourceStorageModeShared];
   }

   if (buffer != nil) {
      std::memset(buffer.contents, 0, length);
   }

   return buffer;
}

void release_shared(Impl &impl, std::vector<id<MTLBuffer>> &pool, id<MTLBuffer> buffer) {
   os_unfair_lock_lock(&impl.lock);

   if (pool.size() < 8) {
      pool.push_back(buffer);
   }

   os_unfair_lock_unlock(&impl.lock);
}

// Each trace counts into buffers of its own, because two traces can be in flight and a shared
// counter would be cleared under the first.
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

   NSError *error = nil;

   buffer = [impl.device newCounterSampleBufferWithDescriptor:descriptor error:&error];

   if (buffer == nil) {
      impl.timing_unavailable = true;
   } else if (impl.calibration_cpu == 0) {
      [impl.device sampleTimestamps:&impl.calibration_cpu gpuTimestamp:&impl.calibration_gpu];
   }

   return buffer;
}

void release_timing(Impl &impl, id<MTLCounterSampleBuffer> buffer) {
   os_unfair_lock_lock(&impl.lock);

   if (impl.timing_free.size() < 8) {
      impl.timing_free.push_back(buffer);
   }

   os_unfair_lock_unlock(&impl.lock);
}

// Milliseconds between the two timestamps, from the ratio of CPU time to GPU ticks measured
// since the first sample buffer was made; negative when it cannot be told.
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

   double nanoseconds = static_cast<double>(samples[1].timestamp - samples[0].timestamp) * cpu_span / gpu_span;

   return static_cast<float>(nanoseconds / 1.0e6);
}

bool ensure_targets(Impl &impl, uint32_t width, uint32_t height) {
   if (impl.color != nil && impl.hit != nil && impl.width == width && impl.height == height) {
      return true;
   }

   MTLTextureDescriptor *color_descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                         width:width
                                                        height:height
                                                     mipmapped:NO];
   MTLTextureDescriptor *hit_descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                         width:width
                                                        height:height
                                                     mipmapped:NO];

   color_descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
   color_descriptor.storageMode = MTLStorageModePrivate;
   hit_descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
   hit_descriptor.storageMode = MTLStorageModePrivate;

   impl.color = [impl.device newTextureWithDescriptor:color_descriptor];
   impl.hit = [impl.device newTextureWithDescriptor:hit_descriptor];
   impl.color.label = @"ray traced reflections color";
   impl.hit.label = @"ray traced reflections hit depth";
   impl.width = width;
   impl.height = height;
   impl.color_frame = 0;

   return impl.color != nil && impl.hit != nil;
}

void target_size(uint32_t source_width, uint32_t source_height, float scale, uint32_t *out_width,
                 uint32_t *out_height) {
   float clamped = std::min(std::max(scale, 0.1f), 1.0f);

   *out_width = std::max<uint32_t>(static_cast<uint32_t>(static_cast<float>(source_width) * clamped + 0.5f), 1);
   *out_height = std::max<uint32_t>(static_cast<uint32_t>(static_cast<float>(source_height) * clamped + 0.5f), 1);
}

float chosen_scale(Impl &impl, const PSParams &params, uint32_t source_width, uint32_t source_height) {
   if (params.rtResolution > 0.0f) {
      return std::min(std::max(params.rtResolution, kMinimumScale), 1.0f);
   }

   float pixels = static_cast<float>(source_width) * static_cast<float>(source_height);
   float budget_scale = std::sqrt(static_cast<float>(impl.pixel_budget.load()) / std::max(pixels, 1.0f));

   return std::min(budget_scale, 1.0f);
}

void fill_uniforms(const Impl &impl, const PSRayFrame &frame, const PSParams &params, uint32_t target_width,
                   uint32_t target_height, uint32_t source_width, uint32_t source_height,
                   uint32_t instance_count, Uniforms *uniforms) {
   std::memset(uniforms, 0, sizeof(*uniforms));

   float aspect = static_cast<float>(source_width) / std::max(static_cast<float>(source_height), 1.0f);
   float half_fov = std::min(std::max(params.aoFov, 10.0f), 179.0f) * 0.5f * (kPi / 180.0f);
   float tan_half = std::tan(half_fov);
   float far_plane = std::max(params.depthFar, params.depthNear + 1.0f);

   uniforms->view[0] = tan_half * aspect;
   uniforms->view[1] = tan_half;
   uniforms->view[2] = std::max(params.depthNear, 1.0e-3f);
   uniforms->view[3] = std::max(params.rtMaxDistance, 1.0f);

   std::memcpy(uniforms->up, frame.camera.upInView, 3 * sizeof(float));
   uniforms->up[3] = kFloorFacing;

   uniforms->shade0[0] = kOriginBiasBase;
   uniforms->shade0[1] = kOriginBiasScale;
   uniforms->shade0[2] = kAmbientShare;
   uniforms->shade0[3] = impl.light_scale.load();

   uniforms->shade1[0] = std::max(params.rtLighting, 0.0f);
   uniforms->shade1[1] = std::min(std::max(params.rtVisibleTolerance, 0.005f), 0.5f);
   uniforms->shade1[2] = kDistanceFadeStart;
   uniforms->shade1[3] = far_plane;

   uniforms->sizes[0] = target_width;
   uniforms->sizes[1] = target_height;
   uniforms->sizes[2] = source_width;
   uniforms->sizes[3] = source_height;

   uniforms->modes[0] = params.rtMode >= 1.5f ? 2 : 1;
   uniforms->modes[1] = params.rtSurfaces >= 0.5f ? 0 : 1;
   uniforms->modes[2] = static_cast<uint32_t>(std::max(params.rtDebugView, 0.0f));
   uniforms->modes[3] = instance_count;

   uniforms->sampling[0] = kValidationCell;
   uniforms->sampling[1] = kValidationMinimum;
   uniforms->sampling[2] = kLightStep;
}

// Parts the depth buffer shows are not there are set aside, and parts that were set aside and are
// shown again are brought back, from the per-part counts the validation kernel left.
void judge_parts(Impl &impl, const std::vector<uint64_t> &keys, const uint32_t *counters,
                 uint64_t frame_number, uint32_t *worst_nearer, size_t *ghost_total) {
   uint32_t changes = 0;

   *worst_nearer = 0;

   for (size_t index = 0; index < keys.size(); index += 1) {
      if (keys[index] == 0) {
         continue;
      }

      uint32_t agreeing = counters[index * 2];
      uint32_t nearer = counters[index * 2 + 1];
      bool absent = nearer >= kGhostMinimum && nearer > agreeing * kGhostRatio;
      bool present = agreeing >= kGhostMinimum && agreeing > nearer * kGhostRatio;

      *worst_nearer = std::max(*worst_nearer, nearer);

      if (!absent && !present) {
         continue;
      }

      if (!ps_ray_scene_set_ghost(impl.scene, keys[index], absent)) {
         continue;
      }

      changes += 1;

      if (changes <= kGhostLogLimit && impl.ghost_logs.fetch_add(1) < kGhostLogTotal) {
         char line[200];

         std::snprintf(line, sizeof(line), "RAYTRACE part %s frame=%llu key=%llx nearer=%u agree=%u",
                       absent ? "set aside" : "shown again", static_cast<unsigned long long>(frame_number),
                       static_cast<unsigned long long>(keys[index]), nearer, agreeing);
         diag(line);
      }
   }

   *ghost_total = ps_ray_scene_ghost_count(impl.scene);

   if (*ghost_total > kGhostCeiling) {
      ps_ray_scene_clear_ghosts(impl.scene);
      *ghost_total = 0;
   }
}

void complete_trace(const std::shared_ptr<Impl> &impl_pointer, id<MTLCommandBuffer> finished,
                    id<MTLBuffer> stats, id<MTLBuffer> parts, id<MTLCounterSampleBuffer> timing,
                    const std::vector<uint64_t> &keys, const PSRayStats &scene_stats, uint64_t frame_number,
                    uint32_t target_width, uint32_t target_height, bool ghost_filter, bool report_line) {
   Impl &impl = *impl_pointer;

   if (finished.status == MTLCommandBufferStatusError) {
      uint32_t errors = impl.gpu_errors.fetch_add(1) + 1;
      char line[200];

      std::snprintf(line, sizeof(line), "RAYTRACE command buffer failed frame=%llu errors=%u: %s",
                    static_cast<unsigned long long>(frame_number), errors,
                    finished.error.localizedDescription.UTF8String);
      diag(line);

      if (errors >= kGpuErrorLimit && !impl.failed.exchange(true)) {
         diag("RAYTRACE turned off after repeated GPU errors, reflections stay screen space");
      }

      if (timing != nil) {
         release_timing(impl, timing);
      }

      release_shared(impl, impl.stats_free, stats);
      release_shared(impl, impl.parts_free, parts);

      return;
   }

   const uint32_t *words = static_cast<const uint32_t *>(stats.contents);
   const uint32_t *counters = static_cast<const uint32_t *>(parts.contents);
   uint32_t worst_nearer = 0;
   size_t ghost_total = ps_ray_scene_ghost_count(impl.scene);

   if (ghost_filter) {
      judge_parts(impl, keys, counters, frame_number, &worst_nearer, &ghost_total);
   } else if (ghost_total != 0) {
      ps_ray_scene_clear_ghosts(impl.scene);
      ghost_total = 0;
   }

   // Geometry in front of the surfaces the game drew means remembered parts that are no longer
   // there, as when the level has changed, so the memory is dropped and learned afresh.
   bool contradicted = words[kStatChecked] >= kValidationMinimum
      && words[kStatNearer] * 100 > words[kStatChecked] * 30;

   if (!contradicted) {
      impl.contradiction_streak.store(0);
   } else if (impl.contradiction_streak.fetch_add(1) + 1 >= kFlushStreak) {
      impl.contradiction_streak.store(0);
      impl.flush_requested.store(true);

      char line[200];

      std::snprintf(line, sizeof(line), "RAYTRACE memory dropped frame=%llu nearer=%u sampled=%u",
                    static_cast<unsigned long long>(frame_number), words[kStatNearer], words[kStatChecked]);
      diag(line);
   }

   uint32_t gated_now = words[kStatGated] != 0 ? 1 : 0;

   if (impl.last_gated.exchange(gated_now) != gated_now) {
      char line[220];

      std::snprintf(line, sizeof(line), "RAYTRACE gate %s frame=%llu agree=%u/%u none=%u nearer=%u ghosts=%zu",
                    gated_now != 0 ? "closed" : "open", static_cast<unsigned long long>(frame_number),
                    words[kStatAgree], words[kStatChecked], words[kStatNone], words[kStatNearer], ghost_total);
      diag(line);
   }

   float trace_ms = -1.0f;

   if (timing != nil) {
      trace_ms = timed_milliseconds(impl, timing);
      release_timing(impl, timing);

      if (trace_ms >= 0.0f) {
         float previous = impl.gpu_average_ms.load();
         float average = previous <= 0.0f ? trace_ms : previous + (trace_ms - previous) * 0.1f;

         impl.gpu_average_ms.store(average);

         uint64_t governed = impl.governed.fetch_add(1) + 1;
         uint32_t budget = impl.pixel_budget.load();

         if (governed % kGovernorPeriod == 0) {
            if (average > kBudgetHighMs) {
               impl.pixel_budget.store(std::max(kMinimumPixels, static_cast<uint32_t>(static_cast<double>(budget) * 0.85)));
            } else if (average < kBudgetLowMs) {
               impl.pixel_budget.store(std::min(kMaximumPixels, static_cast<uint32_t>(static_cast<double>(budget) * 1.1)));
            }
         }

         bool too_slow = trace_ms > kBreakerMs && impl.pixel_budget.load() <= kMinimumPixels;

         if (!too_slow) {
            impl.slow_streak.store(0);
         } else if (impl.slow_streak.fetch_add(1) + 1 >= kBreakerTraces && !impl.failed.exchange(true)) {
            char line[200];

            std::snprintf(line, sizeof(line),
                          "RAYTRACE turned off: %.1f ms per trace at the smallest size, reflections stay screen space",
                          static_cast<double>(trace_ms));
            diag(line);
         }
      }
   }

   // On-screen hits give the albedo and the frame's own color for the same surfaces, and the ratio
   // of the two is how much dimmer the scene is lit than flat paint. Off-screen hits only have the
   // paint, so they take that ratio.
   bool measured = words[kStatAlbedoLuma] > 2000 && words[kStatVisibleLuma] > 0;

   if (measured) {
      float ratio = std::min(std::max(static_cast<float>(words[kStatVisibleLuma])
                                         / static_cast<float>(words[kStatAlbedoLuma]),
                                      kLightScaleMinimum),
                             kLightScaleMaximum);
      float previous = impl.light_scale.load();

      impl.light_scale.store(previous + (ratio - previous) * kLightScaleFollow);
   }

   PSRayReflectionReport report = {};

   report.frameNumber = frame_number;
   report.instances = static_cast<uint32_t>(keys.size());
   report.agreeing = words[kStatAgree];
   report.checked = words[kStatChecked];
   report.nearer = words[kStatNearer];
   report.farther = words[kStatFarther];
   report.none = words[kStatNone];
   report.eligible = words[kStatEligible];
   report.hits = words[kStatHit];
   report.misses = words[kStatMiss];
   report.tilted = words[kStatTilted];
   report.ghosts = static_cast<uint32_t>(ghost_total);
   report.targetWidth = target_width;
   report.targetHeight = target_height;
   report.gated = gated_now != 0;
   report.lightScale = impl.light_scale.load();
   report.gpuMilliseconds = trace_ms;

   os_unfair_lock_lock(&impl.lock);
   impl.report = report;
   impl.have_report = true;
   os_unfair_lock_unlock(&impl.lock);

   if (report_line) {
      char line[600];

      std::snprintf(line, sizeof(line),
                    "RAYTRACE frame=%llu status=%ld instances=%zu target=%ux%u agree=%u/%u nearer=%u farther=%u "
                    "none=%u eligible=%u hit=%u miss=%u tilted=%u ghosts=%zu gated=%u light=%.2f gpu=%.2fms "
                    "gpuAvg=%.2fms pixels=%u skips=%llu blas=%u built=%u deferred=%u rejected=%u evicted=%u "
                    "blasMB=%.1f triangles=%llu visibleLuma=%u albedoLuma=%u",
                    static_cast<unsigned long long>(frame_number), static_cast<long>(finished.status), keys.size(),
                    target_width, target_height, words[kStatAgree], words[kStatChecked], words[kStatNearer],
                    words[kStatFarther], words[kStatNone], words[kStatEligible], words[kStatHit], words[kStatMiss],
                    words[kStatTilted], ghost_total, gated_now, static_cast<double>(report.lightScale),
                    static_cast<double>(trace_ms), static_cast<double>(impl.gpu_average_ms.load()),
                    impl.pixel_budget.load(), static_cast<unsigned long long>(impl.skips.load()),
                    scene_stats.blasTotal, scene_stats.blasBuilt, scene_stats.blasDeferred, scene_stats.blasRejected,
                    scene_stats.blasEvicted, static_cast<double>(scene_stats.blasBytes) / 1048576.0,
                    static_cast<unsigned long long>(scene_stats.trianglesBuilt), words[kStatVisibleLuma],
                    words[kStatAlbedoLuma]);
      diag(line);
   }

   release_shared(impl, impl.stats_free, stats);
   release_shared(impl, impl.parts_free, parts);
}

}

PSRayReflections *ps_ray_reflections_create(id<MTLDevice> device, id<MTLLibrary> library) {
   if (device == nil || library == nil || !device.supportsRaytracing) {
      return nullptr;
   }

   id<MTLFunction> trace_function = [library newFunctionWithName:@"prismshade_rt_reflect"];
   id<MTLFunction> validate_function = [library newFunctionWithName:@"prismshade_rt_validate"];

   if (trace_function == nil || validate_function == nil) {
      diag("RAYTRACE the trace kernels are missing from the shader library, reflections stay screen space");

      return nullptr;
   }

   NSError *error = nil;
   id<MTLComputePipelineState> trace = [device newComputePipelineStateWithFunction:trace_function error:&error];
   id<MTLComputePipelineState> validate = trace != nil
      ? [device newComputePipelineStateWithFunction:validate_function error:&error]
      : nil;

   if (trace == nil || validate == nil) {
      char line[400];

      std::snprintf(line, sizeof(line), "RAYTRACE the trace kernels did not build: %s",
                    error.localizedDescription.UTF8String);
      diag(line);

      return nullptr;
   }

   PSRayScene *scene = ps_ray_scene_create(device);

   if (scene == nullptr) {
      return nullptr;
   }

   PSRayReflections *reflections = new PSRayReflections();

   reflections->impl = std::make_shared<Impl>();
   reflections->impl->device = device;
   reflections->impl->trace = trace;
   reflections->impl->validate = validate;
   reflections->impl->scene = scene;

   char line[200];

   std::snprintf(line, sizeof(line), "RAYTRACE kernels ready on %s", device.name.UTF8String);
   diag(line);

   return reflections;
}

void ps_ray_reflections_destroy(PSRayReflections *reflections) {
   delete reflections;
}

void ps_ray_reflections_reset(PSRayReflections *reflections) {
   if (reflections == nullptr) {
      return;
   }

   Impl &impl = *reflections->impl;

   ps_ray_scene_reset(impl.scene);
   ps_ray_scene_clear_ghosts(impl.scene);
   impl.color = nil;
   impl.hit = nil;
   impl.width = 0;
   impl.height = 0;
}

BOOL ps_ray_reflections_failed(const PSRayReflections *reflections) {
   return reflections == nullptr || reflections->impl->failed.load();
}

BOOL ps_ray_reflections_take_memory_flush(PSRayReflections *reflections) {
   return reflections != nullptr && reflections->impl->flush_requested.exchange(false);
}

BOOL ps_ray_reflections_last_report(PSRayReflections *reflections, PSRayReflectionReport *report) {
   if (reflections == nullptr) {
      return NO;
   }

   Impl &impl = *reflections->impl;

   os_unfair_lock_lock(&impl.lock);

   BOOL have = impl.have_report;

   if (have && report != nullptr) {
      *report = impl.report;
   }

   os_unfair_lock_unlock(&impl.lock);

   return have;
}

PSRayReflectionOutput ps_ray_reflections_encode(PSRayReflections *reflections,
                                                id<MTLCommandBuffer> command_buffer,
                                                const PSRayFrame &frame, uint64_t frame_number,
                                                id<MTLTexture> pack, id<MTLTexture> depth,
                                                id<MTLTexture> meta, const PSParams &params) {
   PSRayReflectionOutput output = {};

   if (reflections == nullptr || command_buffer == nil || pack == nil || depth == nil || meta == nil) {
      return output;
   }

   std::shared_ptr<Impl> impl_pointer = reflections->impl;
   Impl &impl = *impl_pointer;

   if (impl.failed.load()) {
      return output;
   }

   uint32_t source_width = static_cast<uint32_t>(depth.width);
   uint32_t source_height = static_cast<uint32_t>(depth.height);

   PSRayEncodeResult built = ps_ray_scene_encode(impl.scene, command_buffer, frame, frame_number);

   if (!built.ready) {
      bool recent = impl.color != nil && frame_number - impl.color_frame <= kStaleFrames;

      if (built.slotsBusy && recent) {
         // Every slot is still being traced from, so this frame cannot be. The last reflections are
         // a few frames old but in the right place, which reads better than none.
         note_skipped(impl, "every trace slot is busy", frame_number);

         output.produced = YES;
         output.color = impl.color;
         output.hitDepth = impl.hit;
         output.targetWidth = impl.width;
         output.targetHeight = impl.height;

         return output;
      }

      note_skipped(impl, built.slotsBusy ? "every trace slot is busy" : "nothing to trace", frame_number);

      return output;
   }

   uint32_t width = 0;
   uint32_t height = 0;

   target_size(source_width, source_height, chosen_scale(impl, params, source_width, source_height), &width, &height);

   if (!ensure_targets(impl, width, height)) {
      note_skipped(impl, "no target", frame_number);

      return output;
   }

   NSUInteger instance_count = built.keys.size();
   id<MTLBuffer> stats = acquire_shared(impl, impl.stats_free, kStatWords * sizeof(uint32_t));
   id<MTLBuffer> parts = acquire_shared(impl, impl.parts_free, std::max<NSUInteger>(instance_count, 1) * 2 * sizeof(uint32_t));

   if (stats == nil || parts == nil) {
      note_skipped(impl, "no counter buffer", frame_number);

      return output;
   }

   Uniforms uniforms;

   fill_uniforms(impl, frame, params, width, height, source_width, source_height,
                 static_cast<uint32_t>(instance_count), &uniforms);

   id<MTLCounterSampleBuffer> timing = acquire_timing(impl);
   MTLComputePassDescriptor *pass = [MTLComputePassDescriptor computePassDescriptor];

   if (timing != nil) {
      pass.sampleBufferAttachments[0].sampleBuffer = timing;
      pass.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0;
      pass.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1;
   }

   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoderWithDescriptor:pass];

   encoder.label = @"ray traced reflections";
   [encoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];
   [encoder setAccelerationStructure:built.tlas atBufferIndex:1];
   [encoder setBuffer:built.instanceInfo offset:0 atIndex:2];
   [encoder setBuffer:stats offset:0 atIndex:4];
   [encoder setBuffer:parts offset:0 atIndex:5];
   [encoder useResource:built.tlas usage:MTLResourceUsageRead];

   for (id<MTLAccelerationStructure> structure in built.blas) {
      [encoder useResource:structure usage:MTLResourceUsageRead];
   }

   for (id<MTLBuffer> buffer in built.buffers) {
      [encoder useResource:buffer usage:MTLResourceUsageRead];
   }

   MTLSize group = MTLSizeMake(8, 8, 1);
   NSUInteger cells_x = (width + kValidationCell - 1) / kValidationCell;
   NSUInteger cells_y = (height + kValidationCell - 1) / kValidationCell;

   [encoder setComputePipelineState:impl.validate];
   [encoder setTexture:depth atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(cells_x, cells_y, 1) threadsPerThreadgroup:group];

   [encoder setComputePipelineState:impl.trace];
   [encoder setTexture:pack atIndex:0];
   [encoder setTexture:depth atIndex:1];
   [encoder setTexture:meta atIndex:2];
   [encoder setTexture:impl.color atIndex:3];
   [encoder setTexture:impl.hit atIndex:4];
   [encoder dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:group];
   [encoder endEncoding];

   impl.color_frame = frame_number;
   note_traced(impl, frame_number);

   impl.encoded += 1;

   bool report_line = impl.encoded <= 6 || impl.encoded % 300 == 0;
   bool ghost_filter = params.rtGhostFilter >= 0.5f;
   auto keys = std::make_shared<std::vector<uint64_t>>(std::move(built.keys));
   PSRayStats scene_stats = built.stats;

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      complete_trace(impl_pointer, finished, stats, parts, timing, *keys, scene_stats, frame_number, width,
                     height, ghost_filter, report_line);
   }];

   output.produced = YES;
   output.color = impl.color;
   output.hitDepth = impl.hit;
   output.targetWidth = width;
   output.targetHeight = height;

   return output;
}
