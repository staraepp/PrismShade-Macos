#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <os/lock.h>
#include <atomic>
#include <limits.h>
#include <unistd.h>

#include "PSRenderPass.h"
#include "PSProbeTexel.h"
#include "PSAOEffect.h"
#include "PSDoFEffect.h"
#include "PSDoFFocusEffect.h"
#include "PSAutoExposureEffect.h"
#include "PSCleanScene.h"
#include "PSGIEffect.h"
#include "PSGeometryCamera.h"
#include "PSGeometryCapture.h"
#include "PSGeometryScene.h"
#include "PSGradeResolver.h"
#include "PSDiagnostics.h"
#include "PSParamConvert.h"
#include "PSParams.h"
#include "PSFullscreenPass.h"
#include "PSRayFrame.h"
#include "PSRayReflections.h"
#include "PSRenderFormats.h"
#include "PSRenderPipelineSet.h"
#include "PSRenderTarget.h"
#include "PSCompositeBindings.h"
#include "PSLut.h"
#include "PSNeuralEffect.h"
#include "PSEngine.h"
#include "PSFXRender.h"
#include "PSFXRuntime.h"

#define PS_BLOOM_MIPS 5
#define PS_AE_READBACK_RING 3
#define PS_GI_PACK_MIPS 4
#define PS_SSR_PACK_MIPS 7

static const MTLPixelFormat kBloomFormat = MTLPixelFormatRGBA16Float;
static const MTLPixelFormat kAOFormat = MTLPixelFormatRGBA16Float;
static const MTLPixelFormat kSSRDepthFormat = kPSSSRDepthFormat;
static const MTLPixelFormat kHandoffFormat = MTLPixelFormatRGBA16Float;

static _Atomic double g_grade_gpu_ms = 0.0;
static _Atomic unsigned long long g_grade_gpu_samples = 0;
static id<MTLDevice> g_resource_device = nil;
static PSRenderPipelineSet g_pipelines = {};
static PSAOEffect g_ao_effect = {};
static PSDoFEffect g_dof_effect = {};
static PSDoFFocusEffect g_dof_focus_effect = {};
static PSAutoExposureEffect g_auto_exposure_effect = {};
static PSGIEffect g_gi_effect = {};

static id<MTLTexture> g_intermediate = nil;
static id<MTLTexture> g_bloom_mips[PS_BLOOM_MIPS] = {nil};
static NSUInteger g_intermediate_width = 0;
static NSUInteger g_intermediate_height = 0;
static MTLPixelFormat g_intermediate_format = MTLPixelFormatInvalid;
static PSCleanScene g_clean_scene = {};
static unsigned long long g_grade_repeat_count = 0;

static id<MTLTexture> g_resolve_swap = nil;
static id<MTLTexture> g_depth_resolve = nil;
static id<MTLCommandQueue> g_depth_resolve_queue = nil;
static id<MTLTexture> g_depth_dummy = nil;
static id<MTLTexture> g_ao_dummy = nil;
static id<MTLTexture> g_neural_dummy = nil;

static id<MTLTexture> g_ssr_prepared = nil;
static id<MTLTexture> g_ssr_target = nil;
static id<MTLTexture> g_ssr_scratch = nil;
static id<MTLTexture> g_ssr_history = nil;
static id<MTLTexture> g_ssr_depth_pyr[2] = {nil, nil};
static int g_ssr_depth_index = 0;
static id<MTLTexture> g_ssr_hit_target = nil;
static id<MTLTexture> g_ssr_hit_scratch = nil;
static id<MTLTexture> g_ssr_hit_history = nil;
static id<MTLTexture> g_ssr_output = nil;
static id<MTLTexture> g_ssr_output_metadata = nil;

// The Hi-Z downsample needs a single-level view per mip, and both packs the
// temporal path ping-pongs between are stable until a realloc. Caching the
// per-level views (two slots keyed by base texture) stops the chain minting a
// dozen newTextureViewWithPixelFormat objects every present.
static id<MTLTexture> g_ssr_depth_views[2][PS_SSR_PACK_MIPS] = {{nil}};

static BOOL g_ssr_history_primed = NO;
static NSUInteger g_ssr_width = 0;
static NSUInteger g_ssr_height = 0;
static unsigned int g_ssr_last_processed_frame = UINT_MAX;
static unsigned long long g_ssr_cached_grade_count = 0;
static unsigned long long g_ssr_processed_count = 0;
static unsigned long long g_ssr_cached_total = 0;
static float g_ssr_previous_scale = -1.0f;
static float g_ssr_previous_fov = -1.0f;
static float g_ssr_previous_temporal = -1.0f;
static float g_ssr_previous_traversal = -1.0f;
static float g_ssr_previous_detail_mip = -1.0f;
static BOOL g_ssr_previous_raw_trace = NO;

// Ray traced reflections (ADR 0029). The module exists while the feature is on and the device
// can trace rays; the frame is what the bridge collected for the present being graded.
static PSNeuralEffect *g_neural_effect = nullptr;
static BOOL g_neural_unavailable = NO;
static PSRayReflections *g_ray_reflections = nullptr;
static BOOL g_ray_unavailable = NO;
static BOOL g_ray_capture_notice_given = NO;
static PSRayFrame g_ray_frame;
static BOOL g_ray_frame_ready = NO;
static unsigned int g_ray_frame_token = UINT_MAX;
static unsigned long long g_ray_encode_serial = 0;
static float g_ray_measured_fov = 0.0f;
static float g_ray_measured_near = 0.0f;
static unsigned int g_ray_measured_fov_token = 0;
static const unsigned int kRayFovFreshPresents = 120;
// A camera read longer ago than this is not the camera the frame was drawn with: the scene pass is
// not drawing, as in a menu or a loading screen.
static const uint32_t kMeasuredCameraFreshMilliseconds = 500;

#define PS_FLARE_PACK_MIPS 6

static id<MTLTexture> g_godray_prepared = nil;
static id<MTLTexture> g_godray_meter = nil;
static id<MTLTexture> g_godray_target = nil;
static id<MTLTexture> g_godray_scratch_a = nil;
static id<MTLTexture> g_godray_scratch_b = nil;
static id<MTLTexture> g_godray_history = nil;
static id<MTLBuffer> g_godray_readback[PS_AE_READBACK_RING] = {nil};
static NSUInteger g_godray_readback_cursor = 0;
static NSUInteger g_godray_width = 0;
static NSUInteger g_godray_height = 0;
static NSUInteger g_godray_mip_count = 0;
static BOOL g_godray_history_primed = NO;
static unsigned int g_godray_last_processed_frame = UINT_MAX;
static unsigned long long g_godray_processed_count = 0;
static unsigned long long g_godray_cached_grade_count = 0;

static _Atomic float g_godray_sun_x = 0.5f;
static _Atomic float g_godray_sun_y = 0.28f;
static _Atomic float g_godray_sun_confidence = 0.0f;
static _Atomic float g_godray_measured_x = 0.5f;
static _Atomic float g_godray_measured_y = 0.28f;
static double g_godray_last_time = 0.0;
static os_unfair_lock g_godray_lock = OS_UNFAIR_LOCK_INIT;

static id<MTLTexture> g_flare_prepared = nil;
static id<MTLTexture> g_flare_streak = nil;
static id<MTLTexture> g_flare_scratch_a = nil;
static id<MTLTexture> g_flare_scratch_b = nil;
static id<MTLTexture> g_flare_ghosts = nil;
static id<MTLTexture> g_flare_output = nil;
static id<MTLTexture> g_flare_history = nil;
static id<MTLBuffer> g_flare_readback[PS_AE_READBACK_RING] = {nil};
static NSUInteger g_flare_readback_cursor = 0;
static _Atomic float g_flare_source_mean = 0.0f;
static NSUInteger g_flare_width = 0;
static NSUInteger g_flare_height = 0;
static NSUInteger g_flare_mip_count = 0;
static BOOL g_flare_history_primed = NO;
static unsigned int g_flare_last_processed_frame = UINT_MAX;
static unsigned long long g_flare_processed_count = 0;
static unsigned long long g_flare_cached_grade_count = 0;
static unsigned long long g_flare_encoded_passes = 0;
static id<MTLTexture> g_deband_target = nil;
static NSUInteger g_deband_width = 0;
static NSUInteger g_deband_height = 0;
static MTLPixelFormat g_deband_format = MTLPixelFormatInvalid;
static float g_deband_ramp_runs = 0.0f;
static float g_deband_ramp_distinct = 0.0f;
static float g_deband_ramp_line_error = 0.0f;

static id<MTLTexture> g_sharp_target = nil;
static NSUInteger g_sharp_width = 0;
static NSUInteger g_sharp_height = 0;
static MTLPixelFormat g_sharp_format = MTLPixelFormatInvalid;

static id<MTLTexture> g_clarity_target = nil;
static id<MTLTexture> g_clarity_scratch = nil;
static NSUInteger g_clarity_width = 0;
static NSUInteger g_clarity_height = 0;

static os_unfair_lock g_resource_lock = OS_UNFAIR_LOCK_INIT;

static void adopt_render_device_locked(id<MTLDevice> device);

static float ps_elapsed_seconds(void) {
   static double start_time = 0.0;

   if (start_time == 0.0) {
      start_time = CACurrentMediaTime();
   }

   return (float)(CACurrentMediaTime() - start_time);
}


static void build_pipeline_if_needed(id<MTLDevice> device, MTLPixelFormat color_format) {
   ps_render_pipeline_set_prepare(&g_pipelines, device, color_format);
}

static void refresh_intermediate_if_needed(id<MTLDevice> device, id<MTLTexture> drawable_texture) {
   NSUInteger width = drawable_texture.width;
   NSUInteger height = drawable_texture.height;
   MTLPixelFormat format = drawable_texture.pixelFormat;

   BOOL size_changed = (width != g_intermediate_width) || (height != g_intermediate_height);
   BOOL format_changed = (format != g_intermediate_format);
   BOOL needs_rebuild = (g_intermediate == nil) || size_changed || format_changed;

   if (!needs_rebuild) {
      return;
   }

   g_intermediate = ps_render_target_create(device, format, width, height, NO);
   ps_clean_scene_forget(g_clean_scene);

   NSUInteger mip_width = width;
   NSUInteger mip_height = height;

   for (int level = 0; level < PS_BLOOM_MIPS; level++) {
      mip_width = mip_width / 2;
      mip_height = mip_height / 2;

      NSUInteger clamped_width = mip_width < 1 ? 1 : mip_width;
      NSUInteger clamped_height = mip_height < 1 ? 1 : mip_height;

      g_bloom_mips[level] = ps_render_target_create(device, kBloomFormat, clamped_width, clamped_height, NO);
   }

   g_intermediate_width = width;
   g_intermediate_height = height;
   g_intermediate_format = format;
}

id<MTLTexture> ps_resolve_swap_for(id<MTLTexture> reference) {
   os_unfair_lock_lock(&g_resource_lock);
   adopt_render_device_locked(reference.device);

   BOOL matches = g_resolve_swap != nil
      && g_resolve_swap.width == reference.width
      && g_resolve_swap.height == reference.height
      && g_resolve_swap.pixelFormat == reference.pixelFormat;

   if (!matches) {
      MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:reference.pixelFormat
                                                                                            width:reference.width
                                                                                           height:reference.height
                                                                                        mipmapped:NO];
      descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      descriptor.storageMode = MTLStorageModePrivate;
      g_resolve_swap = [reference.device newTextureWithDescriptor:descriptor];
   }

   id<MTLTexture> swap = g_resolve_swap;
   os_unfair_lock_unlock(&g_resource_lock);
   return swap;
}

id<MTLTexture> ps_depth_resolve_for(id<MTLTexture> reference) {
   os_unfair_lock_lock(&g_resource_lock);
   adopt_render_device_locked(reference.device);

   BOOL matches = g_depth_resolve != nil
      && g_depth_resolve.width == reference.width
      && g_depth_resolve.height == reference.height
      && g_depth_resolve.pixelFormat == reference.pixelFormat;

   if (matches) {
      id<MTLTexture> existing = g_depth_resolve;
      os_unfair_lock_unlock(&g_resource_lock);
      return existing;
   }

   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:reference.pixelFormat
                                                                                         width:reference.width
                                                                                        height:reference.height
                                                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;
   id<MTLTexture> fresh = [reference.device newTextureWithDescriptor:descriptor];
   g_depth_resolve = fresh;

   if (g_depth_resolve_queue == nil) {
      g_depth_resolve_queue = [reference.device newCommandQueue];
   }
   id<MTLCommandQueue> queue = g_depth_resolve_queue;

   os_unfair_lock_unlock(&g_resource_lock);

   // The prime+verify is a one-shot positive control on a fresh texture, so it
   // runs OUTSIDE the resource lock: its two commit/waitUntilCompleted round
   // trips would otherwise block every concurrent grade on the lock for the
   // length of an MSAA resize. The cached private queue is reused rather than
   // rebuilt on every resize.
   MTLRenderPassDescriptor *prime = [MTLRenderPassDescriptor renderPassDescriptor];
   prime.depthAttachment.texture = fresh;
   prime.depthAttachment.loadAction = MTLLoadActionClear;
   prime.depthAttachment.storeAction = MTLStoreActionStore;
   prime.depthAttachment.clearDepth = 0.5;

   id<MTLCommandBuffer> buffer = [queue commandBuffer];
   id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:prime];
   [encoder endEncoding];
   [buffer commit];
   [buffer waitUntilCompleted];

   id<MTLBuffer> prime_readback = [reference.device newBufferWithLength:sizeof(float) * 4
                                                               options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> verify = [queue commandBuffer];
   id<MTLBlitCommandEncoder> verify_blit = [verify blitCommandEncoder];
   [verify_blit copyFromTexture:fresh
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(fresh.width / 2, fresh.height / 2, 0)
                     sourceSize:MTLSizeMake(2, 2, 1)
                       toBuffer:prime_readback
              destinationOffset:0
         destinationBytesPerRow:sizeof(float) * 2
       destinationBytesPerImage:sizeof(float) * 4];
   [verify_blit endEncoding];
   [verify commit];
   [verify waitUntilCompleted];

   const float *primed = (const float *)prime_readback.contents;
   char line[256];
   snprintf(line, sizeof(line), "prime control: wrote 0.5, readback=%.6f %.6f %.6f %.6f",
      primed[0], primed[1], primed[2], primed[3]);
   ps_diag_write("/tmp/prismshade_depth.txt", line);

   return fresh;
}

static id<MTLTexture> depth_dummy_for(id<MTLDevice> device) {
   if (g_depth_dummy == nil) {
      MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                            width:1
                                                                                           height:1
                                                                                        mipmapped:NO];
      descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      descriptor.storageMode = MTLStorageModePrivate;
      g_depth_dummy = [device newTextureWithDescriptor:descriptor];
   }

   return g_depth_dummy;
}

static id<MTLTexture> ao_dummy_for(id<MTLDevice> device) {
   if (g_ao_dummy == nil) {
      MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kAOFormat
                                                                                            width:1
                                                                                           height:1
                                                                                        mipmapped:NO];
      descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
      descriptor.storageMode = MTLStorageModePrivate;
      g_ao_dummy = [device newTextureWithDescriptor:descriptor];
   }

   return g_ao_dummy;
}

static id<MTLTexture> neural_dummy_for(id<MTLDevice> device) {
   if (g_neural_dummy == nil) {
      MTLTextureDescriptor *descriptor =
         [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                            width:1
                                                           height:1
                                                        mipmapped:NO];
      descriptor.usage = MTLTextureUsageShaderRead;
      descriptor.storageMode = MTLStorageModeShared;
      g_neural_dummy = [device newTextureWithDescriptor:descriptor];
      _Float16 zero[4] = {0.0f, 0.0f, 0.0f, 0.0f};
      [g_neural_dummy replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                        mipmapLevel:0
                          withBytes:zero
                        bytesPerRow:sizeof(zero)];
   }

   return g_neural_dummy;
}


// The pack carries no mips: the march samples color exactly once, at mip 0 of
// the hit, so the Hi-Z pyramid lives on the single-channel depth texture alone.
static id<MTLTexture> make_ssr_pack(id<MTLDevice> device, NSUInteger width, NSUInteger height) {
   return ps_render_target_create(device, kAOFormat, width, height, NO);
}

