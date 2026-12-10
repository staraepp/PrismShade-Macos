#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "PSDoFEffect.h"

#include "PSDiagnostics.h"
#include "PSFullscreenPass.h"
#include "PSRenderTarget.h"

static const MTLPixelFormat kDoFFormat = MTLPixelFormatRGBA16Float;

void ps_dof_effect_reset(PSDoFEffect *effect) {
   if (effect == NULL) {
      return;
   }

   effect->pack = nil;
   effect->far_field = nil;
   effect->near_field = nil;
   effect->scratch = nil;
   effect->width = 0;
   effect->height = 0;
   effect->last_processed_frame = UINT_MAX;
}

static void prepare_targets(PSDoFEffect *effect, id<MTLDevice> device,
                            NSUInteger width, NSUInteger height) {
   // Exactly the size asked for: the shaders take their aspect and texel
   // size from the target, so padding would stretch geometry and blurs.
   NSUInteger allocated_width = width;
   NSUInteger allocated_height = height;
   BOOL dimensions_match = effect->width == allocated_width && effect->height == allocated_height;
   BOOL targets_exist = effect->pack != nil && effect->far_field != nil;
   targets_exist = targets_exist && effect->near_field != nil && effect->scratch != nil;

   if (dimensions_match && targets_exist) {
      return;
   }

   effect->pack = ps_render_target_create(device, kDoFFormat, allocated_width,
                                           allocated_height, NO);
   effect->far_field = ps_render_target_create(device, kDoFFormat, allocated_width,
                                                allocated_height, NO);
   effect->near_field = ps_render_target_create(device, kDoFFormat, allocated_width,
                                                 allocated_height, NO);
   effect->scratch = ps_render_target_create(device, kDoFFormat, allocated_width,
                                              allocated_height, NO);
   effect->width = allocated_width;
   effect->height = allocated_height;
   effect->last_processed_frame = UINT_MAX;

   char line[128];
   snprintf(line, sizeof(line), "DoF target %lux%lu", (unsigned long)allocated_width,
            (unsigned long)allocated_height);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

PSDoFOutput ps_dof_effect_encode(PSDoFEffect *effect,
                                 id<MTLCommandBuffer> command_buffer,
                                 const PSRenderPipelineSet *pipelines,
                                 id<MTLTexture> source,
                                 id<MTLTexture> depth,
                                 NSUInteger scene_width,
                                 NSUInteger scene_height,
                                 BOOL depth_usable,
                                 unsigned int present_token,
                                 const PSParams *params) {
   PSDoFOutput output = {};
   BOOL arguments_are_valid = effect != NULL && command_buffer != nil && pipelines != NULL;
   arguments_are_valid = arguments_are_valid && source != nil && depth != nil && params != NULL;

   if (!arguments_are_valid) {
      return output;
   }

   BOOL engine_enabled = params->enabled >= 0.5f;
   BOOL effect_enabled = params->dofEnabled >= 0.5f;
   BOOL has_output = params->dofAmount > 0.0f || params->dofDebugView > 0.5f;
   output.active = engine_enabled && effect_enabled && depth_usable && has_output;

   if (!output.active) {
      ps_dof_effect_reset(effect);

      return output;
   }

   float render_scale = params->dofRenderScale;
   BOOL scale_is_valid = render_scale >= 0.25f && render_scale <= 1.0f;

   if (!scale_is_valid) {
      render_scale = 0.5f;
   }

   NSUInteger width = static_cast<NSUInteger>(static_cast<float>(scene_width) * render_scale);
   NSUInteger height = static_cast<NSUInteger>(static_cast<float>(scene_height) * render_scale);
   width = width < 1 ? 1 : width;
   height = height < 1 ? 1 : height;

   prepare_targets(effect, source.device, width, height);

   BOOL pipelines_are_ready = pipelines->dof_coc != nil && pipelines->dof_gather != nil;
   pipelines_are_ready = pipelines_are_ready && pipelines->dof_near_fill != nil;
   BOOL targets_are_ready = effect->pack != nil && effect->far_field != nil;
   targets_are_ready = targets_are_ready && effect->near_field != nil && effect->scratch != nil;

   if (!pipelines_are_ready || !targets_are_ready) {
      output.active = NO;

      return output;
   }

   BOOL already_processed = effect->last_processed_frame == present_token;

   if (!already_processed) {
      ps_fullscreen_encode(command_buffer, pipelines->dof_coc, effect->pack,
                           MTLLoadActionDontCare, source, depth, nil, nil, nil, nil,
                           nil, nil, nil, params);
      ps_fullscreen_encode_mrt(command_buffer, pipelines->dof_gather, effect->far_field,
                              effect->scratch, effect->pack, params);
      ps_fullscreen_encode(command_buffer, pipelines->dof_near_fill, effect->near_field,
                           MTLLoadActionDontCare, effect->scratch, nil, nil, nil, nil,
                           nil, nil, nil, nil, params);
      effect->last_processed_frame = present_token;
   }

   output.pack = effect->pack;
   output.far_field = effect->far_field;
   output.near_field = effect->near_field;

   return output;
}
