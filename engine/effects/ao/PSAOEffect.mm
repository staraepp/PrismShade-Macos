#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "PSAOEffect.h"

#include "PSDiagnostics.h"
#include "PSFullscreenPass.h"
#include "PSRenderTarget.h"

static const MTLPixelFormat kAOFormat = MTLPixelFormatRGBA16Float;

void ps_ao_effect_reset(PSAOEffect *effect) {
   if (effect == NULL) {
      return;
   }

   effect->prepared = nil;
   effect->target = nil;
   effect->scratch = nil;
   effect->width = 0;
   effect->height = 0;
   effect->last_processed_frame = UINT_MAX;
}

static void prepare_targets(PSAOEffect *effect, id<MTLDevice> device,
                            NSUInteger width, NSUInteger height) {
   // Exactly the size asked for: the shaders take their aspect and texel
   // size from the target, so padding would stretch geometry and blurs.
   NSUInteger allocated_width = width;
   NSUInteger allocated_height = height;
   BOOL dimensions_match = effect->width == allocated_width && effect->height == allocated_height;
   BOOL targets_exist = effect->target != nil && effect->prepared != nil && effect->scratch != nil;

   if (dimensions_match && targets_exist) {
      return;
   }

   effect->prepared = ps_render_target_create(device, kAOFormat, allocated_width,
                                               allocated_height, NO);
   effect->target = ps_render_target_create(device, kAOFormat, allocated_width,
                                             allocated_height, NO);
   effect->scratch = ps_render_target_create(device, kAOFormat, allocated_width,
                                              allocated_height, NO);
   effect->width = allocated_width;
   effect->height = allocated_height;
   effect->last_processed_frame = UINT_MAX;

   char line[128];
   snprintf(line, sizeof(line), "AO target %lux%lu", (unsigned long)allocated_width,
            (unsigned long)allocated_height);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

PSAOOutput ps_ao_effect_encode(PSAOEffect *effect,
                               id<MTLCommandBuffer> command_buffer,
                               const PSRenderPipelineSet *pipelines,
                               id<MTLTexture> source,
                               id<MTLTexture> depth,
                               NSUInteger scene_width,
                               NSUInteger scene_height,
                               BOOL depth_usable,
                               unsigned int present_token,
                               const PSParams *params) {
   PSAOOutput output = {};
   BOOL arguments_are_valid = effect != NULL && command_buffer != nil && pipelines != NULL;
   arguments_are_valid = arguments_are_valid && source != nil && depth != nil && params != NULL;

   if (!arguments_are_valid) {
      return output;
   }

   BOOL engine_enabled = params->enabled >= 0.5f;
   BOOL effect_enabled = params->aoEnabled >= 0.5f;
   output.active = engine_enabled && effect_enabled && depth_usable;

   if (!output.active) {
      ps_ao_effect_reset(effect);

      return output;
   }

   float render_scale = params->aoRenderScale;
   BOOL scale_is_valid = render_scale >= 0.25f && render_scale <= 1.0f;

   if (!scale_is_valid) {
      render_scale = 0.25f;
   }

   NSUInteger width = static_cast<NSUInteger>(static_cast<float>(scene_width) * render_scale);
   NSUInteger height = static_cast<NSUInteger>(static_cast<float>(scene_height) * render_scale);
   width = width < 1 ? 1 : width;
   height = height < 1 ? 1 : height;

   prepare_targets(effect, source.device, width, height);

   BOOL pipelines_are_ready = pipelines->ao_prepare != nil && pipelines->ao != nil;
   pipelines_are_ready = pipelines_are_ready && pipelines->ao_blur_h != nil;
   pipelines_are_ready = pipelines_are_ready && pipelines->ao_blur_v != nil;
   BOOL targets_are_ready = effect->prepared != nil && effect->target != nil;
   targets_are_ready = targets_are_ready && effect->scratch != nil;

   if (!pipelines_are_ready || !targets_are_ready) {
      output.active = NO;

      return output;
   }

   BOOL already_processed = effect->last_processed_frame == present_token;

   if (!already_processed) {
      ps_fullscreen_encode(command_buffer, pipelines->ao_prepare, effect->prepared,
                           MTLLoadActionDontCare, source, depth, nil, nil, nil, nil,
                           nil, nil, nil, params);
      ps_fullscreen_encode(command_buffer, pipelines->ao, effect->target,
                           MTLLoadActionDontCare, effect->prepared, nil, nil, nil, nil,
                           nil, nil, nil, nil, params);
      ps_fullscreen_encode(command_buffer, pipelines->ao_blur_h, effect->scratch,
                           MTLLoadActionDontCare, effect->target, effect->prepared, nil,
                           nil, nil, nil, nil, nil, nil, params);
      ps_fullscreen_encode(command_buffer, pipelines->ao_blur_v, effect->target,
                           MTLLoadActionDontCare, effect->scratch, effect->prepared, nil,
                           nil, nil, nil, nil, nil, nil, params);
      effect->last_processed_frame = present_token;
   }

   output.occlusion = effect->target;
   output.prepared = effect->prepared;

   return output;
}