static id<MTLTexture> make_ssr_depth(id<MTLDevice> device, NSUInteger width, NSUInteger height) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kSSRDepthFormat
                                                                                         width:width
                                                                                        height:height
                                                                                     mipmapped:YES];
   descriptor.mipmapLevelCount = MIN((NSUInteger)PS_SSR_PACK_MIPS, descriptor.mipmapLevelCount);
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;

   return [device newTextureWithDescriptor:descriptor];
}

static void refresh_ssr_if_needed(id<MTLDevice> device, NSUInteger width, NSUInteger height) {
   BOOL matches = g_ssr_target != nil && g_ssr_width == width && g_ssr_height == height;

   if (matches) {
      return;
   }

   g_ssr_prepared = make_ssr_pack(device, width, height);
   g_ssr_target = ps_render_target_create(device, kAOFormat, width, height, NO);
   g_ssr_scratch = ps_render_target_create(device, kAOFormat, width, height, NO);
   g_ssr_history = ps_render_target_create(device, kAOFormat, width, height, NO);
   g_ssr_hit_target = ps_render_target_create(device, kAOFormat, width, height, NO);
   g_ssr_hit_scratch = ps_render_target_create(device, kAOFormat, width, height, NO);
   g_ssr_hit_history = ps_render_target_create(device, kAOFormat, width, height, NO);
   g_ssr_output = nil;
   g_ssr_output_metadata = nil;
   g_ssr_history_primed = NO;
   g_ssr_last_processed_frame = UINT_MAX;
   g_ssr_width = width;
   g_ssr_height = height;
   g_ssr_depth_index = 0;

   // Per-level views are built eagerly here so the Hi-Z encode never touches
   // view creation on the hot path.
   for (int slot = 0; slot < 2; slot++) {
      g_ssr_depth_pyr[slot] = make_ssr_depth(device, width, height);

      NSUInteger mip_count = g_ssr_depth_pyr[slot].mipmapLevelCount;

      for (int level = 0; level < PS_SSR_PACK_MIPS; level++) {
         BOOL in_range = (NSUInteger)level < mip_count;
         g_ssr_depth_views[slot][level] = in_range
            ? [g_ssr_depth_pyr[slot] newTextureViewWithPixelFormat:kSSRDepthFormat
                                                       textureType:MTLTextureType2D
                                                            levels:NSMakeRange((NSUInteger)level, 1)
                                                            slices:NSMakeRange(0, 1)]
            : nil;
      }
   }

   char line[128];
   snprintf(line, sizeof(line), "SSR target %lux%lu mips=%lu depthPyr=2", (unsigned long)width,
            (unsigned long)height, (unsigned long)g_ssr_depth_pyr[0].mipmapLevelCount);
   ps_diag_write("/tmp/prismshade_scene.txt", line);

   snprintf(line, sizeof(line), "SSR history %lux%lu", (unsigned long)width, (unsigned long)height);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

// The SSR chain is the heaviest of the screen-space feature allocations (seven
// exact-size targets plus two mipmapped depth pyramids), so a disabled feature gives it
// all back rather than holding it for a control nobody is driving.
static void release_ssr_targets(void) {
   g_ssr_prepared = nil;
   g_ssr_target = nil;
   g_ssr_scratch = nil;
   g_ssr_history = nil;
   g_ssr_hit_target = nil;
   g_ssr_hit_scratch = nil;
   g_ssr_hit_history = nil;
   g_ssr_output = nil;
   g_ssr_output_metadata = nil;
   g_ssr_history_primed = NO;
   g_ssr_last_processed_frame = UINT_MAX;
   g_ssr_cached_grade_count = 0;
   g_ssr_width = 0;
   g_ssr_height = 0;
   g_ssr_previous_scale = -1.0f;
   g_ssr_previous_fov = -1.0f;
   g_ssr_previous_temporal = -1.0f;
   g_ssr_previous_traversal = -1.0f;
   g_ssr_previous_detail_mip = -1.0f;
   g_ssr_previous_raw_trace = NO;

   g_ssr_depth_index = 0;

   for (int slot = 0; slot < 2; slot++) {
      g_ssr_depth_pyr[slot] = nil;
      for (int level = 0; level < PS_SSR_PACK_MIPS; level++) {
         g_ssr_depth_views[slot][level] = nil;
      }
   }
}

// Drops the ray traced reflections module and what the bridge collected for it, and stops the
// bridge from collecting more.
static void release_ray_reflections(void) {
   ps_geometry_scene_set_wanted(false);

   if (g_ray_reflections != nullptr) {
      ps_ray_reflections_destroy(g_ray_reflections);
      g_ray_reflections = nullptr;
   }

   g_ray_frame = PSRayFrame();
   g_ray_frame_ready = NO;
   g_ray_frame_token = UINT_MAX;
   g_ray_measured_fov = 0.0f;
   g_ray_measured_near = 0.0f;
}

// The effects' field-of-view uniforms follow the measured camera when the preset asks for it
// (ADR 0055), and the overlay's Depth page shows the camera while it is open. The bridge reads the
// camera only while asked, so each frame this asks and then tells the effects what the bridge has,
// zeros when it has nothing.
static void prepare_measured_camera(void) {
   // The present hook and the render thread both come through here.
   static std::atomic<float> reported_degrees(-1.0f);
   static std::atomic<bool> notice_given(false);

   BOOL follows = ps_fx_measured_fov();
   BOOL shown = ps_fx_camera_readout_requested();
   PSParams camera_params = ps_params_snapshot();
   BOOL neural = camera_params.enabled >= 0.5f && camera_params.neuralEnabled >= 0.5f;
   BOOL wanted = follows || shown || neural;
   BOOL capturing = ps_geometry_capture_enabled();

   ps_geometry_scene_set_camera_wanted(PSCameraRequester::effects, wanted && capturing);

   if (follows && !capturing && !notice_given.exchange(true)) {
      ps_diag_write("/tmp/prismshade_geometry.txt",
                    "FOV the preset follows the camera but the game was not started with the camera measured");
   }

   float degrees = 0.0f;
   float near_plane = 0.0f;
   float aspect = 0.0f;
   PSFrameCamera camera;

   if (wanted && capturing && ps_geometry_scene_latest_camera(&camera, kMeasuredCameraFreshMilliseconds)) {
      float measured = camera.verticalFovRadians * (180.0f / 3.14159265f);
      BOOL plausible = measured > 5.0f && measured < 175.0f;

      degrees = plausible ? measured : 0.0f;
      near_plane = plausible ? camera.nearPlane : 0.0f;
      aspect = plausible ? camera.aspect : 0.0f;
   }

   ps_fx_set_measured_camera(degrees, near_plane, aspect);

   if (!follows) {
      reported_degrees.store(-1.0f);

      return;
   }

   if (fabsf(degrees - reported_degrees.load()) > 0.5f) {
      char line[160];

      reported_degrees.store(degrees);

      if (degrees > 0.0f) {
         snprintf(line, sizeof(line), "FOV effects follow the measured vertical fov %.2f degrees", degrees);
      } else {
         snprintf(line, sizeof(line), "FOV no camera measured, effects keep the preset's angle");
      }

      ps_diag_write("/tmp/prismshade_geometry.txt", line);
   }
}

// Called once per grade, before any effect reads the camera. Asks the bridge for the frame when a
// new present begins, and replaces the assumed field of view with the measured one while the
// camera is valid, because the traced world is in real view space and the depth only lines up
// with it under the real projection.
static void prepare_ray_frame(id<MTLDevice> device, BOOL wanted, unsigned int token, NSUInteger width,
                              NSUInteger height, PSParams *params) {
   BOOL capturing = ps_geometry_capture_enabled();

   if (wanted && !capturing && !g_ray_capture_notice_given) {
      g_ray_capture_notice_given = YES;
      ps_diag_write("/tmp/prismshade_geometry.txt",
                    "RAYTRACE is on but the game was not started with the ray traced reflections switch");
   }

   BOOL usable = wanted && capturing && !g_ray_unavailable && device.supportsRaytracing;

   ps_geometry_scene_set_wanted(usable);

   if (!usable) {
      if (g_ray_reflections != nullptr) {
         release_ray_reflections();
      }

      return;
   }

   if (g_ray_reflections == nullptr) {
      os_unfair_lock_lock(&g_resource_lock);
      id<MTLLibrary> library = g_pipelines.library;
      BOOL fill_ready = g_pipelines.rt_fill != nil;
      os_unfair_lock_unlock(&g_resource_lock);

      if (library == nil || !fill_ready) {
         ps_geometry_scene_set_wanted(false);

         return;
      }

      g_ray_reflections = ps_ray_reflections_create(device, library);

      if (g_ray_reflections == nullptr) {
         g_ray_unavailable = YES;
         ps_geometry_scene_set_wanted(false);
         ps_diag_write("/tmp/prismshade_geometry.txt", "RAYTRACE unavailable on this device, reflections stay screen space");

         return;
      }
   }

   if (ps_ray_reflections_take_memory_flush(g_ray_reflections)) {
      ps_geometry_scene_forget_parts();
   }

   if (token != g_ray_frame_token) {
      g_ray_frame_token = token;
      g_ray_frame_ready = ps_geometry_scene_take(&g_ray_frame, (uint32_t)width, (uint32_t)height);

      if (g_ray_frame_ready) {
         float degrees = g_ray_frame.camera.verticalFovRadians * (180.0f / 3.14159265f);
         BOOL plausible = degrees > 5.0f && degrees < 175.0f;

         if (plausible) {
            if (fabsf(degrees - g_ray_measured_fov) > 0.5f) {
               char line[200];

               snprintf(line, sizeof(line), "RAYTRACE measured vertical fov %.2f degrees, the setting says %.2f",
                        degrees, params->aoFov);
               ps_diag_write("/tmp/prismshade_geometry.txt", line);
            }

            g_ray_measured_fov = degrees;
            g_ray_measured_fov_token = token;

            float near_plane = g_ray_frame.camera.nearPlane;

            if (ps_geometry_camera_value_moved(g_ray_measured_near, near_plane, 0.01f)) {
               char line[200];

               snprintf(line, sizeof(line), "RAYTRACE measured near plane %.4f studs, the depth setting says %.4f",
                        near_plane, params->depthNear);
               ps_diag_write("/tmp/prismshade_geometry.txt", line);
            }

            g_ray_measured_near = near_plane;
         }
      }

      if (token % 300 == 0) {
         const PSRayFrameStats &stats = g_ray_frame.stats;
         char line[420];

         snprintf(line, sizeof(line),
                  "RAYSCENE token=%u ready=%d instances=%zu meshes=%zu draws=%u accepted=%u partDraws=%u "
                  "partsDrawn=%u partsPlaced=%u partsKnown=%u meshesKnown=%u rejected(pipeline=%u constants=%u "
                  "camera=%u unreadable=%u)",
                  token, g_ray_frame_ready, g_ray_frame.instances.size(), g_ray_frame.meshes.size(), stats.draws,
                  stats.accepted, stats.partDraws, stats.partsDrawn, stats.partsPlaced, stats.partsKnown,
                  stats.meshesKnown, stats.rejectedPipeline, stats.rejectedConstants, stats.rejectedCamera,
                  stats.rejectedUnreadable);
         ps_diag_write("/tmp/prismshade_geometry.txt", line);
      }
   }

   BOOL measured_is_fresh = g_ray_measured_fov > 0.0f
      && (unsigned int)(token - g_ray_measured_fov_token) <= kRayFovFreshPresents;

   if (measured_is_fresh) {
      params->aoFov = g_ray_measured_fov;
   }
}



// Flare targets allocate at their EXACT logical size rather than rounding to a
// block the way AO and GI do. Every flare term is polar about the frame centre,
// so padding the target moves that centre and drifts the whole ghost chain -
// the same class of error that padding the SSR target caused for its projection.
// Ray geometry is polar about the sun, exactly as flare geometry is polar about
// the frame centre, so the target allocates at its EXACT logical size. Padding
// to a block would shear every shaft on a resize.
static void refresh_godray_if_needed(id<MTLDevice> device, NSUInteger width, NSUInteger height) {
   BOOL matches = g_godray_target != nil && g_godray_width == width && g_godray_height == height;

   if (matches) {
      return;
   }

   MTLTextureDescriptor *pack = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kBloomFormat
                                                                                   width:width
                                                                                  height:height
                                                                               mipmapped:YES];
   pack.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   pack.storageMode = MTLStorageModePrivate;

   g_godray_prepared = [device newTextureWithDescriptor:pack];
   g_godray_meter = [device newTextureWithDescriptor:pack];
   g_godray_target = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_godray_scratch_a = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_godray_scratch_b = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_godray_history = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_godray_width = width;
   g_godray_height = height;
   g_godray_mip_count = g_godray_meter.mipmapLevelCount;

   for (NSUInteger slot = 0; slot < PS_AE_READBACK_RING; slot++) {
      g_godray_readback[slot] = [device newBufferWithLength:sizeof(__fp16) * 4
                                                   options:MTLResourceStorageModeShared];
   }

   g_godray_history_primed = NO;
   g_godray_last_processed_frame = UINT_MAX;

   char line[160];
   snprintf(line, sizeof(line), "GODRAY target %lux%lu mips=%lu", (unsigned long)width,
            (unsigned long)height, (unsigned long)g_godray_mip_count);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
   ps_diag_write("/tmp/prismshade_godray.txt", line);
}

static void release_godray_targets(void) {
   if (g_godray_target == nil) {
      return;
   }

   g_godray_prepared = nil;
   g_godray_meter = nil;
   g_godray_target = nil;
   g_godray_scratch_a = nil;
   g_godray_scratch_b = nil;
   g_godray_history = nil;

   for (NSUInteger slot = 0; slot < PS_AE_READBACK_RING; slot++) {
      g_godray_readback[slot] = nil;
   }

   g_godray_width = 0;
   g_godray_height = 0;
   g_godray_mip_count = 0;
   g_godray_history_primed = NO;
   g_godray_last_processed_frame = UINT_MAX;
}

static double godray_delta_seconds(void) {
   double now = CACurrentMediaTime();

   os_unfair_lock_lock(&g_godray_lock);
   double previous = g_godray_last_time;
   g_godray_last_time = now;
   os_unfair_lock_unlock(&g_godray_lock);

   if (previous <= 0.0) {
      return 0.0;
   }

   double delta = now - previous;

   if (delta < 0.0) {
      delta = 0.0;
   }
   if (delta > 0.25) {
      delta = 0.25;
   }

   return delta;
}

// The 1x1 top mip of the meter attachment holds (sum w*u, sum w*v, sum w, mean
// bright), so the centroid is the ratio of the first two channels to the third.
// Mip averaging scales all four by the same factor, which is what makes a plain
// reduction a legal centroid rather than an approximation.
static void godray_resolve_readback(id<MTLBuffer> readback, const PSParams *params) {
   const __fp16 *packed = (const __fp16 *)readback.contents;

   float weighted_x = (float)packed[0];
   float weighted_y = (float)packed[1];
   float weight = (float)packed[2];
   float mean_bright = (float)packed[3];

   double delta = godray_delta_seconds();

   // Confidence is the measured emitter weight against the mean brightness the
   // same reduction saw. An occluded or off-screen sun collapses it, and the
   // position HOLDS rather than snapping to the frame centre - only the
   // confidence falls, and the confidence is what fades the effect.
   float confidence = weight > 1e-5f ? fminf(weight / fmaxf(mean_bright * 0.35f, 1e-4f), 1.0f) : 0.0f;

   float measured_x = g_godray_measured_x;
   float measured_y = g_godray_measured_y;

   if (weight > 1e-5f) {
      measured_x = fminf(fmaxf(weighted_x / weight, 0.0f), 1.0f);
      measured_y = fminf(fmaxf(weighted_y / weight, 0.0f), 1.0f);

      g_godray_measured_x = measured_x;
      g_godray_measured_y = measured_y;
   }

   int source_mode = ps_param_int(roundf(params->godraySourceMode));
   float target_x = measured_x;
   float target_y = measured_y;

   if (source_mode == 1) {
      target_x = params->godrayAnchorX;
      target_y = params->godrayAnchorY;
      confidence = 1.0f;
   } else if (source_mode == 2) {
      target_x = measured_x + (params->godrayAnchorX - 0.5f);
      target_y = measured_y + (params->godrayAnchorY - 0.5f);
   }

   // Wall-clock easing, never per-invocation: the grade fires about 2.5 times
   // per present, so a per-call blend would track at a rate that depends on how
   // often Roblox happened to match the scene signature.
   float blend = 1.0f - expf(-(float)delta * fmaxf(params->godrayTrackSpeed, 0.01f));

   if (source_mode == 1) {
      blend = 1.0f;
   }

   float eased_x = g_godray_sun_x + (target_x - g_godray_sun_x) * blend;
   float eased_y = g_godray_sun_y + (target_y - g_godray_sun_y) * blend;
   float eased_conf = g_godray_sun_confidence + (confidence - g_godray_sun_confidence) * blend;

   g_godray_sun_x = eased_x;
   g_godray_sun_y = eased_y;
   g_godray_sun_confidence = eased_conf;

   os_unfair_lock_lock(&g_ps_params_lock);
   g_ps_params.godrayCurrentX = eased_x;
   g_ps_params.godrayCurrentY = eased_y;
   g_ps_params.godrayCurrentConf = eased_conf;
   os_unfair_lock_unlock(&g_ps_params_lock);

   static unsigned long long godray_tick = 0;
   BOOL should_report = (godray_tick++ % 300) == 0;

   if (!should_report) {
      return;
   }

   char line[320];
   snprintf(line, sizeof(line),
            "godray pid=%d measured=%.3f,%.3f sun=%.3f,%.3f conf=%.3f weight=%.5f bright=%.5f "
            "mode=%.0f scale=%.2f samples=%.0f quality=%.0f intensity=%.2f threshold=%.2f "
            "temporal=%.0f processed=%llu cached=%llu dt=%.4f",
            getpid(), measured_x, measured_y, eased_x, eased_y, eased_conf, weight, mean_bright,
            params->godraySourceMode, params->godrayRenderScale, params->godraySamples,
            params->godrayQuality, params->godrayIntensity, params->godrayThreshold,
            params->godrayTemporal, g_godray_processed_count, g_godray_cached_grade_count, delta);
   ps_diag_write("/tmp/prismshade_godray.txt", line);
}

