#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

#include "PSRenderPipelineSet.h"

#include "PSDiagnostics.h"
#include "PSPipelineBuilder.h"
#include "PSRenderFormats.h"
#include "shade_library.h"

static const MTLPixelFormat kBloomFormat = MTLPixelFormatRGBA16Float;
static const MTLPixelFormat kAOFormat = MTLPixelFormatRGBA16Float;
static const MTLPixelFormat kSSRDepthFormat = kPSSSRDepthFormat;
static const MTLPixelFormat kGIDepthFormat = kPSGIDepthFormat;
static const MTLPixelFormat kMeterFormat = MTLPixelFormatRG16Float;
static const MTLPixelFormat kHandoffFormat = MTLPixelFormatRGBA16Float;
static const double kBuildRetryBackoff = 10.0;

void ps_render_pipeline_set_reset(PSRenderPipelineSet *pipelines) {
   if (pipelines == NULL) {
      return;
   }

   pipelines->device = nil;
   pipelines->library = nil;
   pipelines->rt_fill = nil;
   pipelines->color_format = MTLPixelFormatInvalid;
   pipelines->build_failed = NO;
   pipelines->failed_format = MTLPixelFormatInvalid;
   pipelines->failed_at = 0.0;

   pipelines->composite = nil;
   pipelines->bright = nil;
   pipelines->downsample = nil;
   pipelines->upsample = nil;
   pipelines->ao_prepare = nil;
   pipelines->ao = nil;
   pipelines->ao_blur_h = nil;
   pipelines->ao_blur_v = nil;
   pipelines->ssr_prepare = nil;
   pipelines->ssr_hiz = nil;
   pipelines->ssr_trace = nil;
   pipelines->ssr_blur_h = nil;
   pipelines->ssr_blur_v = nil;
   pipelines->ssr_resolve = nil;
   pipelines->gi_prepare = nil;
   pipelines->gi = nil;
   pipelines->gi_blur_h = nil;
   pipelines->gi_blur_v = nil;
   pipelines->dof_coc = nil;
   pipelines->dof_gather = nil;
   pipelines->dof_near_fill = nil;
   pipelines->dof_meter = nil;
   pipelines->ae_meter = nil;
   pipelines->godray_prepare = nil;
   pipelines->godray_march = nil;
   pipelines->godray_resolve = nil;
   pipelines->flare_prepare = nil;
   pipelines->flare_streak = nil;
   pipelines->flare_streak_add = nil;
   pipelines->flare_ghosts = nil;
   pipelines->flare_resolve = nil;
   pipelines->sharpen = nil;
   pipelines->deband = nil;
   pipelines->composite_hdr = nil;
   pipelines->sharpen_hdr = nil;
   pipelines->clarity_blur_h = nil;
   pipelines->clarity_blur_v = nil;
}

static BOOL build_retry_is_blocked(PSRenderPipelineSet *pipelines, id<MTLDevice> device,
                                   MTLPixelFormat color_format) {
   BOOL same_failure = pipelines->build_failed && pipelines->device == device;
   same_failure = same_failure && pipelines->failed_format == color_format;

   if (!same_failure) {
      return NO;
   }

   double elapsed = CACurrentMediaTime() - pipelines->failed_at;

   if (elapsed < kBuildRetryBackoff) {
      return YES;
   }

   pipelines->build_failed = NO;

   return NO;
}

static void latch_build_failure(PSRenderPipelineSet *pipelines, id<MTLDevice> device,
                                MTLPixelFormat color_format) {
   pipelines->device = device;
   pipelines->build_failed = YES;
   pipelines->failed_format = color_format;
   pipelines->failed_at = CACurrentMediaTime();
}

