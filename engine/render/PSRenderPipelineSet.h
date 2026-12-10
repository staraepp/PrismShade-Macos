#pragma once

#import <Metal/Metal.h>

typedef struct {
   __strong id<MTLDevice> device;
   // The loaded shader library, for the pipelines built apart from the set, such as the ray
   // tracing kernels that only some devices can run.
   __strong id<MTLLibrary> library;
   MTLPixelFormat color_format;
   BOOL build_failed;
   MTLPixelFormat failed_format;
   double failed_at;

   __strong id<MTLRenderPipelineState> composite;
   __strong id<MTLRenderPipelineState> bright;
   __strong id<MTLRenderPipelineState> downsample;
   __strong id<MTLRenderPipelineState> upsample;
   __strong id<MTLRenderPipelineState> ao_prepare;
   __strong id<MTLRenderPipelineState> ao;
   __strong id<MTLRenderPipelineState> ao_blur_h;
   __strong id<MTLRenderPipelineState> ao_blur_v;
   __strong id<MTLRenderPipelineState> ssr_prepare;
   __strong id<MTLRenderPipelineState> ssr_hiz;
   __strong id<MTLRenderPipelineState> ssr_trace;
   __strong id<MTLRenderPipelineState> ssr_blur_h;
   __strong id<MTLRenderPipelineState> ssr_blur_v;
   __strong id<MTLRenderPipelineState> ssr_resolve;
   // Merges traced reflections into the SSR trace. Not needed for the set to be complete, so a
   // build failure here turns off ray traced reflections and nothing else.
   __strong id<MTLRenderPipelineState> rt_fill;
   __strong id<MTLRenderPipelineState> gi_prepare;
   __strong id<MTLRenderPipelineState> gi;
   __strong id<MTLRenderPipelineState> gi_blur_h;
   __strong id<MTLRenderPipelineState> gi_blur_v;
   __strong id<MTLRenderPipelineState> dof_coc;
   __strong id<MTLRenderPipelineState> dof_gather;
   __strong id<MTLRenderPipelineState> dof_near_fill;
   __strong id<MTLRenderPipelineState> dof_meter;
   __strong id<MTLRenderPipelineState> ae_meter;
   __strong id<MTLRenderPipelineState> godray_prepare;
   __strong id<MTLRenderPipelineState> godray_march;
   __strong id<MTLRenderPipelineState> godray_resolve;
   __strong id<MTLRenderPipelineState> flare_prepare;
   __strong id<MTLRenderPipelineState> flare_streak;
   __strong id<MTLRenderPipelineState> flare_streak_add;
   __strong id<MTLRenderPipelineState> flare_ghosts;
   __strong id<MTLRenderPipelineState> flare_resolve;
   __strong id<MTLRenderPipelineState> sharpen;
   __strong id<MTLRenderPipelineState> deband;
   __strong id<MTLRenderPipelineState> composite_hdr;
   __strong id<MTLRenderPipelineState> sharpen_hdr;
   __strong id<MTLRenderPipelineState> clarity_blur_h;
   __strong id<MTLRenderPipelineState> clarity_blur_v;
} PSRenderPipelineSet;

void ps_render_pipeline_set_reset(PSRenderPipelineSet *pipelines);
BOOL ps_render_pipeline_set_prepare(PSRenderPipelineSet *pipelines, id<MTLDevice> device,
                                    MTLPixelFormat color_format);