static void refresh_flare_if_needed(id<MTLDevice> device, NSUInteger width, NSUInteger height) {
   BOOL matches = g_flare_output != nil && g_flare_width == width && g_flare_height == height;

   if (matches) {
      return;
   }

   MTLTextureDescriptor *pack = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kBloomFormat
                                                                                   width:width
                                                                                  height:height
                                                                               mipmapped:YES];
   pack.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   pack.storageMode = MTLStorageModePrivate;

   g_flare_prepared = [device newTextureWithDescriptor:pack];
   g_flare_streak = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_flare_scratch_a = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_flare_scratch_b = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_flare_ghosts = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_flare_output = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_flare_history = ps_render_target_create(device, kBloomFormat, width, height, NO);
   g_flare_width = width;
   g_flare_height = height;
   g_flare_mip_count = g_flare_prepared.mipmapLevelCount;

   for (NSUInteger slot = 0; slot < PS_AE_READBACK_RING; slot++) {
      g_flare_readback[slot] = [device newBufferWithLength:sizeof(__fp16) * 4
                                                  options:MTLResourceStorageModeShared];
   }

   g_flare_history_primed = NO;
   g_flare_last_processed_frame = UINT_MAX;

   char line[160];
   snprintf(line, sizeof(line), "FLARE target %lux%lu mips=%lu", (unsigned long)width,
            (unsigned long)height, (unsigned long)g_flare_prepared.mipmapLevelCount);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
   ps_diag_write("/tmp/prismshade_flare.txt", line);
}

static void release_flare_targets(void) {
   if (g_flare_output == nil) {
      return;
   }

   g_flare_prepared = nil;
   g_flare_streak = nil;
   g_flare_scratch_a = nil;
   g_flare_scratch_b = nil;
   g_flare_ghosts = nil;
   g_flare_output = nil;
   g_flare_history = nil;

   for (NSUInteger slot = 0; slot < PS_AE_READBACK_RING; slot++) {
      g_flare_readback[slot] = nil;
   }

   g_flare_source_mean = 0.0f;
   g_flare_mip_count = 0;
   g_flare_width = 0;
   g_flare_height = 0;
   g_flare_history_primed = NO;
   g_flare_last_processed_frame = UINT_MAX;
}

// Every stage before the final write can hold more precision than the scene
// texture does, and the last one is the only place a 10-bit quantiser is
// mandatory. Handing composite -> sharpen -> deband along in RGB10A2 rounded the
// graded image to 10 bits, let sharpening amplify the band edges that rounding
// created, rounded again, and only then asked deband to reconstruct what the
// chain had just thrown away. A half-float handoff means the banding this
// pipeline creates for itself never forms, and deband is left doing the job it
// is actually needed for: the contouring inherited from the 10-bit source and
// from the 33-grid LUT.
//
// Gated on area rather than taken unconditionally: the chain touches these
// targets about five times at full resolution, so at a 4K drawable the extra
// traffic is worth more than the precision.
static MTLPixelFormat handoff_format_for(id<MTLTexture> scene) {
   const NSUInteger kHandoffPixelBudget = 2500000;

   if (scene.width * scene.height > kHandoffPixelBudget) {
      return scene.pixelFormat;
   }

   return kHandoffFormat;
}

// The sharpen target receives the composite instead of the scene texture, so it
// matches the scene exactly rather than rounding to a block: it is a 1:1 handoff,
// not a downscaled gather target.
static void refresh_sharp_if_needed(id<MTLDevice> device, id<MTLTexture> scene) {
   MTLPixelFormat format = handoff_format_for(scene);

   BOOL matches = g_sharp_target != nil
      && g_sharp_width == scene.width
      && g_sharp_height == scene.height
      && g_sharp_format == format;

   if (matches) {
      return;
   }

   g_sharp_target = ps_render_target_create(device, format, scene.width, scene.height, NO);
   g_sharp_width = scene.width;
   g_sharp_height = scene.height;
   g_sharp_format = format;

   char line[128];
   snprintf(line, sizeof(line), "SHARP target %lux%lu", (unsigned long)scene.width, (unsigned long)scene.height);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

// Deband is the terminal link of the chain, so it needs somewhere for the pass
// ahead of it to land. Allocated at the exact scene size: this is a 1:1 operator
// reading exact codes, and a rounded-up target would change which texel a uv
// lands on.
static void refresh_deband_if_needed(id<MTLDevice> device, id<MTLTexture> scene) {
   MTLPixelFormat format = handoff_format_for(scene);

   BOOL matches = g_deband_target != nil
      && g_deband_width == scene.width
      && g_deband_height == scene.height
      && g_deband_format == format;

   if (matches) {
      return;
   }

   g_deband_target = ps_render_target_create(device, format, scene.width, scene.height, NO);
   g_deband_width = scene.width;
   g_deband_height = scene.height;
   g_deband_format = format;

   char line[128];
   snprintf(line, sizeof(line), "DEBAND target %lux%lu handoff=%s", (unsigned long)scene.width,
            (unsigned long)scene.height, format == kHandoffFormat ? "rgba16f" : "rgb10a2");
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

static void release_deband_targets(void) {
   g_deband_target = nil;
   g_deband_width = 0;
   g_deband_height = 0;
   g_deband_format = MTLPixelFormatInvalid;
}

// A full-res scene copy is ~31MB at this drawable size, so the feature gives it
// back the moment it goes idle rather than holding it for a disabled control.
static void release_sharp_targets(void) {
   g_sharp_target = nil;
   g_sharp_width = 0;
   g_sharp_height = 0;
   g_sharp_format = MTLPixelFormatInvalid;
}

static void release_clarity_targets(void) {
   g_clarity_target = nil;
   g_clarity_scratch = nil;
   g_clarity_width = 0;
   g_clarity_height = 0;
}

static void refresh_clarity_if_needed(id<MTLDevice> device, NSUInteger width, NSUInteger height) {
   // Exactly the size asked for: the shaders take their aspect and texel
   // size from the target, so padding would stretch geometry and blurs.
   NSUInteger allocated_width = width;
   NSUInteger allocated_height = height;

   BOOL matches = g_clarity_target != nil
      && g_clarity_width == allocated_width
      && g_clarity_height == allocated_height;

   if (matches) {
      return;
   }

   g_clarity_target = ps_render_target_create(device, kAOFormat, allocated_width, allocated_height, NO);
   g_clarity_scratch = ps_render_target_create(device, kAOFormat, allocated_width, allocated_height, NO);
   g_clarity_width = allocated_width;
   g_clarity_height = allocated_height;

   char line[128];
   snprintf(line, sizeof(line), "CLARITY target %lux%lu", (unsigned long)allocated_width, (unsigned long)allocated_height);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

static void reset_render_resources_locked(void) {
   ps_render_pipeline_set_reset(&g_pipelines);

   g_intermediate = nil;
   g_intermediate_width = 0;
   g_intermediate_height = 0;
   g_intermediate_format = MTLPixelFormatInvalid;
   ps_clean_scene_forget(g_clean_scene);

   for (int level = 0; level < PS_BLOOM_MIPS; level += 1) {
      g_bloom_mips[level] = nil;
   }

   g_resolve_swap = nil;
   g_depth_resolve = nil;
   g_depth_resolve_queue = nil;
   g_depth_dummy = nil;
   g_ao_dummy = nil;
   g_neural_dummy = nil;

   ps_ao_effect_reset(&g_ao_effect);
   release_ssr_targets();
   ps_gi_effect_reset(&g_gi_effect);
   ps_dof_effect_reset(&g_dof_effect);
   ps_dof_focus_reset(&g_dof_focus_effect);
   ps_auto_exposure_reset(&g_auto_exposure_effect);
   if (g_neural_effect != nullptr) {
      ps_neural_effect_destroy(g_neural_effect);
      g_neural_effect = nullptr;
   }
   g_neural_unavailable = NO;
   release_ray_reflections();
   g_ray_unavailable = NO;
   release_godray_targets();
   release_flare_targets();
   release_sharp_targets();
   release_deband_targets();
   release_clarity_targets();

   g_godray_prepared = nil;
   g_godray_meter = nil;
   g_godray_target = nil;
   g_godray_scratch_a = nil;
   g_godray_scratch_b = nil;
   g_godray_history = nil;
   g_godray_readback_cursor = 0;
   g_godray_width = 0;
   g_godray_height = 0;
   g_godray_mip_count = 0;
   g_godray_history_primed = NO;
   g_godray_last_processed_frame = UINT_MAX;
   g_godray_processed_count = 0;
   g_godray_cached_grade_count = 0;

   g_flare_prepared = nil;
   g_flare_streak = nil;
   g_flare_scratch_a = nil;
   g_flare_scratch_b = nil;
   g_flare_ghosts = nil;
   g_flare_output = nil;
   g_flare_history = nil;
   g_flare_readback_cursor = 0;
   g_flare_source_mean = 0.0f;
   g_flare_width = 0;
   g_flare_height = 0;
   g_flare_mip_count = 0;
   g_flare_history_primed = NO;
   g_flare_last_processed_frame = UINT_MAX;
   g_flare_processed_count = 0;
   g_flare_cached_grade_count = 0;
   g_flare_encoded_passes = 0;

   for (NSUInteger slot = 0; slot < PS_AE_READBACK_RING; slot += 1) {
      g_godray_readback[slot] = nil;
      g_flare_readback[slot] = nil;
   }

   g_ssr_processed_count = 0;
   g_ssr_cached_total = 0;
   g_deband_ramp_runs = 0.0f;
   g_deband_ramp_distinct = 0.0f;
   g_deband_ramp_line_error = 0.0f;
   g_grade_gpu_ms = 0.0;
   g_grade_gpu_samples = 0;

   os_unfair_lock_lock(&g_godray_lock);
   g_godray_sun_x = 0.5f;
   g_godray_sun_y = 0.28f;
   g_godray_sun_confidence = 0.0f;
   g_godray_measured_x = 0.5f;
   g_godray_measured_y = 0.28f;
   g_godray_last_time = 0.0;
   os_unfair_lock_unlock(&g_godray_lock);
}

static void adopt_render_device_locked(id<MTLDevice> device) {
   if (g_resource_device == device) {
      return;
   }

   BOOL replaces_device = g_resource_device != nil;

   // The statics start zeroed, which is not the state a reset leaves: the autofocus would
   // start at 0 instead of 40, and the last-processed-frame marks at 0 instead of UINT_MAX.
   reset_render_resources_locked();

   if (replaces_device) {
      ps_diag_write("/tmp/prismshade_scene.txt", "render device changed; resources reset");
   }

   g_resource_device = device;
}


typedef struct {
   float outputSize[2];
   float padding[2];
} PSSSRPrepareArgs;

static void encode_ssr_prepare(id<MTLCommandBuffer> command_buffer,
                               id<MTLRenderPipelineState> pipeline,
                               id<MTLTexture> pack,
                               id<MTLTexture> depth,
                               id<MTLTexture> source,
                               id<MTLTexture> source_depth,
                               const PSParams *params) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = pack;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[1].texture = depth;
   pass.colorAttachments[1].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[1].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];
   [encoder setFragmentTexture:source atIndex:0];
   [encoder setFragmentTexture:source_depth atIndex:1];
   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];

   PSSSRPrepareArgs args = {
      {(float)pack.width, (float)pack.height},
      {0.0f, 0.0f},
   };
   [encoder setFragmentBytes:&args length:sizeof(args) atIndex:1];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// Mirrors FlareStreakArgs in shade.metal field-for-field. The streak chain needs
// per-pass values that cannot live in PSParams because they differ between the
// blades of one frame and between the passes of one blade.
typedef struct {
   float direction[2];
   float stride;
   float attenuation;
   float dispersion;
   float lod;
   float symmetric;
   float energy;
} PSFlareStreakArgs;

static void encode_flare_pass(id<MTLCommandBuffer> command_buffer,
                              id<MTLRenderPipelineState> pipeline,
                              id<MTLTexture> target,
                              MTLLoadAction load_action,
                              id<MTLTexture> const *sources,
                              NSUInteger count,
                              const PSParams *params,
                              const PSFlareStreakArgs *args) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = load_action;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];

   for (NSUInteger index = 0; index < count; index++) {
      if (sources[index] != nil) {
         [encoder setFragmentTexture:sources[index] atIndex:index];
      }
   }

   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];

   if (args != NULL) {
      [encoder setFragmentBytes:args length:sizeof(*args) atIndex:1];
   }

   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// One blade is a power-of-two chain: pass i strides 4^i base steps, so three
// passes of four taps reach 48 base steps for twelve fetches. Doing the same
// reach with a single loop would cost that many taps per pixel per blade.
static void encode_flare_streak_blade(id<MTLCommandBuffer> command_buffer,
                                      const PSParams *params,
                                      float angle_degrees,
                                      int quality,
                                      float aspect,
                                      float mip_span,
                                      BOOL first_blade) {
   float angle = angle_degrees * 0.0174532925f;
   float squeeze = fmaxf(params->streakAspect, 0.05f);

   PSFlareStreakArgs args;
   args.direction[0] = cosf(angle) * squeeze / fmaxf(aspect, 0.01f);
   args.direction[1] = sinf(angle);
   args.dispersion = fmaxf(params->streakDispersion, 0.0f);
   args.symmetric = params->streakSymmetry >= 0.5f ? 1.0f : 0.0f;
   args.energy = 1.0f;

   float reach = fmaxf(params->streakLength, 0.0f);
   float span = 3.0f * powf(4.0f, (float)(quality - 1));
   float base_step = reach / fmaxf(span, 1.0f);
   float decay = fminf(fmaxf(params->streakAttenuation, 0.05f), 0.999f);
   float softness = fminf(fmaxf(params->streakSoftness, 0.0f), 1.0f);

   for (int pass_index = 0; pass_index < quality; pass_index++) {
      float scale = powf(4.0f, (float)pass_index);

      args.stride = base_step * scale;
      args.attenuation = powf(decay, scale);

      // Only pass 0 reads the mipmapped prepared pack; every later pass reads a
      // single-level scratch target, where level() silently clamps to 0. Spend
      // the whole softness on the one pass that can honour it rather than
      // ramping across passes that cannot.
      args.lod = pass_index == 0 ? softness * mip_span : 0.0f;

      BOOL is_last = pass_index == quality - 1;
      id<MTLTexture> source = pass_index == 0 ? g_flare_prepared
                                              : ((pass_index % 2) == 1 ? g_flare_scratch_a : g_flare_scratch_b);
      id<MTLTexture> target = is_last ? g_flare_streak
                                      : ((pass_index % 2) == 0 ? g_flare_scratch_a : g_flare_scratch_b);

      // The last pass of every blade accumulates straight into the streak
      // target through the additive pipeline, which folds what would otherwise
      // be a separate add pass per blade into work already being done. It
      // CLEARS rather than DontCare on the first blade: blending against
      // undefined attachment contents is garbage, not black.
      id<MTLRenderPipelineState> pipeline = is_last ? g_pipelines.flare_streak_add : g_pipelines.flare_streak;
      MTLLoadAction load = is_last ? (first_blade ? MTLLoadActionClear : MTLLoadActionLoad)
                                   : MTLLoadActionDontCare;

      id<MTLTexture> sources[1] = { source };

      encode_flare_pass(command_buffer, pipeline, target, load, sources, 1, params, &args);
      g_flare_encoded_passes += 1;
   }
}