BOOL ps_render_pipeline_set_prepare(PSRenderPipelineSet *pipelines, id<MTLDevice> device,
                                    MTLPixelFormat color_format) {
   BOOL arguments_are_valid = pipelines != NULL && device != nil;

   if (!arguments_are_valid) {
      return NO;
   }

   BOOL set_is_ready = pipelines->composite != nil && pipelines->device == device;
   set_is_ready = set_is_ready && pipelines->color_format == color_format;

   if (set_is_ready) {
      return YES;
   }

   if (build_retry_is_blocked(pipelines, device, color_format)) {
      return NO;
   }

   NSError *library_error = nil;
   dispatch_data_t shader_data = dispatch_data_create(kPSShaderLibrary, kPSShaderLibrary_len,
                                                      NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
   id<MTLLibrary> library = [device newLibraryWithData:shader_data error:&library_error];

   if (library == nil) {
      char line[512];
      snprintf(line, sizeof(line), "metallib load failed: %s",
               library_error.localizedDescription.UTF8String);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
      latch_build_failure(pipelines, device, color_format);

      return NO;
   }

   id<MTLFunction> vertex = [library newFunctionWithName:@"prismshade_vertex"];
   PSRenderPipelineSet candidate = {};

   candidate.composite = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_fragment", color_format, NO);
   candidate.bright = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_brightpass", kBloomFormat, NO);
   candidate.downsample = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_downsample", kBloomFormat, NO);
   candidate.upsample = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_upsample", kBloomFormat, YES);
   candidate.ao_prepare = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ao_prepare", kAOFormat, NO);
   candidate.ao = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ao", kAOFormat, NO);
   candidate.ao_blur_h = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ao_blur_h", kAOFormat, NO);
   candidate.ao_blur_v = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ao_blur_v", kAOFormat, NO);
   candidate.ssr_prepare = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_ssr_prepare", kAOFormat, kSSRDepthFormat);
   candidate.ssr_hiz = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ssr_hiz_downsample", kSSRDepthFormat, NO);
   candidate.ssr_trace = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_ssr_trace", kAOFormat, kAOFormat);
   candidate.ssr_blur_h = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ssr_blur_h", kAOFormat, NO);
   candidate.ssr_blur_v = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ssr_blur_v", kAOFormat, NO);
   candidate.ssr_resolve = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_ssr_resolve", kAOFormat, kAOFormat);
   candidate.rt_fill = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_rt_fill", kAOFormat, kAOFormat);
   candidate.gi_prepare = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_gi_prepare", kAOFormat, kGIDepthFormat);
   candidate.gi = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_gi", kAOFormat, NO);
   candidate.gi_blur_h = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_gi_blur_h", kAOFormat, NO);
   candidate.gi_blur_v = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_gi_blur_v", kAOFormat, NO);
   candidate.dof_coc = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_dof_coc", kAOFormat, NO);
   candidate.dof_gather = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_dof_gather", kAOFormat, kAOFormat);
   candidate.dof_near_fill = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_dof_near_fill", kAOFormat, NO);
   candidate.dof_meter = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_dof_focus_meter", kMeterFormat, NO);
   candidate.ae_meter = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_ae_meter", kMeterFormat, NO);
   candidate.godray_prepare = ps_pipeline_build_mrt(device, library, vertex, @"prismshade_godray_prepare", kBloomFormat, kBloomFormat);
   candidate.godray_march = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_godray_march", kBloomFormat, NO);
   candidate.godray_resolve = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_godray_resolve", kBloomFormat, NO);
   candidate.flare_prepare = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_flare_prepare", kBloomFormat, NO);
   candidate.flare_streak = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_flare_streak", kBloomFormat, NO);
   candidate.flare_streak_add = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_flare_streak", kBloomFormat, YES);
   candidate.flare_ghosts = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_flare_ghosts", kBloomFormat, NO);
   candidate.flare_resolve = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_flare_resolve", kBloomFormat, NO);
   candidate.sharpen = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_sharpen", color_format, NO);
   candidate.deband = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_deband", color_format, NO);
   candidate.composite_hdr = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_fragment", kHandoffFormat, NO);
   candidate.sharpen_hdr = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_sharpen", kHandoffFormat, NO);
   candidate.clarity_blur_h = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_clarity_blur_h", kAOFormat, NO);
   candidate.clarity_blur_v = ps_pipeline_build_fragment(device, library, vertex, @"prismshade_clarity_blur_v", kAOFormat, NO);

   BOOL core_built = candidate.composite != nil && candidate.bright != nil;
   core_built = core_built && candidate.downsample != nil && candidate.upsample != nil;
   BOOL ao_built = candidate.ao_prepare != nil && candidate.ao != nil;
   ao_built = ao_built && candidate.ao_blur_h != nil && candidate.ao_blur_v != nil;
   BOOL ssr_built = candidate.ssr_prepare != nil && candidate.ssr_hiz != nil;
   ssr_built = ssr_built && candidate.ssr_trace != nil && candidate.ssr_blur_h != nil;
   ssr_built = ssr_built && candidate.ssr_blur_v != nil && candidate.ssr_resolve != nil;
   BOOL gi_built = candidate.gi_prepare != nil && candidate.gi != nil;
   gi_built = gi_built && candidate.gi_blur_h != nil && candidate.gi_blur_v != nil;
   BOOL dof_built = candidate.dof_coc != nil && candidate.dof_gather != nil;
   dof_built = dof_built && candidate.dof_near_fill != nil && candidate.dof_meter != nil;
   BOOL flare_built = candidate.flare_prepare != nil && candidate.flare_streak != nil;
   flare_built = flare_built && candidate.flare_streak_add != nil;
   flare_built = flare_built && candidate.flare_ghosts != nil && candidate.flare_resolve != nil;
   BOOL godray_built = candidate.godray_prepare != nil && candidate.godray_march != nil;
   godray_built = godray_built && candidate.godray_resolve != nil;
   BOOL finish_built = candidate.sharpen != nil && candidate.deband != nil;
   finish_built = finish_built && candidate.composite_hdr != nil && candidate.sharpen_hdr != nil;
   finish_built = finish_built && candidate.clarity_blur_h != nil && candidate.clarity_blur_v != nil;
   BOOL all_built = core_built && ao_built && ssr_built && gi_built && dof_built;
   all_built = all_built && flare_built && godray_built && finish_built;
   all_built = all_built && candidate.ae_meter != nil;

   if (!all_built) {
      ps_diag_write("/tmp/prismshade_scene.txt", "pipeline set incomplete, latching failure");
      latch_build_failure(pipelines, device, color_format);

      return NO;
   }

   candidate.device = device;
   candidate.library = library;
   candidate.color_format = color_format;
   *pipelines = candidate;

   return YES;
}
