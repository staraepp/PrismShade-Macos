#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "PSGIEffect.h"

#include "PSDiagnostics.h"
#include "PSFullscreenPass.h"
#include "PSRenderFormats.h"
#include "PSRenderTarget.h"

static const MTLPixelFormat kPackFormat = MTLPixelFormatRGBA16Float;
static const MTLPixelFormat kDepthFormat = kPSGIDepthFormat;
static const NSUInteger kPackMipCount = 4;

void ps_gi_effect_reset(PSGIEffect *effect) {
   if (effect == NULL) {
      return;
   }

   effect->prepared = nil;
   effect->target = nil;
   effect->scratch = nil;
   effect->depth = nil;
   effect->width = 0;
   effect->height = 0;
   effect->last_processed_frame = UINT_MAX;
}

static id<MTLTexture> make_prepared_texture(id<MTLDevice> device, NSUInteger width,
                                            NSUInteger height) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kPackFormat
                                                         width:width
                                                        height:height
                                                     mipmapped:YES];
   descriptor.mipmapLevelCount = kPackMipCount;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;

   return [device newTextureWithDescriptor:descriptor];
}

static void prepare_targets(PSGIEffect *effect, id<MTLDevice> device,
                            NSUInteger width, NSUInteger height) {
   // Exactly the size asked for: the shaders take their aspect and texel
   // size from the target, so padding would stretch geometry and blurs.
   NSUInteger allocated_width = width;
   NSUInteger allocated_height = height;
   BOOL dimensions_match = effect->width == allocated_width && effect->height == allocated_height;
   BOOL targets_exist = effect->prepared != nil && effect->target != nil;
   targets_exist = targets_exist && effect->scratch != nil && effect->depth != nil;

   if (dimensions_match && targets_exist) {
      return;
   }

   effect->prepared = make_prepared_texture(device, allocated_width, allocated_height);
   effect->target = ps_render_target_create(device, kPackFormat, allocated_width,
                                             allocated_height, NO);
   effect->scratch = ps_render_target_create(device, kPackFormat, allocated_width,
                                              allocated_height, NO);
   effect->depth = ps_render_target_create(device, kDepthFormat, allocated_width,
                                            allocated_height, NO);
   effect->width = allocated_width;
   effect->height = allocated_height;
   effect->last_processed_frame = UINT_MAX;

   char line[128];
   snprintf(line, sizeof(line), "GI target %lux%lu", (unsigned long)allocated_width,
            (unsigned long)allocated_height);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
}

PSGIOutput ps_gi_effect_encode(PSGIEffect *effect,
                               id<MTLCommandBuffer> command_buffer,
                               const PSRenderPipelineSet *pipelines,
                               id<MTLTexture> source,
                               id<MTLTexture> depth,
                               NSUInteger scene_width,
                               NSUInteger scene_height,
                               BOOL depth_usable,
                               unsigned int present_token,
                               const PSParams *params) {
   PSGIOutput output = {};
   BOOL arguments_are_valid = effect != NULL && command_buffer != nil && pipelines != NULL;
   arguments_are_valid = arguments_are_valid && source != nil && depth != nil && params != NULL;

   if (!arguments_are_valid) {
      return output;
   }

   BOOL engine_enabled = params->enabled >= 0.5f;
   BOOL effect_enabled = params->giEnabled >= 0.5f;
   BOOL has_output = params->giAmount > 0.0f || params->giDebugView > 0.5f;
   output.active = engine_enabled && effect_enabled && depth_usable && has_output;

   if (!output.active) {
      ps_gi_effect_reset(effect);

      return output;
   }

   float render_scale = params->giRenderScale;
   BOOL scale_is_valid = render_scale >= 0.25f && render_scale <= 1.0f;

   if (!scale_is_valid) {
      render_scale = 0.25f;
   }

   NSUInteger width = static_cast<NSUInteger>(static_cast<float>(scene_width) * render_scale);
   NSUInteger height = static_cast<NSUInteger>(static_cast<float>(scene_height) * render_scale);
   width = width < 1 ? 1 : width;
   height = height < 1 ? 1 : height;

   prepare_targets(effect, source.device, width, height);

   BOOL pipelines_are_ready = pipelines->gi_prepare != nil && pipelines->gi != nil;
   pipelines_are_ready = pipelines_are_ready && pipelines->gi_blur_h != nil;
   pipelines_are_ready = pipelines_are_ready && pipelines->gi_blur_v != nil;
   BOOL targets_are_ready = effect->prepared != nil && effect->target != nil;
   targets_are_ready = targets_are_ready && effect->scratch != nil && effect->depth != nil;

   if (!pipelines_are_ready || !targets_are_ready) {
      output.active = NO;

      return output;
   }

   BOOL already_processed = effect->last_processed_frame == present_token;

   if (!already_processed) {
      id<MTLTexture> prepare_sources[2] = {source, depth};
      ps_fullscreen_encode_mrt_list(command_buffer, pipelines->gi_prepare, effect->prepared,
                                    effect->depth, prepare_sources, 2, params);

      id<MTLBlitCommandEncoder> mip_encoder = [command_buffer blitCommandEncoder];
      [mip_encoder generateMipmapsForTexture:effect->prepared];
      [mip_encoder endEncoding];

      ps_fullscreen_encode(command_buffer, pipelines->gi, effect->target,
                           MTLLoadActionDontCare, effect->prepared, effect->depth, nil,
                           nil, nil, nil, nil, nil, nil, params);
      ps_fullscreen_encode(command_buffer, pipelines->gi_blur_h, effect->scratch,
                           MTLLoadActionDontCare, effect->target, effect->depth, nil,
                           nil, nil, nil, nil, nil, nil, params);
      ps_fullscreen_encode(command_buffer, pipelines->gi_blur_v, effect->target,
                           MTLLoadActionDontCare, effect->scratch, effect->depth, nil,
                           nil, nil, nil, nil, nil, nil, params);
      effect->last_processed_frame = present_token;
   }

   output.illumination = effect->target;
   output.depth = effect->depth;

   return output;
}