typedef struct {
   float reach;
   float lodSpan;
   float phase;
   float pass;
} PSGodrayMarchArgs;

static void encode_godray_march(id<MTLCommandBuffer> command_buffer,
                                id<MTLRenderPipelineState> pipeline,
                                id<MTLTexture> target,
                                id<MTLTexture> source,
                                const PSParams *params,
                                const PSGodrayMarchArgs *args) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];
   [encoder setFragmentTexture:source atIndex:0];
   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder setFragmentBytes:args length:sizeof(*args) atIndex:1];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

static void encode_ssr_hierarchy(id<MTLCommandBuffer> command_buffer,
                                 id<MTLRenderPipelineState> pipeline,
                                 int slot,
                                 const PSParams *params) {
   // Only the render thread reaches here, and refresh (which builds the views)
   // runs on the same thread earlier in the grade, so no lock is needed.
   NSUInteger mip_count = g_ssr_depth_pyr[slot].mipmapLevelCount;

   for (NSUInteger level = 1; level < mip_count; level++) {
      id<MTLTexture> source = g_ssr_depth_views[slot][level - 1];
      id<MTLTexture> target = g_ssr_depth_views[slot][level];

      ps_fullscreen_encode(command_buffer, pipeline, target, MTLLoadActionDontCare,
                      source, nil, nil, nil, nil, nil, nil, nil, nil, params);
   }
}

static void probe_depth_once(id<MTLCommandBuffer> command_buffer, id<MTLTexture> depth) {
   static unsigned long long probe_tick = 0;
   BOOL should_probe = (probe_tick++ % 300) == 0;

   if (!should_probe) {
      return;
   }

   NSUInteger side = 16;
   NSUInteger origin_x = (depth.width > side) ? (depth.width - side) / 2 : 0;
   NSUInteger origin_y = (depth.height > side) ? (depth.height - side) / 2 : 0;
   NSUInteger row_bytes = side * sizeof(float);

   NSUInteger region_bytes = row_bytes * side;
   NSUInteger sky_y = depth.height / 10;

   id<MTLBuffer> readback = [depth.device newBufferWithLength:region_bytes * 2
                                                      options:MTLResourceStorageModeShared];

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:depth
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(origin_x, origin_y, 0)
              sourceSize:MTLSizeMake(side, side, 1)
                toBuffer:readback
       destinationOffset:0
  destinationBytesPerRow:row_bytes
destinationBytesPerImage:region_bytes];
   [blit copyFromTexture:depth
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(origin_x, sky_y, 0)
              sourceSize:MTLSizeMake(side, side, 1)
                toBuffer:readback
       destinationOffset:region_bytes
  destinationBytesPerRow:row_bytes
destinationBytesPerImage:region_bytes];
   [blit endEncoding];

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
      const float *values = (const float *)readback.contents;
      float minimum = 1.0f;
      float maximum = 0.0f;
      NSUInteger distinct_nonzero = 0;
      NSUInteger at_zero = 0;
      NSUInteger at_one = 0;

      for (NSUInteger index = 0; index < side * side; index++) {
         float value = values[index];
         minimum = fminf(minimum, value);
         maximum = fmaxf(maximum, value);

         if (value <= 0.0f) {
            at_zero++;
         } else if (value >= 1.0f) {
            at_one++;
         } else {
            distinct_nonzero++;
         }
      }

      const float *sky_values = values + side * side;
      float sky_minimum = 1.0f;
      float sky_maximum = 0.0f;

      for (NSUInteger index = 0; index < side * side; index++) {
         sky_minimum = fminf(sky_minimum, sky_values[index]);
         sky_maximum = fmaxf(sky_maximum, sky_values[index]);
      }

      char line[320];
      snprintf(line, sizeof(line), "depth probe pid=%d %lux%lu center16 min=%.6f max=%.6f interior=%lu zero=%lu one=%lu",
         getpid(),
         (unsigned long)depth.width,
         (unsigned long)depth.height,
         minimum, maximum,
         (unsigned long)distinct_nonzero,
         (unsigned long)at_zero,
         (unsigned long)at_one);

      size_t used = strlen(line);
      snprintf(line + used, sizeof(line) - used, " sky min=%.6f max=%.6f", sky_minimum, sky_maximum);
      ps_diag_write("/tmp/prismshade_depth.txt", line);
   }];
}

// The sharpening reading has to carry the params that produced it: the panel is
// in-process, so a number without its inputs proves nothing once someone is
// driving the controls mid-run.
static void probe_sharpen(id<MTLTexture> scene,
                          BOOL active,
                          const PSParams *params) {
   static unsigned long long sharp_tick = 0;
   BOOL should_probe = (sharp_tick++ % 300) == 0;

   if (!should_probe) {
      return;
   }

   char line[320];
   snprintf(line, sizeof(line), "sharp pid=%d active=%d %lux%lu mode=%.0f amount=%.2f radius=%.2f bias=%.2f thresh=%.3f overshoot=%.2f adapt=%.2f blend=%.0f clarity=%.2f cscale=%.2f debug=%.0f depthValid=%.1f",
      getpid(), active,
      (unsigned long)scene.width, (unsigned long)scene.height,
      params->sharpMode, params->sharpAmount, params->sharpRadius, params->sharpDetailBias,
      params->sharpThreshold, params->sharpOvershoot, params->sharpContrastAdapt,
      params->sharpBlendMode, params->clarityAmount, params->clarityScale,
      params->sharpDebugView, params->depthValid);
   ps_diag_write("/tmp/prismshade_sharp.txt", line);
}

// Rim light costs no pass of its own, so there is no target size to report. The
// reading that matters is which params were live: the panel is in-process, and a
// rim that looks absent is far more often a mask doing its job than a broken
// gate, so the masks have to be visible beside the result.
static void probe_rim(id<MTLTexture> scene, BOOL active, const PSParams *params) {
   static unsigned long long rim_tick = 0;
   BOOL should_probe = (rim_tick++ % 300) == 0;

   if (!should_probe) {
      return;
   }

   char line[352];
   snprintf(line, sizeof(line), "rim pid=%d active=%d %lux%lu mode=%.0f intensity=%.2f power=%.2f width=%.4f soft=%.2f thresh=%.3f taps=%.0f az=%.1f el=%.1f dir=%.2f wrap=%.2f mix=%.2f fade=%.2f-%.2f persp=%.2f env=%.2f hl=%.2f sh=%.2f blend=%.0f debug=%.0f depthValid=%.1f",
      getpid(), active,
      (unsigned long)scene.width, (unsigned long)scene.height,
      params->rimMode, params->rimIntensity, params->rimPower, params->rimWidth,
      params->rimSoftness, params->rimThreshold, params->rimTaps,
      params->rimLightAzimuth, params->rimLightElevation, params->rimDirectionality,
      params->rimWrap, params->rimContourMix, params->rimFadeStart, params->rimFadeEnd,
      params->rimPerspective, params->rimEnvTint, params->rimHighlightProtect,
      params->rimShadowMask, params->rimBlendMode, params->rimDebugView, params->depthValid);
   ps_diag_write("/tmp/prismshade_rim.txt", line);
}

static void probe_grade_pixels(id<MTLCommandBuffer> command_buffer,
                               id<MTLTexture> before,
                               id<MTLTexture> after,
                               const PSParams *params) {
   static unsigned long long pixel_tick = 0;
   BOOL should_probe = (pixel_tick++ % 300) == 0;

   if (!should_probe) {
      return;
   }

   NSUInteger before_bytes = ps_probe_texel_bytes(before.pixelFormat);
   NSUInteger after_bytes = ps_probe_texel_bytes(after.pixelFormat);

   if (before_bytes == 0 || after_bytes == 0) {
      return;
   }

   float bloom_intensity = params->bloomIntensity;
   float depth_valid = params->depthValid;
   float cg_enabled = params->cgEnabled;
   float cg_temp = params->cgTempK;
   float flare_enabled = params->flareEnabled;
   float flare_debug = params->flareDebugView;
   float flare_intensity = params->flareIntensity;
   float godray_enabled = params->godrays;
   float godray_debug = params->godrayDebugView;
   float godray_intensity = params->godrayIntensity;
   float godray_conf = params->godrayCurrentConf;
   unsigned int cg_flags = (unsigned int)params->cgFlags;

   id<MTLBuffer> before_buffer = [before.device newBufferWithLength:before_bytes options:MTLResourceStorageModeShared];
   id<MTLBuffer> after_buffer = [after.device newBufferWithLength:after_bytes options:MTLResourceStorageModeShared];

   MTLOrigin center = MTLOriginMake(before.width / 2, before.height / 2, 0);

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:before sourceSlice:0 sourceLevel:0 sourceOrigin:center sourceSize:MTLSizeMake(1, 1, 1)
               toBuffer:before_buffer destinationOffset:0 destinationBytesPerRow:before_bytes destinationBytesPerImage:before_bytes];
   [blit copyFromTexture:after sourceSlice:0 sourceLevel:0 sourceOrigin:center sourceSize:MTLSizeMake(1, 1, 1)
               toBuffer:after_buffer destinationOffset:0 destinationBytesPerRow:after_bytes destinationBytesPerImage:after_bytes];
   [blit endEncoding];

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      if (finished.status != MTLCommandBufferStatusCompleted) {
         return;
      }

      char raw_before[17] = {};
      char raw_after[17] = {};
      ps_probe_texel_hex((const uint8_t *)before_buffer.contents, before_bytes, raw_before, sizeof(raw_before));
      ps_probe_texel_hex((const uint8_t *)after_buffer.contents, after_bytes, raw_after, sizeof(raw_after));

      char line[352];
      snprintf(line, sizeof(line),
         "pixel pid=%d center before=0x%s after=0x%s changed=%d bloomIntensity=%.3f depthValid=%.1f cg=%.0f cgTemp=%.0f cgFlags=0x%02x flare=%.0f fdebug=%.0f fintensity=%.2f godray=%.0f gdebug=%.0f gintensity=%.2f gconf=%.2f",
         getpid(), raw_before, raw_after, strcmp(raw_before, raw_after) != 0, bloom_intensity, depth_valid,
         cg_enabled, cg_temp, cg_flags, flare_enabled, flare_debug, flare_intensity,
         godray_enabled, godray_debug, godray_intensity, godray_conf);
      ps_diag_write("/tmp/prismshade_pixels.txt", line);
   }];
}

// Banding cannot be read off a centre pixel, so debug view 5 replaces the scene
// with a gradient quantised onto every fourth code and this probe measures what
// came out the other side. Distinct values and the longest run of identical ones
// over a 256 pixel window are the whole reading: a banded staircase holds one
// value for the width of a band, and a working reconstruction plus dither breaks
// those plateaus into runs of about one. The params that produced the number
// ride along, because the panel is live and a reading without its inputs proves
// nothing.
static void probe_deband(id<MTLCommandBuffer> command_buffer,
                         id<MTLTexture> scene,
                         BOOL active,
                         const PSParams *params) {
   static unsigned long long deband_tick = 0;
   BOOL should_probe = (deband_tick++ % 300) == 0;

   if (!should_probe) {
      return;
   }

   if (!active) {
      char line[256];
      snprintf(line, sizeof(line), "deband pid=%d inactive enabled=%.0f strength=%.2f debug=%.0f",
               getpid(), params->debandEnabled, params->debandStrength, params->debandDebugView);
      ps_diag_write("/tmp/prismshade_deband.txt", line);
      return;
   }

   const NSUInteger sample_count = 256;

   if (scene.width < sample_count + 4) {
      return;
   }

   MTLPixelFormat format = scene.pixelFormat;
   NSUInteger texel_bytes = ps_probe_texel_bytes(format);

   if (texel_bytes == 0) {
      return;
   }

   NSUInteger row_bytes = sample_count * texel_bytes;
   id<MTLBuffer> row_buffer = [scene.device newBufferWithLength:row_bytes options:MTLResourceStorageModeShared];

   MTLOrigin origin = MTLOriginMake(scene.width / 2 - sample_count / 2, scene.height / 2, 0);

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:scene sourceSlice:0 sourceLevel:0 sourceOrigin:origin
              sourceSize:MTLSizeMake(sample_count, 1, 1)
                toBuffer:row_buffer destinationOffset:0
       destinationBytesPerRow:row_bytes destinationBytesPerImage:row_bytes];
   [blit endEncoding];

   PSParams reading = *params;
   unsigned long width = (unsigned long)scene.width;
   unsigned long height = (unsigned long)scene.height;

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      if (finished.status != MTLCommandBufferStatusCompleted) {
         return;
      }

      const uint8_t *texels = (const uint8_t *)row_buffer.contents;
      unsigned int codes[sample_count];

      for (NSUInteger index = 0; index < sample_count; index++) {
         codes[index] = (unsigned int)lround(ps_probe_red_level(format, texels + index * texel_bytes));
      }

      unsigned int distinct = 0;
      unsigned int longest_run = 0;
      unsigned int current_run = 0;
      unsigned int previous = 0xFFFFFFFFu;

      for (NSUInteger index = 0; index < sample_count; index++) {
         unsigned int red = codes[index];

         if (index == 0 || red != previous) {
            distinct += 1;
            current_run = 1;
         } else {
            current_run += 1;
         }

         if (current_run > longest_run) {
            longest_run = current_run;
         }

         previous = red;
      }

      // Distinct values and run length only prove that noise reached the target,
      // which dither alone would do without reconstructing anything. Averaging
      // the row in blocks first cancels the dither and leaves the underlying
      // signal: a staircase keeps its steps through the average and stays off
      // the ideal line, while a reconstructed ramp collapses onto it. This is
      // the number that separates the two halves of the algorithm.
      const NSUInteger block_size = 8;
      const NSUInteger block_count = sample_count / block_size;

      double block_mean[32];

      for (NSUInteger block = 0; block < block_count; block++) {
         double sum = 0.0;

         for (NSUInteger index = 0; index < block_size; index++) {
            sum += (double)codes[block * block_size + index];
         }

         block_mean[block] = sum / (double)block_size;
      }

      double sum_x = 0.0;
      double sum_y = 0.0;
      double sum_xx = 0.0;
      double sum_xy = 0.0;

      for (NSUInteger block = 0; block < block_count; block++) {
         double x = (double)block;

         sum_x += x;
         sum_y += block_mean[block];
         sum_xx += x * x;
         sum_xy += x * block_mean[block];
      }

      double n = (double)block_count;
      double denominator = n * sum_xx - sum_x * sum_x;
      double slope = denominator != 0.0 ? (n * sum_xy - sum_x * sum_y) / denominator : 0.0;
      double intercept = (sum_y - slope * sum_x) / n;
      double squared_error = 0.0;

      for (NSUInteger block = 0; block < block_count; block++) {
         double residual = block_mean[block] - (slope * (double)block + intercept);

         squared_error += residual * residual;
      }

      double line_error = sqrt(squared_error / n);

      g_deband_ramp_runs = (float)longest_run;
      g_deband_ramp_distinct = (float)distinct;
      g_deband_ramp_line_error = (float)line_error;

      char line[400];
      snprintf(line, sizeof(line),
         "deband pid=%d %lux%lu %s distinct=%u maxrun=%u linerr=%.3f strength=%.2f thresholdY=%.2f thresholdC=%.2f range=%.1f iter=%.0f mode=%.0f dither=%.0f/%.2f animate=%.0f guard=%.2f maxdelta=%.1f prefilter=%.2f sky=%.2f shadow=%.2f debug=%.0f depthValid=%.1f",
         getpid(), width, height,
         reading.debandDebugView > 4.5f ? "ramp" : "scene",
         distinct, longest_run, line_error,
         reading.debandStrength, reading.debandThresholdY, reading.debandThresholdC,
         reading.debandRange, reading.debandIterations, reading.debandSampleMode,
         reading.debandDitherMode, reading.debandDitherAmount, reading.debandAnimate,
         reading.debandGradientGuard, reading.debandMaxDelta, reading.debandPrefilter,
         reading.debandSkyBoost, reading.debandShadowBoost,
         reading.debandDebugView, reading.depthValid);
      ps_diag_write("/tmp/prismshade_deband.txt", line);
   }];
}

// The overlay encodes from the present hook, and creating its encoder re-enters
// the render-command-encoder hook on this same thread while a grade is already
// holding g_resource_lock. os_unfair_lock is not recursive, so that path aborts
// the process rather than blocking. Refuse the nested grade instead: the outer
// one is already producing the frame.
static thread_local int g_grade_depth = 0;

// The guard above only sees its own thread. This counts grades that begin while another
// thread is inside one, which the shared targets and pending scene do not support.
static _Atomic int g_grades_in_flight = 0;
static _Atomic unsigned long long g_overlapping_grades = 0;

struct PSGradeScope {
   PSGradeScope() {
      g_grade_depth++;

      int already_inside = g_grades_in_flight++;

      if (already_inside > 0) {
         unsigned long long overlaps = ++g_overlapping_grades;

         if (overlaps == 1) {
            ps_diag_write("/tmp/prismshade_scene.txt", "THREADS first grade begun while another thread was still inside one");
         }
      }
   }

   ~PSGradeScope() {
      g_grades_in_flight--;
      g_grade_depth--;
   }
};

// Temporal convergence probe: reads back a fixed row of SSR texels every few
// grades and logs the mean |delta| against the previous readback. On a static
// scene with the jitter animated, history ON must drive the delta toward zero
// within the jitter cycle, while history weight 0 leaves it pinned at the
// jitter noise floor. The params that produced each reading ride along so the
// number stays self-controlled.
#define PS_SSR_PROBE_TEXELS 8

static void probe_ssr_convergence(id<MTLCommandBuffer> command_buffer,
                                  id<MTLTexture> resolved,
                                  const PSParams *params) {
   static unsigned long long ssr_probe_tick = 0;
   BOOL should_probe = (ssr_probe_tick++ % 8) == 0;

   if (!should_probe) {
      return;
   }

   const NSUInteger texel_bytes = 8;

   // Same 3-deep shared-buffer ring the AE readback uses: handlers land in
   // submission order on Roblox's single queue and probes fire every 8th
   // present, so a slot is long drained before its reuse comes around.
   static id<MTLBuffer> probe_ring[3] = {nil, nil, nil};
   static unsigned int probe_slot = 0;

   id<MTLBuffer> readback = probe_ring[probe_slot % 3];

   BOOL belongs_to_another_device = readback != nil && readback.device != resolved.device;

   if (readback == nil || belongs_to_another_device) {
      readback = [resolved.device newBufferWithLength:texel_bytes * PS_SSR_PROBE_TEXELS
                                              options:MTLResourceStorageModeShared];
      probe_ring[probe_slot % 3] = readback;
   }

   probe_slot++;

   NSUInteger row_y = resolved.height / 2;
   NSUInteger span = resolved.width / (PS_SSR_PROBE_TEXELS + 1);

   if (span < 1) {
      span = 1;
   }

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   for (NSUInteger index = 0; index < PS_SSR_PROBE_TEXELS; index++) {
      NSUInteger column = span * (index + 1);

      if (column >= resolved.width) {
         column = resolved.width - 1;
      }

      [blit copyFromTexture:resolved
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(column, row_y, 0)
                 sourceSize:MTLSizeMake(1, 1, 1)
                   toBuffer:readback
          destinationOffset:texel_bytes * index
     destinationBytesPerRow:texel_bytes
   destinationBytesPerImage:texel_bytes];
   }

   [blit endEncoding];

   float temporal_enabled = params->ssrTemporalEnabled;
   float history_weight = params->ssrHistoryWeight;
   float frame_index = params->ssrFrameIndex;

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
      static float previous_values[PS_SSR_PROBE_TEXELS * 4];
      static BOOL has_previous = NO;
      static os_unfair_lock probe_lock = OS_UNFAIR_LOCK_INIT;

      const __fp16 *packed = (const __fp16 *)readback.contents;
      float values[PS_SSR_PROBE_TEXELS * 4];

      for (int channel = 0; channel < PS_SSR_PROBE_TEXELS * 4; channel++) {
         values[channel] = (float)packed[channel];
      }

      os_unfair_lock_lock(&probe_lock);

      float mean_delta = 0.0f;
      float mean_confidence = 0.0f;
      BOOL can_report = has_previous;

      if (can_report) {
         for (int channel = 0; channel < PS_SSR_PROBE_TEXELS * 4; channel++) {
            mean_delta += fabsf(values[channel] - previous_values[channel]);
         }

         mean_delta /= (float)(PS_SSR_PROBE_TEXELS * 4);
      }

      for (int texel = 0; texel < PS_SSR_PROBE_TEXELS; texel++) {
         mean_confidence += values[texel * 4 + 3];
      }

      mean_confidence /= (float)PS_SSR_PROBE_TEXELS;

      memcpy(previous_values, values, sizeof(previous_values));
      has_previous = YES;

      os_unfair_lock_unlock(&probe_lock);

      if (!can_report) {
         return;
      }

      char line[256];
      snprintf(line, sizeof(line),
         "SSR probe pid=%d meanDelta=%.5f meanConf=%.4f temporal=%.0f histWeight=%.2f frame=%.0f",
         getpid(), mean_delta, mean_confidence, temporal_enabled, history_weight, frame_index);
      ps_diag_write("/tmp/prismshade_pixels.txt", line);
   }];
}

void ps_render_scene_grade(id<MTLCommandBuffer> command_buffer, id<MTLTexture> scene, id<MTLTexture> depth,
                           uint64_t scene_epoch, const PSFrameCamera *camera) {
   if (scene == nil) {
      return;
   }

   if (g_grade_depth > 0) {
      ps_diag_write("/tmp/prismshade_scene.txt", "GRADE re-entry refused");

      return;
   }

   PSGradeScope grade_scope;

   id<MTLDevice> device = scene.device;

   os_unfair_lock_lock(&g_resource_lock);

   adopt_render_device_locked(device);
   build_pipeline_if_needed(device, scene.pixelFormat);
   refresh_intermediate_if_needed(device, scene);

   id<MTLRenderPipelineState> composite = g_pipelines.composite;
   id<MTLRenderPipelineState> bright = g_pipelines.bright;
   id<MTLRenderPipelineState> down = g_pipelines.downsample;
   id<MTLRenderPipelineState> up = g_pipelines.upsample;
   id<MTLTexture> intermediate = g_intermediate;
   id<MTLTexture> mips[PS_BLOOM_MIPS];
   for (int level = 0; level < PS_BLOOM_MIPS; level++) {
      mips[level] = g_bloom_mips[level];
   }

   BOOL repeats_render = ps_clean_scene_holds(g_clean_scene, (__bridge const void *)scene, scene_epoch);

   os_unfair_lock_unlock(&g_resource_lock);

   BOOL pipelines_ready = composite != nil && bright != nil && down != nil && up != nil && intermediate != nil;

   if (!pipelines_ready) {
      return;
   }

   PSParams params = ps_params_snapshot();
   params.time = ps_elapsed_seconds();
   params.sqrtEncoded = 1.0f;

   // The scene signature grades about 2.5 times per present, but ssrFrameIndex
   // steps once per present in the drawable hook, so it tokenizes a present.
   // AO, GI, DoF and the two meters gate on it the way SSR/flare/god rays do.
   unsigned int present_token = (unsigned int)fmaxf(params.ssrFrameIndex, 0.0f);

   // The sharpen and deband targets are resolved up here rather than at the
   // composite, since they decide which pass writes into the scene texture.
   // Flare, god ray and rim actives are taken in their param form here because
   // their failure overrides have not run yet; a broken flare or god ray
   // pipeline is the only case that diverges, and there the image is broken
   // regardless.
   BOOL rim_active = params.rimEnabled > 0.5f && params.rimIntensity > 0.0f;

   BOOL flare_debug_req = params.enabled >= 0.5f && params.flareEnabled >= 0.5f
      && params.flareIntensity > 0.0f && params.flareDebugView > 0.5f;
   BOOL godray_debug_req = params.enabled >= 0.5f && params.godrays >= 0.5f
      && params.godrayDebugView > 0.5f;
   BOOL neural_debug_req = params.enabled >= 0.5f && params.neuralEnabled >= 0.5f
      && params.neuralDebugView > 0.5f;

   BOOL other_debug_active = params.aoDebugView > 0.5f || params.ssrDebugView > 0.5f
      || params.giDebugView > 0.5f || params.aeDebugView > 0.5f
      || params.dofDebugView > 0.5f || params.lutDebugView > 0.5f
      || flare_debug_req || godray_debug_req || neural_debug_req
      || (rim_active && params.rimDebugView > 0.5f && params.rimDebugView < 4.5f);

   BOOL deband_wanted = params.enabled >= 0.5f && params.debandEnabled >= 0.5f
      && (params.debandStrength > 0.0f
          || (params.debandDitherMode >= 0.5f && params.debandDitherAmount > 0.0f)
          || params.debandDebugView > 0.5f)
      && !other_debug_active;

   BOOL sharp_wanted = params.enabled >= 0.5f && params.sharpEnabled >= 0.5f
      && (params.sharpAmount > 0.0f || params.clarityAmount > 0.0f || params.sharpDebugView > 0.5f)
      && !other_debug_active
      && !(deband_wanted && params.debandDebugView > 0.5f
           && ps_param_int(params.debandDebugView + 0.5f) != 4);

   os_unfair_lock_lock(&g_resource_lock);
   if (sharp_wanted) {
      refresh_sharp_if_needed(device, scene);
   } else {
      release_sharp_targets();
      release_clarity_targets();
   }
   if (deband_wanted) {
      refresh_deband_if_needed(device, scene);
   } else {
      release_deband_targets();
   }
   id<MTLRenderPipelineState> sharpen = g_pipelines.sharpen;
   id<MTLTexture> sharp_target = g_sharp_target;
   id<MTLRenderPipelineState> deband = g_pipelines.deband;
   id<MTLTexture> deband_target = g_deband_target;
   os_unfair_lock_unlock(&g_resource_lock);

   BOOL sharp_active = sharp_wanted && sharpen != nil && sharp_target != nil;
   BOOL deband_active = deband_wanted && deband != nil && deband_target != nil;

   // Retargeting is what keeps the chain free of extra copies: whichever pass is
   // last performs the write into the scene, and the ones ahead of it land in
   // the next link's input instead.
   id<MTLTexture> sharpen_target = deband_active ? deband_target : scene;
   id<MTLTexture> composite_target = sharp_active ? sharp_target
      : (deband_active ? deband_target : scene);

   // Every pass reads the scene as rendered from the intermediate copy, because the
   // grade is written back into the scene. A scene that reaches this composite again
   // without a new render (the Home screen) holds the last grade, but the copy still
   // holds the render, so a repeat grades from it instead of grading a grade.
   if (repeats_render) {
      g_grade_repeat_count++;
   } else {
      id<MTLBlitCommandEncoder> blit_encoder = [command_buffer blitCommandEncoder];
      [blit_encoder copyFromTexture:scene toTexture:intermediate];
      [blit_encoder endEncoding];

      os_unfair_lock_lock(&g_resource_lock);
      ps_clean_scene_record(g_clean_scene, (__bridge const void *)scene, scene_epoch);
      os_unfair_lock_unlock(&g_resource_lock);
   }

   BOOL ae_active = params.enabled >= 0.5f && params.aeEnabled >= 0.5f;

   // Every pass in this buffer reads the same adapted EV, including the
   // brightpass, so bloom keys off the image the composite will produce.
   params.aeCurrentEV = ps_auto_exposure_update(
      &g_auto_exposure_effect, command_buffer, &g_pipelines, intermediate,
      present_token, ae_active, &params);

   ps_grade_resolve(&params);

   BOOL bloom_active = params.enabled >= 0.5f && params.bloomIntensity > 0.0f;

   if (bloom_active) {
      ps_fullscreen_encode(command_buffer, bright, mips[0], MTLLoadActionDontCare, intermediate, nil, nil, nil, nil, nil, nil, nil, nil, &params);

      for (int level = 1; level < PS_BLOOM_MIPS; level++) {
         ps_fullscreen_encode(command_buffer, down, mips[level], MTLLoadActionDontCare, mips[level - 1], nil, nil, nil, nil, nil, nil, nil, nil, &params);
      }

      for (int level = PS_BLOOM_MIPS - 1; level > 0; level--) {
         ps_fullscreen_encode(command_buffer, up, mips[level - 1], MTLLoadActionLoad, mips[level], nil, nil, nil, nil, nil, nil, nil, nil, &params);
      }
   }

   id<MTLTexture> bloom_source = bloom_active ? mips[0] : intermediate;

   BOOL depth_usable = depth != nil && depth.sampleCount == 1;

   os_unfair_lock_lock(&g_resource_lock);
   id<MTLTexture> depth_source = depth_usable ? depth : depth_dummy_for(device);
   os_unfair_lock_unlock(&g_resource_lock);

   params.depthValid = depth_usable ? 1.0f : 0.0f;

   if (depth_usable) {
      probe_depth_once(command_buffer, depth);
   }

   // Lens flare. The whole chain runs on its own bright pass at flareRenderScale
   // and resolves into ONE texture, so the composite gains a single binding.
   // It is evaluated once per PRESENT and reused by the later grades of the same
   // present: Roblox's scene signature matches about 2.5 times per present, so
   // without the gate every pass here would be paid 2.5 times for an identical
   // result and the temporal blend would compound against itself.
   BOOL flare_active = params.enabled >= 0.5f && params.flareEnabled >= 0.5f
      && params.flareIntensity > 0.0f;

   id<MTLTexture> flare_source = nil;

   if (flare_active) {
      float flare_scale = params.flareRenderScale;

      if (flare_scale < 0.25f || flare_scale > 1.0f) {
         flare_scale = 0.25f;
      }

      NSUInteger flare_width = (NSUInteger)((float)scene.width * flare_scale);
      NSUInteger flare_height = (NSUInteger)((float)scene.height * flare_scale);

      if (flare_width < 4) {
         flare_width = 4;
      }
      if (flare_height < 4) {
         flare_height = 4;
      }

      os_unfair_lock_lock(&g_resource_lock);
      refresh_flare_if_needed(device, flare_width, flare_height);
      id<MTLRenderPipelineState> flare_prepare = g_pipelines.flare_prepare;
      id<MTLRenderPipelineState> flare_ghosts = g_pipelines.flare_ghosts;
      id<MTLRenderPipelineState> flare_resolve = g_pipelines.flare_resolve;
      id<MTLTexture> flare_prepared = g_flare_prepared;
      id<MTLTexture> flare_streak = g_flare_streak;
      id<MTLTexture> flare_ghost_target = g_flare_ghosts;
      id<MTLTexture> flare_output = g_flare_output;
      id<MTLTexture> flare_history = g_flare_history;
      BOOL history_primed = g_flare_history_primed;
      os_unfair_lock_unlock(&g_resource_lock);

      BOOL flare_ready = flare_prepare != nil && flare_ghosts != nil && flare_resolve != nil
         && g_pipelines.flare_streak != nil && g_pipelines.flare_streak_add != nil
         && flare_prepared != nil && flare_output != nil;

      if (flare_ready) {
         unsigned int flare_token = (unsigned int)fmaxf(params.ssrFrameIndex, 0.0f);
         BOOL process_flare = flare_token != g_flare_last_processed_frame;

         params.flareFrameToken = (float)flare_token;

         if (process_flare) {
            id<MTLTexture> prepare_sources[2] = { intermediate, depth_source };

            encode_flare_pass(command_buffer, flare_prepare, flare_prepared, MTLLoadActionDontCare,
                              prepare_sources, 2, &params, NULL);

            // The 1x1 top mip is the mean bright-source level, which is the honest
            // answer to "is anything passing the threshold" - the alternative is
            // staring at the frame and guessing.
            // The chain feeds the ghosts, the halo and pass 0 of the streak. With
            // none of those live it is nine levels of downsample serving nothing
            // but the diagnostic average, which does not need every frame.
            BOOL mips_consumed = params.ghostEnabled >= 0.5f || params.haloEnabled >= 0.5f
               || (params.streakEnabled >= 0.5f && params.streakAmount > 0.0f
                   && params.streakSoftness > 0.0f);
            BOOL generate_mips = mips_consumed || (g_flare_processed_count % 60) == 0;

            NSUInteger readback_slot = g_flare_readback_cursor % PS_AE_READBACK_RING;
            id<MTLBuffer> flare_readback = generate_mips ? g_flare_readback[readback_slot] : nil;
            NSUInteger top_mip = g_flare_mip_count > 0 ? g_flare_mip_count - 1 : 0;

            if (generate_mips) {
               g_flare_readback_cursor += 1;
            }

            id<MTLBlitCommandEncoder> flare_mips = [command_buffer blitCommandEncoder];

            if (generate_mips) {
               [flare_mips generateMipmapsForTexture:flare_prepared];
            }

            if (flare_readback != nil) {
               [flare_mips copyFromTexture:flare_prepared
                               sourceSlice:0
                               sourceLevel:top_mip
                              sourceOrigin:MTLOriginMake(0, 0, 0)
                                sourceSize:MTLSizeMake(1, 1, 1)
                                  toBuffer:flare_readback
                         destinationOffset:0
                    destinationBytesPerRow:sizeof(__fp16) * 4
                  destinationBytesPerImage:sizeof(__fp16) * 4];
            }

            [flare_mips endEncoding];

            if (flare_readback != nil) {
               [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
                  const __fp16 *packed = (const __fp16 *)flare_readback.contents;
                  float mean = ((float)packed[0] + (float)packed[1] + (float)packed[2]) / 3.0f;

                  g_flare_source_mean = mean;
               }];
            }

            float mip_span = (float)flare_prepared.mipmapLevelCount - 1.0f;
            float flare_aspect = (float)flare_width / (float)MAX(flare_height, (NSUInteger)1);

            BOOL streak_active = params.streakEnabled >= 0.5f && params.streakAmount > 0.0f;

            if (streak_active) {
               int blades = (int)fminf(fmaxf(roundf(params.streakBlades), 1.0f), 6.0f);
               int quality = (int)fminf(fmaxf(roundf(params.streakQuality), 1.0f), 4.0f);

               // A two-sided blade already covers its opposite, so half a turn
               // spaces them evenly. A one-sided blade does not, and the same
               // spacing would stack every arm into one half of the frame.
               float spacing = params.streakSymmetry >= 0.5f ? 360.0f / (float)blades
                                                             : 180.0f / (float)blades;

               for (int blade = 0; blade < blades; blade++) {
                  float blade_angle = params.streakAngle + spacing * (float)blade
                     + params.streakSkew * (float)blade;

                  encode_flare_streak_blade(command_buffer, &params, blade_angle, quality,
                                            flare_aspect, mip_span, blade == 0);
               }
            }

            BOOL ghosts_active = params.ghostEnabled >= 0.5f || params.haloEnabled >= 0.5f;

            if (ghosts_active) {
               id<MTLTexture> ghost_sources[1] = { flare_prepared };

               encode_flare_pass(command_buffer, flare_ghosts, flare_ghost_target, MTLLoadActionDontCare,
                                 ghost_sources, 1, &params, NULL);
               g_flare_encoded_passes += 1;
            }

            // History is only trustworthy once a resolved frame has landed in
            // it. A private texture's contents are undefined, so an unprimed
            // blend is a one-frame garbage flash rather than a smooth start.
            PSParams resolve_params = params;

            if (!history_primed) {
               resolve_params.flareTemporal = 0.0f;
            }
            if (!streak_active) {
               resolve_params.streakAmount = 0.0f;
            }
            if (!ghosts_active) {
               resolve_params.ghostEnabled = 0.0f;
               resolve_params.haloEnabled = 0.0f;
            }

            id<MTLTexture> resolve_sources[4] = { flare_streak, flare_ghost_target, flare_history, flare_prepared };

            encode_flare_pass(command_buffer, flare_resolve, flare_output, MTLLoadActionDontCare,
                              resolve_sources, 4, &resolve_params, NULL);
            g_flare_encoded_passes += 2;

            // Debug views return diagnostic images. Feeding one into history
            // means closing the view blends a grayscale mask into the flare for
            // several frames afterwards.
            int flare_debug_view = ps_param_int(roundf(params.flareDebugView));
            BOOL debug_image_active = flare_debug_view >= 2 && flare_debug_view <= 6;

            if (debug_image_active) {
               resolve_params.flareTemporal = 0.0f;
            }

            if (params.flareTemporal > 0.0f && !debug_image_active) {
               id<MTLBlitCommandEncoder> history_copy = [command_buffer blitCommandEncoder];
               [history_copy copyFromTexture:flare_output toTexture:flare_history];
               [history_copy endEncoding];

               os_unfair_lock_lock(&g_resource_lock);
               g_flare_history_primed = YES;
               os_unfair_lock_unlock(&g_resource_lock);
            } else if (params.flareTemporal <= 0.0f) {
               // History stops being written the moment smoothing is off, so it
               // stops being trustworthy too: without this, switching temporal
               // back on replays a frame that could be minutes old.
               os_unfair_lock_lock(&g_resource_lock);
               g_flare_history_primed = NO;
               os_unfair_lock_unlock(&g_resource_lock);
            }

            g_flare_last_processed_frame = flare_token;
            g_flare_processed_count += 1;
         } else {
            g_flare_cached_grade_count += 1;
         }

         flare_source = flare_output;
      }
   } else if (g_flare_output != nil) {
      // Only the render thread mutates these, so the nil test outside the lock
      // is safe - and it keeps a disabled feature from taking the resource lock
      // roughly 150 times a second to free nothing.
      os_unfair_lock_lock(&g_resource_lock);
      release_flare_targets();
      os_unfair_lock_unlock(&g_resource_lock);
   }

   if (flare_source == nil) {
      os_unfair_lock_lock(&g_resource_lock);
      flare_source = ao_dummy_for(device);
      os_unfair_lock_unlock(&g_resource_lock);

      flare_active = NO;
      params.flareEnabled = 0.0f;
   }

   // God rays. The sun is measured off the image, not projected: the prepare
   // pass writes the radiance pack and a centroid meter from the same taps, and
   // the mip chain reduces the meter to a single texel the CPU reads back. Like
   // the flare chain it evaluates once per PRESENT, because Roblox's scene
   // signature grades about 2.5 times per present and a temporal blend paid
   // that often compounds against itself.
   BOOL godray_active = params.enabled >= 0.5f && params.godrays >= 0.5f
      && (params.godrayIntensity > 0.0f || params.godrayDebugView > 0.5f);

   id<MTLTexture> godray_source = nil;

   if (godray_active) {
      float godray_scale = params.godrayRenderScale;

      if (godray_scale < 0.25f || godray_scale > 1.0f) {
         godray_scale = 0.5f;
      }

      NSUInteger godray_width = (NSUInteger)((float)scene.width * godray_scale);
      NSUInteger godray_height = (NSUInteger)((float)scene.height * godray_scale);

      if (godray_width < 8) {
         godray_width = 8;
      }
      if (godray_height < 8) {
         godray_height = 8;
      }

      os_unfair_lock_lock(&g_resource_lock);
      refresh_godray_if_needed(device, godray_width, godray_height);
      id<MTLRenderPipelineState> godray_prepare = g_pipelines.godray_prepare;
      id<MTLRenderPipelineState> godray_march = g_pipelines.godray_march;
      id<MTLRenderPipelineState> godray_resolve = g_pipelines.godray_resolve;
      id<MTLTexture> godray_prepared = g_godray_prepared;
      id<MTLTexture> godray_meter = g_godray_meter;
      id<MTLTexture> godray_target = g_godray_target;
      id<MTLTexture> godray_scratch_a = g_godray_scratch_a;
      id<MTLTexture> godray_scratch_b = g_godray_scratch_b;
      id<MTLTexture> godray_history = g_godray_history;
      NSUInteger godray_mips = g_godray_mip_count;
      BOOL godray_history_primed = g_godray_history_primed;
      os_unfair_lock_unlock(&g_resource_lock);

      BOOL godray_ready = godray_prepare != nil && godray_march != nil && godray_resolve != nil
         && godray_prepared != nil && godray_meter != nil && godray_target != nil
         && godray_scratch_a != nil && godray_scratch_b != nil && godray_history != nil;

      if (godray_ready) {
         unsigned int godray_token = (unsigned int)fmaxf(params.ssrFrameIndex, 0.0f);
         BOOL process_godray = godray_token != g_godray_last_processed_frame;

         params.godrayFrameToken = (float)godray_token;

         // The eased position lives in atomics the completion handler owns, so
         // the encode uses the newest measurement rather than whatever the
         // snapshot carried when this grade started.
         params.godrayCurrentX = g_godray_sun_x;
         params.godrayCurrentY = g_godray_sun_y;
         params.godrayCurrentConf = g_godray_sun_confidence;

         if (process_godray) {
            id<MTLTexture> prepare_sources[2] = { intermediate, depth_source };

            ps_fullscreen_encode_mrt_list(command_buffer, godray_prepare, godray_prepared, godray_meter,
                                     prepare_sources, 2, &params);

            NSUInteger readback_slot = g_godray_readback_cursor % PS_AE_READBACK_RING;
            id<MTLBuffer> godray_readback = g_godray_readback[readback_slot];
            NSUInteger top_mip = godray_mips > 0 ? godray_mips - 1 : 0;

            g_godray_readback_cursor += 1;

            id<MTLBlitCommandEncoder> godray_mip_encoder = [command_buffer blitCommandEncoder];
            [godray_mip_encoder generateMipmapsForTexture:godray_prepared];
            [godray_mip_encoder generateMipmapsForTexture:godray_meter];

            if (godray_readback != nil) {
               [godray_mip_encoder copyFromTexture:godray_meter
                                       sourceSlice:0
                                       sourceLevel:top_mip
                                      sourceOrigin:MTLOriginMake(0, 0, 0)
                                        sourceSize:MTLSizeMake(1, 1, 1)
                                          toBuffer:godray_readback
                                 destinationOffset:0
                            destinationBytesPerRow:sizeof(__fp16) * 4
                          destinationBytesPerImage:sizeof(__fp16) * 4];
            }

            [godray_mip_encoder endEncoding];

            if (godray_readback != nil) {
               PSParams readback_params = params;

               [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
                  godray_resolve_readback(godray_readback, &readback_params);
               }];
            }

            int godray_samples = ps_param_int(roundf(params.godraySamples));

            if (godray_samples < 4) {
               godray_samples = 4;
            }
            if (godray_samples > 96) {
               godray_samples = 96;
            }

            float godray_length = fmaxf(params.godrayLength, 0.0f);
            BOOL two_pass = params.godrayQuality >= 0.5f;

            // Two passes compose: the first averages a fine window one coarse
            // step wide, the second strides those windows across the whole
            // travel. 2N fetches therefore cover N*N sample positions, which is
            // where the smoothness comes from at a sane tap count.
            PSGodrayMarchArgs march_args;
            march_args.reach = two_pass ? godray_length / (float)godray_samples : godray_length;
            march_args.lodSpan = godray_mips > 1 ? (float)(godray_mips - 1) : 0.0f;
            march_args.phase = (float)godray_token;
            march_args.pass = 0.0f;

            encode_godray_march(command_buffer, godray_march, godray_scratch_a, godray_prepared,
                                &params, &march_args);

            id<MTLTexture> march_result = godray_scratch_a;

            if (two_pass) {
               march_args.reach = godray_length;
               march_args.lodSpan = 0.0f;
               march_args.phase = (float)godray_token + 0.5f;
               march_args.pass = 1.0f;

               encode_godray_march(command_buffer, godray_march, godray_scratch_b, godray_scratch_a,
                                   &params, &march_args);

               march_result = godray_scratch_b;
            }

            PSParams resolve_params = params;

            // A private texture's contents are undefined, so history cannot be
            // blended before it has been written once.
            if (!godray_history_primed) {
               resolve_params.godrayTemporal = 0.0f;
            }

            id<MTLTexture> resolve_sources[3] = { march_result, godray_history, godray_prepared };

            ps_fullscreen_encode_list(command_buffer, godray_resolve, godray_target, MTLLoadActionDontCare,
                                 resolve_sources, 3, &resolve_params);

            if (params.godrayTemporal > 0.5f) {
               id<MTLBlitCommandEncoder> history_copy = [command_buffer blitCommandEncoder];
               [history_copy copyFromTexture:godray_target toTexture:godray_history];
               [history_copy endEncoding];

               os_unfair_lock_lock(&g_resource_lock);
               g_godray_history_primed = YES;
               os_unfair_lock_unlock(&g_resource_lock);
            } else {
               // History stops being written the moment smoothing is off, so it
               // stops being trustworthy too.
               os_unfair_lock_lock(&g_resource_lock);
               g_godray_history_primed = NO;
               os_unfair_lock_unlock(&g_resource_lock);
            }

            g_godray_last_processed_frame = godray_token;
            g_godray_processed_count += 1;
         } else {
            g_godray_cached_grade_count += 1;
         }

         godray_source = godray_target;
      }
   } else if (g_godray_target != nil) {
      os_unfair_lock_lock(&g_resource_lock);
      release_godray_targets();
      os_unfair_lock_unlock(&g_resource_lock);
   }

   if (godray_source == nil) {
      os_unfair_lock_lock(&g_resource_lock);
      godray_source = ao_dummy_for(device);
      os_unfair_lock_unlock(&g_resource_lock);

      godray_active = NO;
      params.godrays = 0.0f;
   }

   BOOL dof_enabled = params.enabled >= 0.5f && params.dofEnabled >= 0.5f && depth_usable;

   BOOL ssr_feature_enabled = params.enabled >= 0.5f && params.ssrEnabled >= 0.5f;
   BOOL ssr_has_visible_output = params.ssrIntensity > 0.0f || params.ssrDebugView > 0.5f;
   BOOL ssr_active = ssr_feature_enabled && ssr_has_visible_output && depth_usable;
   BOOL ray_wanted = ssr_active && params.rtMode >= 0.5f;

   prepare_ray_frame(device, ray_wanted, present_token, scene.width, scene.height, &params);

   ps_dof_focus_update(&g_dof_focus_effect, command_buffer, &g_pipelines,
                       depth_source, present_token, dof_enabled, &params);
   ps_dof_focus_state(&g_dof_focus_effect, &params.dofCurrentFocus,
                      &params.dofMeasuredFocus);

   PSAOOutput ao_output = ps_ao_effect_encode(
      &g_ao_effect, command_buffer, &g_pipelines, intermediate, depth_source,
      scene.width, scene.height, depth_usable, present_token, &params);
   BOOL ao_active = ao_output.active;
   id<MTLTexture> ao_source = ao_output.occlusion;
   id<MTLTexture> ao_prepared_source = ao_output.prepared;

   if (!ao_active) {
      params.aoEnabled = 0.0f;
   }

   id<MTLTexture> ssr_source = nil;
   id<MTLTexture> ssr_prepared_source = nil;
   id<MTLTexture> ssr_metadata_source = nil;

   if (!ssr_active) {
      params.ssrEnabled = 0.0f;
   }

   if (ssr_active) {
      float ssr_scale = fminf(fmaxf(params.ssrRenderScale, 0.25f), 1.0f);
      params.ssrRenderScale = ssr_scale;

      NSUInteger ssr_width = (NSUInteger)((float)scene.width * ssr_scale);
      NSUInteger ssr_height = (NSUInteger)((float)scene.height * ssr_scale);

      if (ssr_width < 1) {
         ssr_width = 1;
      }
      if (ssr_height < 1) {
         ssr_height = 1;
      }

      BOOL temporal_on = params.ssrTemporalEnabled >= 0.5f;
      BOOL history_weight_positive = params.ssrHistoryWeight > 0.0f;
      BOOL raw_trace = (int)roundf(params.ssrDebugView) == 3;
      BOOL temporal_accumulation = temporal_on && history_weight_positive && !raw_trace;
      unsigned int frame_token = (unsigned int)fmaxf(params.ssrFrameIndex, 0.0f);

      os_unfair_lock_lock(&g_resource_lock);
      refresh_ssr_if_needed(device, ssr_width, ssr_height);

      BOOL scale_changed = fabsf(g_ssr_previous_scale - ssr_scale) > 1e-4f;
      BOOL fov_changed = fabsf(g_ssr_previous_fov - params.aoFov) > 1e-4f;
      float temporal_state = temporal_accumulation ? 1.0f : 0.0f;
      BOOL temporal_changed = fabsf(g_ssr_previous_temporal - temporal_state) > 1e-4f;
      BOOL traversal_changed = fabsf(g_ssr_previous_traversal - params.ssrTraversalMode) > 1e-4f;
      BOOL detail_mip_changed = fabsf(g_ssr_previous_detail_mip - params.ssrMostDetailedMip) > 1e-4f;
      BOOL raw_trace_changed = g_ssr_previous_raw_trace != raw_trace;
      BOOL topology_changed = scale_changed || fov_changed || temporal_changed
         || traversal_changed || detail_mip_changed || raw_trace_changed;

      if (topology_changed) {
         g_ssr_history_primed = NO;
         g_ssr_last_processed_frame = UINT_MAX;
         g_ssr_output = nil;
         g_ssr_output_metadata = nil;
      }

      g_ssr_previous_scale = ssr_scale;
      g_ssr_previous_fov = params.aoFov;
      g_ssr_previous_temporal = temporal_state;
      g_ssr_previous_traversal = params.ssrTraversalMode;
      g_ssr_previous_detail_mip = params.ssrMostDetailedMip;
      g_ssr_previous_raw_trace = raw_trace;

      BOOL already_processed = g_ssr_last_processed_frame == frame_token
         && g_ssr_output != nil
         && g_ssr_output_metadata != nil;

      // The pyramid rotation is destructive - it retires this frame's depth as
      // next frame's history - so it must only fire when the encode below will
      // actually run. Gating it on the same readiness ssr_ready checks keeps a
      // frame where the pipelines are not yet built from rotating the pyramids.
      BOOL resources_ready = g_pipelines.ssr_prepare != nil && g_pipelines.ssr_hiz != nil
         && g_pipelines.ssr_trace != nil && g_pipelines.ssr_blur_h != nil
         && g_pipelines.ssr_blur_v != nil && g_pipelines.ssr_resolve != nil
         && g_ssr_prepared != nil && g_ssr_target != nil && g_ssr_scratch != nil
         && g_ssr_history != nil && g_ssr_depth_pyr[0] != nil && g_ssr_depth_pyr[1] != nil
         && g_ssr_hit_target != nil
         && g_ssr_hit_scratch != nil && g_ssr_hit_history != nil;

      if (temporal_accumulation && !already_processed && resources_ready) {
         g_ssr_depth_index = 1 - g_ssr_depth_index;
      }

      id<MTLRenderPipelineState> ssr_prepare = g_pipelines.ssr_prepare;
      id<MTLRenderPipelineState> ssr_hiz = g_pipelines.ssr_hiz;
      id<MTLRenderPipelineState> ssr_trace = g_pipelines.ssr_trace;
      id<MTLRenderPipelineState> ssr_blur_h = g_pipelines.ssr_blur_h;
      id<MTLRenderPipelineState> ssr_blur_v = g_pipelines.ssr_blur_v;
      id<MTLRenderPipelineState> ssr_resolve = g_pipelines.ssr_resolve;
      id<MTLRenderPipelineState> rt_fill = g_pipelines.rt_fill;
      id<MTLTexture> ssr_prepared = g_ssr_prepared;
      id<MTLTexture> ssr_target = g_ssr_target;
      id<MTLTexture> ssr_scratch = g_ssr_scratch;
      id<MTLTexture> ssr_history = g_ssr_history;
      int depth_slot = g_ssr_depth_index;
      id<MTLTexture> ssr_depth_write = g_ssr_depth_pyr[depth_slot];
      id<MTLTexture> ssr_depth_prev = g_ssr_depth_pyr[1 - depth_slot];
      id<MTLTexture> ssr_depth_mip0 = g_ssr_depth_views[depth_slot][0];
      id<MTLTexture> ssr_hit_target = g_ssr_hit_target;
      id<MTLTexture> ssr_hit_scratch = g_ssr_hit_scratch;
      id<MTLTexture> ssr_hit_history = g_ssr_hit_history;
      id<MTLTexture> cached_output = g_ssr_output;
      id<MTLTexture> cached_metadata = g_ssr_output_metadata;
      BOOL history_primed = g_ssr_history_primed;
      os_unfair_lock_unlock(&g_resource_lock);

      BOOL ssr_ready = ssr_prepare != nil && ssr_hiz != nil && ssr_trace != nil && ssr_blur_h != nil
         && ssr_blur_v != nil && ssr_resolve != nil && ssr_prepared != nil
         && ssr_target != nil && ssr_scratch != nil && ssr_history != nil
         && ssr_depth_write != nil && ssr_depth_prev != nil && ssr_depth_mip0 != nil
         && ssr_hit_target != nil
         && ssr_hit_scratch != nil && ssr_hit_history != nil;

      if (already_processed) {
         ssr_source = cached_output;
         ssr_prepared_source = ssr_depth_write;
         ssr_metadata_source = cached_metadata;

         os_unfair_lock_lock(&g_resource_lock);
         g_ssr_cached_grade_count++;
         g_ssr_cached_total++;
         os_unfair_lock_unlock(&g_resource_lock);
      } else if (ssr_ready) {
         id<MTLTexture> pack = ssr_prepared;

         BOOL variance_history_available = temporal_accumulation && history_primed;

         if (!variance_history_available) {
            params.ssrVarianceBlur = 0.0f;
         }

         encode_ssr_prepare(command_buffer, ssr_prepare, pack, ssr_depth_mip0,
                            intermediate, depth_source, &params);

         BOOL hierarchical_traversal = params.ssrTraversalMode > 0.5f;
         NSUInteger hierarchy_passes = hierarchical_traversal
            ? ssr_depth_write.mipmapLevelCount - 1
            : 0;

         if (hierarchical_traversal) {
            encode_ssr_hierarchy(command_buffer, ssr_hiz, depth_slot, &params);
         }

         id<MTLTexture> trace_sources[2] = {pack, ssr_depth_write};
         ps_fullscreen_encode_mrt_list(command_buffer, ssr_trace, ssr_target, ssr_hit_target,
                                  trace_sources, 2, &params);

         // Where the march found nothing the traced scene answers, and in the full mode it also
         // beats a march hit that lies behind it. The fill writes the scratch pair, so the pairs
         // swap places, locals and globals together, and everything after reads the filled one.
         BOOL ray_ready = ray_wanted && rt_fill != nil && g_ray_frame_ready && g_ray_reflections != nullptr;

         if (ray_ready) {
            PSRayReflectionOutput traced = ps_ray_reflections_encode(
               g_ray_reflections, command_buffer, g_ray_frame, ++g_ray_encode_serial,
               pack, ssr_depth_mip0, ssr_hit_target, params);

            if (traced.produced) {
               id<MTLTexture> fill_sources[4] = {ssr_target, ssr_hit_target, traced.color, traced.hitDepth};

               ps_fullscreen_encode_mrt_list(command_buffer, rt_fill, ssr_scratch, ssr_hit_scratch,
                                        fill_sources, 4, &params);

               id<MTLTexture> filled = ssr_scratch;
               id<MTLTexture> filled_hits = ssr_hit_scratch;

               ssr_scratch = ssr_target;
               ssr_hit_scratch = ssr_hit_target;
               ssr_target = filled;
               ssr_hit_target = filled_hits;

               os_unfair_lock_lock(&g_resource_lock);
               g_ssr_target = ssr_target;
               g_ssr_scratch = ssr_scratch;
               g_ssr_hit_target = ssr_hit_target;
               g_ssr_hit_scratch = ssr_hit_scratch;
               os_unfair_lock_unlock(&g_resource_lock);
            }
         }

         float roughness = fminf(fmaxf(params.ssrRoughness, 0.0f), 1.0f);
         float spatial_strength = fmaxf(params.ssrSpatialStrength, 0.0f);
         float base_radius = roughness * 8.0f * spatial_strength;
         float variance_amount = fminf(fmaxf(params.ssrVarianceBlur, 0.0f), 1.0f);
         float maximum_variance_scale = 1.0f + variance_amount * 0.5f;
         BOOL hole_fill_present = params.ssrHoleFill > 0.0f && params.ssrHoleRadius > 0.0f;
         BOOL spatial_support_present = (base_radius * maximum_variance_scale > 0.5f || hole_fill_present)
            && !raw_trace;
         NSUInteger spatial_passes = spatial_support_present ? 2 : 0;

         if (spatial_support_present) {
            ps_fullscreen_encode(command_buffer, ssr_blur_h, ssr_scratch, MTLLoadActionDontCare,
                            ssr_target, ssr_depth_write, ssr_history, ssr_hit_target,
                            nil, nil, nil, nil, nil, &params);
            ps_fullscreen_encode(command_buffer, ssr_blur_v, ssr_target, MTLLoadActionDontCare,
                            ssr_scratch, ssr_depth_write, ssr_history, ssr_hit_target,
                            nil, nil, nil, nil, nil, &params);
         }

         id<MTLTexture> resolved_output = ssr_target;
         id<MTLTexture> resolved_metadata = ssr_hit_target;

         if (temporal_accumulation) {
            if (!history_primed) {
               params.ssrHistoryWeight = 0.0f;
            }

            id<MTLTexture> resolve_sources[6] = {
               ssr_target, ssr_history, ssr_depth_write, ssr_depth_prev,
               ssr_hit_target, ssr_hit_history,
            };
            ps_fullscreen_encode_mrt_list(command_buffer, ssr_resolve, ssr_scratch, ssr_hit_scratch,
                                     resolve_sources, 6, &params);

            os_unfair_lock_lock(&g_resource_lock);
            g_ssr_history = ssr_scratch;
            g_ssr_scratch = ssr_history;
            g_ssr_hit_history = ssr_hit_scratch;
            g_ssr_hit_scratch = ssr_hit_history;
            g_ssr_history_primed = YES;
            os_unfair_lock_unlock(&g_resource_lock);

            resolved_output = ssr_scratch;
            resolved_metadata = ssr_hit_scratch;
         }

         os_unfair_lock_lock(&g_resource_lock);
         g_ssr_output = resolved_output;
         g_ssr_output_metadata = resolved_metadata;
         g_ssr_last_processed_frame = frame_token;
         g_ssr_processed_count++;
         unsigned long long cached_grades = g_ssr_cached_grade_count;
         unsigned long long processed_total = g_ssr_processed_count;
         unsigned long long cached_total = g_ssr_cached_total;
         g_ssr_cached_grade_count = 0;
         os_unfair_lock_unlock(&g_resource_lock);

         ssr_source = resolved_output;
         ssr_prepared_source = ssr_depth_write;
         ssr_metadata_source = resolved_metadata;

         probe_ssr_convergence(command_buffer, ssr_source, &params);

         BOOL should_report = (frame_token % 300) == 0;

         if (should_report) {
            char line[256];
            snprintf(line, sizeof(line),
               "SSR frame pid=%d frame=%u processed=%llu cachedTotal=%llu cachedPrior=%llu target=%lux%lu passes=1/%lu/1/%lu/%d temporal=%d traversal=%.0f",
               getpid(), frame_token, processed_total, cached_total, cached_grades,
               (unsigned long)ssr_width, (unsigned long)ssr_height,
               (unsigned long)hierarchy_passes, (unsigned long)spatial_passes,
               temporal_accumulation, temporal_accumulation, params.ssrTraversalMode);
            ps_diag_write("/tmp/prismshade_ssr.txt", line);
         }
      }
   } else if (g_ssr_target != nil) {
      os_unfair_lock_lock(&g_resource_lock);
      release_ssr_targets();
      os_unfair_lock_unlock(&g_resource_lock);
   }

   PSGIOutput gi_output = ps_gi_effect_encode(
      &g_gi_effect, command_buffer, &g_pipelines, intermediate, depth_source,
      scene.width, scene.height, depth_usable, present_token, &params);
   BOOL gi_active = gi_output.active;
   id<MTLTexture> gi_source = gi_output.illumination;
   id<MTLTexture> gi_prepared_source = gi_output.depth;

   if (!gi_active) {
      params.giEnabled = 0.0f;
   }

   PSDoFOutput dof_output = ps_dof_effect_encode(
      &g_dof_effect, command_buffer, &g_pipelines, intermediate, depth_source,
      scene.width, scene.height, depth_usable, present_token, &params);
   BOOL dof_active = dof_output.active;
   id<MTLTexture> dof_far_source = dof_output.far_field;
   id<MTLTexture> dof_near_source = dof_output.near_field;
   id<MTLTexture> dof_pack_source = dof_output.pack;

   if (!dof_active) {
      params.dofEnabled = 0.0f;
   }

   id<MTLTexture> neural_source = nil;
   BOOL neural_wanted = params.enabled >= 0.5f && params.neuralEnabled >= 0.5f;

   if (neural_wanted && !g_neural_unavailable) {
      if (g_neural_effect == nullptr) {
         os_unfair_lock_lock(&g_resource_lock);
         g_neural_effect = ps_neural_effect_create(device, g_pipelines.library);
         os_unfair_lock_unlock(&g_resource_lock);
         if (g_neural_effect == nullptr) {
            g_neural_unavailable = YES;
         }
      }

      if (g_neural_effect != nullptr) {
         PSNeuralOutput neural = ps_neural_effect_encode(
            g_neural_effect, command_buffer, intermediate, depth_source, ao_source,
            scene.width, scene.height, depth_usable, present_token, camera, &params);
         neural_source = neural.active ? neural.correction : nil;
      }
   } else if (g_neural_effect != nullptr) {
      ps_neural_effect_reset(g_neural_effect);
   }

   os_unfair_lock_lock(&g_resource_lock);
   if (ao_source == nil) {
      ao_source = ao_dummy_for(device);
   }
   if (ao_prepared_source == nil) {
      ao_prepared_source = ao_dummy_for(device);
   }
   if (ssr_source == nil) {
      ssr_source = ao_dummy_for(device);
   }
   if (ssr_prepared_source == nil) {
      ssr_prepared_source = ao_dummy_for(device);
   }
   if (ssr_metadata_source == nil) {
      ssr_metadata_source = ao_dummy_for(device);
   }
   if (gi_source == nil) {
      gi_source = ao_dummy_for(device);
   }
   if (gi_prepared_source == nil) {
      gi_prepared_source = ao_dummy_for(device);
   }
   if (dof_far_source == nil) {
      dof_far_source = ao_dummy_for(device);
   }
   if (dof_near_source == nil) {
      dof_near_source = ao_dummy_for(device);
   }
   if (dof_pack_source == nil) {
      dof_pack_source = ao_dummy_for(device);
   }
   if (neural_source == nil) {
      neural_source = neural_dummy_for(device);
   }
   os_unfair_lock_unlock(&g_resource_lock);

   // The composite always declares both tables, so an unselected slot binds the
   // identity rather than nil, and a single loaded slot binds itself twice so
   // the crossfade has nothing to fall off.
   id<MTLTexture> lut_identity = (__bridge_transfer id<MTLTexture>)ps_lut_identity_texture((__bridge void *)device);
   id<MTLTexture> lut_a = (__bridge_transfer id<MTLTexture>)ps_lut_texture(0, (__bridge void *)device);
   id<MTLTexture> lut_b = (__bridge_transfer id<MTLTexture>)ps_lut_texture(1, (__bridge void *)device);

   if (lut_a == nil) {
      lut_a = lut_b != nil ? lut_b : lut_identity;
   }
   if (lut_b == nil) {
      lut_b = lut_a;
   }

   id<MTLTexture> composite_sources[PS_COMPOSITE_TEXTURE_COUNT] = {nil};
   composite_sources[PS_COMPOSITE_TEXTURE_SOURCE] = intermediate;
   composite_sources[PS_COMPOSITE_TEXTURE_BLOOM] = bloom_source;
   composite_sources[PS_COMPOSITE_TEXTURE_DEPTH] = depth_source;
   composite_sources[PS_COMPOSITE_TEXTURE_AO] = ao_source;
   composite_sources[PS_COMPOSITE_TEXTURE_AO_PREPARED] = ao_prepared_source;
   composite_sources[PS_COMPOSITE_TEXTURE_SSR] = ssr_source;
   composite_sources[PS_COMPOSITE_TEXTURE_SSR_DEPTH] = ssr_prepared_source;
   composite_sources[PS_COMPOSITE_TEXTURE_GI] = gi_source;
   composite_sources[PS_COMPOSITE_TEXTURE_GI_DEPTH] = gi_prepared_source;
   composite_sources[PS_COMPOSITE_TEXTURE_DOF_FAR] = dof_far_source;
   composite_sources[PS_COMPOSITE_TEXTURE_DOF_NEAR] = dof_near_source;
   composite_sources[PS_COMPOSITE_TEXTURE_DOF_PACK] = dof_pack_source;
   composite_sources[PS_COMPOSITE_TEXTURE_LUT_A] = lut_a;
   composite_sources[PS_COMPOSITE_TEXTURE_LUT_B] = lut_b;
   composite_sources[PS_COMPOSITE_TEXTURE_SSR_METADATA] = ssr_metadata_source;
   composite_sources[PS_COMPOSITE_TEXTURE_FLARE] = flare_source;
   composite_sources[PS_COMPOSITE_TEXTURE_GODRAY] = godray_source;
   composite_sources[PS_COMPOSITE_TEXTURE_NEURAL] = neural_source;

   // The sharpen and deband targets, sharp_active / deband_active and the
   // composite / sharpen targets are all resolved near the top of the function
   // so the pre-grade copy can be elided when a terminal pass owns the scene
   // write. Everything downstream of here just reads those values.

   // A pipeline is bound to its colour attachment format, so the composite and
   // the sharpen pass each need the variant that matches the texture they are
   // actually writing into this frame.
   id<MTLRenderPipelineState> composite_pass = composite;
   id<MTLRenderPipelineState> sharpen_pass = sharpen;

   if (composite_target != nil && composite_target.pixelFormat == kHandoffFormat
       && g_pipelines.composite_hdr != nil) {
      composite_pass = g_pipelines.composite_hdr;
   }

   if (sharpen_target != nil && sharpen_target.pixelFormat == kHandoffFormat
       && g_pipelines.sharpen_hdr != nil) {
      sharpen_pass = g_pipelines.sharpen_hdr;
   }

   ps_fullscreen_encode_list(command_buffer, composite_pass, composite_target, MTLLoadActionDontCare,
                        composite_sources, PS_COMPOSITE_TEXTURE_COUNT, &params);

   if (sharp_active) {
      id<MTLTexture> clarity_source = nil;

      if (params.clarityAmount > 0.0f) {
         float clarity_scale = params.clarityScale;

         if (clarity_scale < 0.25f || clarity_scale > 1.0f) {
            clarity_scale = 0.25f;
         }

         NSUInteger clarity_width = (NSUInteger)((float)scene.width * clarity_scale);
         NSUInteger clarity_height = (NSUInteger)((float)scene.height * clarity_scale);

         if (clarity_width < 1) {
            clarity_width = 1;
         }
         if (clarity_height < 1) {
            clarity_height = 1;
         }

         os_unfair_lock_lock(&g_resource_lock);
         refresh_clarity_if_needed(device, clarity_width, clarity_height);
         id<MTLRenderPipelineState> clarity_h = g_pipelines.clarity_blur_h;
         id<MTLRenderPipelineState> clarity_v = g_pipelines.clarity_blur_v;
         id<MTLTexture> clarity_target = g_clarity_target;
         id<MTLTexture> clarity_scratch = g_clarity_scratch;
         os_unfair_lock_unlock(&g_resource_lock);

         BOOL clarity_ready = clarity_h != nil && clarity_v != nil
            && clarity_target != nil && clarity_scratch != nil;

         if (clarity_ready) {
            ps_fullscreen_encode(command_buffer, clarity_h, clarity_scratch, MTLLoadActionDontCare,
                            sharp_target, nil, nil, nil, nil, nil, nil, nil, nil, &params);
            ps_fullscreen_encode(command_buffer, clarity_v, clarity_target, MTLLoadActionDontCare,
                            clarity_scratch, nil, nil, nil, nil, nil, nil, nil, nil, &params);
            clarity_source = clarity_target;
         }
      } else {
         os_unfair_lock_lock(&g_resource_lock);
         release_clarity_targets();
         os_unfair_lock_unlock(&g_resource_lock);
      }

      if (clarity_source == nil) {
         os_unfair_lock_lock(&g_resource_lock);
         clarity_source = ao_dummy_for(device);
         os_unfair_lock_unlock(&g_resource_lock);
      }

      id<MTLTexture> sharpen_sources[3] = { sharp_target, clarity_source, depth_source };

      ps_fullscreen_encode_list(command_buffer, sharpen_pass, sharpen_target, MTLLoadActionDontCare,
                           sharpen_sources, 3, &params);
   }

   if (deband_active) {
      id<MTLTexture> deband_sources[2] = { deband_target, depth_source };

      ps_fullscreen_encode_list(command_buffer, deband, scene, MTLLoadActionDontCare,
                           deband_sources, 2, &params);
   }

   probe_sharpen(scene, sharp_active, &params);

   probe_rim(scene, params.rimEnabled > 0.5f && params.rimIntensity > 0.0f, &params);

   probe_deband(command_buffer, scene, deband_active, &params);

   probe_grade_pixels(command_buffer, intermediate, scene, &params);

   // ReShade effects run last, on the finished grade, as ReShade runs after a
   // game's own post-processing, unless the devs moved them after the UI.
   // They read depth through the clip planes the built-in effects use.
   PSFXClipPlanes clip;
   clip.near_plane = params.depthNear;
   clip.far_plane = params.depthFar;
   // A scene graded again from its copy is a new image to the effects, which skip a scene
   // they already ran on; epoch 0 is a render they have not seen.
   prepare_measured_camera();
   ps_fx_render(command_buffer, PSFXStage::before_ui, scene, depth_usable ? depth : nil, clip,
                repeats_render ? 0 : scene_epoch, camera);

   static unsigned long long perf_tick = 0;
   unsigned long long tick = perf_tick++;
   BOOL should_time = (tick % 300) == 0;

   if (should_time) {
      ps_lut_tick(params.lutHotReload > 0.5f);

      char repeat_line[120];
      snprintf(repeat_line, sizeof(repeat_line), "GRADE %llu of %llu grades started from the copy of a scene render already graded",
               g_grade_repeat_count, tick + 1);
      ps_diag_write("/tmp/prismshade_scene.txt", repeat_line);

      char thread_line[96];
      snprintf(thread_line, sizeof(thread_line), "THREADS %llu of %llu grades overlapped another thread's",
               (unsigned long long)g_overlapping_grades, tick + 1);
      ps_diag_write("/tmp/prismshade_scene.txt", thread_line);

      if (flare_active) {
         char line[280];
         snprintf(line, sizeof(line),
                  "FLARE pid=%d %lux%lu scale=%.2f sourceMean=%.5f threshold=%.2f processed=%llu cached=%llu passes=%llu blades=%.0f quality=%.0f streak=%.2f ghosts=%.2f halo=%.2f dirt=%.0f temporal=%.2f debug=%.0f",
                  getpid(), (unsigned long)g_flare_width, (unsigned long)g_flare_height,
                  params.flareRenderScale, (double)g_flare_source_mean, params.flareThreshold,
                  g_flare_processed_count, g_flare_cached_grade_count,
                  g_flare_encoded_passes, params.streakBlades, params.streakQuality,
                  params.streakEnabled >= 0.5f ? params.streakAmount : 0.0f,
                  params.ghostEnabled >= 0.5f ? params.ghostAmount : 0.0f,
                  params.haloEnabled >= 0.5f ? params.haloAmount : 0.0f,
                  params.dirtEnabled, params.flareTemporal, params.flareDebugView);
         ps_diag_write("/tmp/prismshade_flare.txt", line);
      }
   }
   BOOL should_sample = (tick % 8) == 0;

   if (should_sample) {
      [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
         double gpu_ms = (finished.GPUEndTime - finished.GPUStartTime) * 1000.0;
         double previous = g_grade_gpu_ms;
         double smoothed = previous > 0.0 ? previous * 0.8 + gpu_ms * 0.2 : gpu_ms;

         g_grade_gpu_ms = smoothed;
         g_grade_gpu_samples += 1;
      }];
   }

   if (should_time) {
      BOOL timed_deband = deband_active;
      float deband_strength_logged = params.debandStrength;
      float deband_iterations_logged = params.debandIterations;
      BOOL timed_lut = params.lut >= 0.5f && params.lutMix > 0.0f;
      float timed_lut_size = params.lutSizeA;
      float timed_lut_stage = params.lutStage;
      float ao_amount = params.aoAmount;
      float ao_samples = params.aoSamples;
      float ao_scale = params.aoRenderScale;
      float ssr_steps = params.ssrSteps;
      float ssr_scale = params.ssrRenderScale;
      float gi_rings = params.giRings;
      float gi_samples = params.giSamples;
      float gi_scale = params.giRenderScale;
      BOOL timed_ao = ao_active;
      BOOL timed_ssr = ssr_active;
      BOOL timed_gi = gi_active;
      BOOL timed_dof = dof_active;
      float dof_samples = params.dofSamples;
      float dof_rings = params.dofRings;
      float dof_scale_logged = params.dofRenderScale;
      float dof_enabled_logged = params.dofEnabled;
      float dof_amount_logged = params.dofAmount;
      float dof_debug_logged = params.dofDebugView;
      BOOL timed_sharp = sharp_active;
      float sharp_amount_logged = params.sharpAmount;
      float clarity_amount_logged = params.clarityAmount;
      BOOL timed_flare = flare_active;
      float flare_blades = params.streakBlades;
      float flare_quality = params.streakQuality;
      float flare_scale_logged = params.flareRenderScale;
      float flare_intensity_logged = params.flareIntensity;

      [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
         double gpu_ms = (finished.GPUEndTime - finished.GPUStartTime) * 1000.0;

         char line[512];
         snprintf(line, sizeof(line), "grade buffer pid=%d gpu=%.2fms lut=%d lutsize=%.0f lutstage=%.0f ao=%d samples=%.0f scale=%.2f amount=%.2f ssr=%d steps=%.0f sscale=%.2f gi=%d grings=%.0f gsamples=%.0f gscale=%.2f dof=%d drings=%.0f dsamples=%.0f dscale=%.2f den=%.0f damount=%.2f ddebug=%.0f sharp=%d samount=%.2f clarity=%.2f flare=%d fblades=%.0f fquality=%.0f fscale=%.2f fintensity=%.2f deband=%d dbstrength=%.2f dbiter=%.0f",
            getpid(), gpu_ms, timed_lut, timed_lut_size, timed_lut_stage, timed_ao, ao_samples, ao_scale, ao_amount, timed_ssr, ssr_steps, ssr_scale,
            timed_gi, gi_rings, gi_samples, gi_scale,
            timed_dof, dof_rings, dof_samples, dof_scale_logged,
            dof_enabled_logged, dof_amount_logged, dof_debug_logged,
            timed_sharp, sharp_amount_logged, clarity_amount_logged,
            timed_flare, flare_blades, flare_quality, flare_scale_logged, flare_intensity_logged,
            timed_deband, deband_strength_logged, deband_iterations_logged);
         ps_diag_write("/tmp/prismshade_perf.txt", line);
      }];
   }
}

double ps_render_grade_gpu_ms(void) {
   return g_grade_gpu_ms;
}

unsigned long long ps_render_grade_gpu_samples(void) {
   return g_grade_gpu_samples;
}

void ps_render_reset(void) {
   os_unfair_lock_lock(&g_resource_lock);
   reset_render_resources_locked();
   g_resource_device = nil;
   os_unfair_lock_unlock(&g_resource_lock);
}

void ps_render_dof_state(float *focus, float *measured) {
   ps_dof_focus_state(&g_dof_focus_effect, focus, measured);
}

void ps_render_godray_state(float *sun_x, float *sun_y, float *confidence,
                            float *measured_x, float *measured_y) {
   if (sun_x != NULL) {
      *sun_x = g_godray_sun_x;
   }
   if (sun_y != NULL) {
      *sun_y = g_godray_sun_y;
   }
   if (confidence != NULL) {
      *confidence = g_godray_sun_confidence;
   }
   if (measured_x != NULL) {
      *measured_x = g_godray_measured_x;
   }
   if (measured_y != NULL) {
      *measured_y = g_godray_measured_y;
   }
}

void ps_render_deband_state(float *ramp_max_run, float *ramp_distinct, float *ramp_line_error) {
   if (ramp_max_run != NULL) {
      *ramp_max_run = g_deband_ramp_runs;
   }
   if (ramp_distinct != NULL) {
      *ramp_distinct = g_deband_ramp_distinct;
   }
   if (ramp_line_error != NULL) {
      *ramp_line_error = g_deband_ramp_line_error;
   }
}

void ps_render_ae_state(float *ev, float *avg_luma) {
   ps_auto_exposure_state(&g_auto_exposure_effect, ev, avg_luma);
}

BOOL ps_render_present_effects_wanted(void) {
   return ps_fx_after_ui() ? YES : NO;
}

BOOL ps_render_present_effects(id<MTLCommandBuffer> command_buffer, id<MTLTexture> target,
                               id<MTLTexture> depth, uint64_t present_index, const PSFrameCamera *camera) {
   if (command_buffer == nil || target == nil) {
      return NO;
   }

   BOOL depth_usable = depth != nil && depth.sampleCount == 1;
   PSParams params = ps_params_snapshot();
   PSFXClipPlanes clip;
   clip.near_plane = params.depthNear;
   clip.far_plane = params.depthFar;

   prepare_measured_camera();

   return ps_fx_render(command_buffer, PSFXStage::after_ui, target, depth_usable ? depth : nil, clip, present_index,
                       camera)
      ? YES : NO;
}

id<MTLTexture> ps_render_snapshot_present_depth(id<MTLCommandBuffer> command_buffer, id<MTLTexture> depth,
                                                BOOL other_reader) {
   if (!ps_fx_after_ui() && !other_reader) {
      return nil;
   }

   return ps_fx_snapshot_depth(command_buffer, depth);
}

void ps_render_present_clip_planes(float *near_plane, float *far_plane) {
   PSParams params = ps_params_snapshot();

   if (near_plane != NULL) {
      *near_plane = params.depthNear;
   }

   if (far_plane != NULL) {
      *far_plane = params.depthFar;
   }
}

void ps_render_post_process(id<MTLCommandBuffer> command_buffer, id drawable) {
   id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;

   if (![metal_drawable respondsToSelector:@selector(texture)]) {
      return;
   }

   id<MTLTexture> drawable_texture = metal_drawable.texture;

   if (drawable_texture == nil) {
      return;
   }

   id<MTLDevice> device = drawable_texture.device;

   os_unfair_lock_lock(&g_resource_lock);
   adopt_render_device_locked(device);
   build_pipeline_if_needed(device, drawable_texture.pixelFormat);
   refresh_intermediate_if_needed(device, drawable_texture);
   id<MTLRenderPipelineState> pipeline = g_pipelines.composite;
   id<MTLTexture> intermediate = g_intermediate;
   ps_clean_scene_forget(g_clean_scene);
   os_unfair_lock_unlock(&g_resource_lock);

   if (pipeline == nil || intermediate == nil) {
      return;
   }

   id<MTLBlitCommandEncoder> blit_encoder = [command_buffer blitCommandEncoder];
   [blit_encoder copyFromTexture:drawable_texture toTexture:intermediate];
   [blit_encoder endEncoding];

   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = drawable_texture;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   PSParams params = ps_params_snapshot();
   params.time = ps_elapsed_seconds();
   params.sqrtEncoded = 0.0f;
   params.depthValid = 0.0f;
   params.aoEnabled = 0.0f;
   params.ssrEnabled = 0.0f;
   params.giEnabled = 0.0f;
   params.sharpEnabled = 0.0f;
   params.aeEnabled = 0.0f;
   params.aeCurrentEV = 0.0f;
   params.lut = 0.0f;

   ps_grade_resolve(&params);

   id<MTLRenderCommandEncoder> render_encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [render_encoder setRenderPipelineState:pipeline];
   [render_encoder setFragmentTexture:intermediate atIndex:0];
   [render_encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
   [render_encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [render_encoder endEncoding];
}
