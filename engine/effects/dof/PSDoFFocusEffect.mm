#import <QuartzCore/QuartzCore.h>

#include <math.h>
#include <unistd.h>

#include "PSDoFFocusEffect.h"

#include "PSDiagnostics.h"
#include "PSFullscreenPass.h"

static const NSUInteger kMeterSize = 64;
static const NSUInteger kMeterMipCount = 7;
static const NSUInteger kReadbackCount = 3;

static void prepare_meter(PSDoFFocusEffect *effect, id<MTLDevice> device) {
   if (effect->meter != nil) {
      return;
   }

   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                         width:kMeterSize
                                                        height:kMeterSize
                                                     mipmapped:YES];
   descriptor.mipmapLevelCount = kMeterMipCount;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;

   effect->meter = [device newTextureWithDescriptor:descriptor];

   for (NSUInteger slot = 0; slot < kReadbackCount; slot += 1) {
      effect->readbacks[slot] = [device newBufferWithLength:8
                                                    options:MTLResourceStorageModeShared];
   }
}

static double delta_seconds(PSDoFFocusEffect *effect) {
   double now = CACurrentMediaTime();

   os_unfair_lock_lock(&effect->lock);
   double previous = effect->last_time;
   effect->last_time = now;
   os_unfair_lock_unlock(&effect->lock);

   if (previous <= 0.0) {
      return 0.0;
   }

   double delta = now - previous;
   delta = delta < 0.0 ? 0.0 : delta;
   delta = delta > 0.25 ? 0.25 : delta;

   return delta;
}

static double step_toward(PSDoFFocusEffect *effect, float target, float speed) {
   double delta = delta_seconds(effect);

   os_unfair_lock_lock(&effect->lock);
   float current = effect->current_focus;
   float blend = 1.0f - expf(-(float)delta * fmaxf(speed, 0.01f));
   effect->current_focus = current + (target - current) * blend;
   os_unfair_lock_unlock(&effect->lock);

   return delta;
}

static void resolve_readback(PSDoFFocusEffect *effect, id<MTLBuffer> readback,
                             const PSParams *params) {
   const __fp16 *packed = (const __fp16 *)readback.contents;
   float weighted_depth = (float)packed[0];
   float weight = (float)packed[1];

   if (!(weight > 0.0f)) {
      return;
   }

   float measured = weighted_depth / weight;
   float biased = measured * fmaxf(params->dofAutoBias, 0.01f);
   float target = fminf(fmaxf(biased, params->dofFocusMin), params->dofFocusMax);

   os_unfair_lock_lock(&effect->lock);
   effect->measured_focus = measured;
   os_unfair_lock_unlock(&effect->lock);

   double delta = step_toward(effect, target, params->dofAutoSpeed);

   os_unfair_lock_lock(&effect->lock);
   float current = effect->current_focus;
   os_unfair_lock_unlock(&effect->lock);

   static unsigned long long report_tick = 0;
   BOOL should_report = (report_tick++ % 300) == 0;

   if (!should_report) {
      return;
   }

   char line[224];
   snprintf(line, sizeof(line),
            "DoF pid=%d measured=%.2f target=%.2f focus=%.2f dt=%.4f mode=%.0f min=%.1f max=%.1f bias=%.2f speed=%.2f",
            getpid(), measured, target, current, delta, params->dofFocusMode,
            params->dofFocusMin, params->dofFocusMax, params->dofAutoBias,
            params->dofAutoSpeed);
   ps_diag_write("/tmp/prismshade_dof.txt", line);
}

void ps_dof_focus_reset(PSDoFFocusEffect *effect) {
   if (effect == NULL) {
      return;
   }

   effect->meter = nil;

   for (NSUInteger slot = 0; slot < kReadbackCount; slot += 1) {
      effect->readbacks[slot] = nil;
   }

   effect->readback_cursor = 0;
   effect->last_metered_frame = UINT_MAX;

   os_unfair_lock_lock(&effect->lock);
   effect->current_focus = 40.0f;
   effect->measured_focus = 40.0f;
   effect->last_time = 0.0;
   os_unfair_lock_unlock(&effect->lock);
}

void ps_dof_focus_update(PSDoFFocusEffect *effect,
                         id<MTLCommandBuffer> command_buffer,
                         const PSRenderPipelineSet *pipelines,
                         id<MTLTexture> depth,
                         unsigned int present_token,
                         BOOL dof_enabled,
                         const PSParams *params) {
   BOOL arguments_are_valid = effect != NULL && command_buffer != nil && pipelines != NULL;
   arguments_are_valid = arguments_are_valid && depth != nil && params != NULL;

   if (!arguments_are_valid) {
      return;
   }

   BOOL meter_wanted = dof_enabled;
   meter_wanted = meter_wanted && (params->dofAmount > 0.0f || params->dofDebugView > 0.5f);
   BOOL autofocus = meter_wanted && params->dofFocusMode >= 0.5f;

   if (autofocus) {
      BOOL already_metered = effect->last_metered_frame == present_token;

      if (!already_metered) {
         prepare_meter(effect, depth.device);

         NSUInteger slot = effect->readback_cursor % kReadbackCount;
         id<MTLBuffer> readback = effect->readbacks[slot];
         effect->readback_cursor = (effect->readback_cursor + 1) % kReadbackCount;

         BOOL meter_ready = pipelines->dof_meter != nil && effect->meter != nil && readback != nil;

         if (meter_ready) {
            ps_fullscreen_encode(command_buffer, pipelines->dof_meter, effect->meter,
                                 MTLLoadActionDontCare, depth, nil, nil, nil, nil, nil,
                                 nil, nil, nil, params);

            id<MTLBlitCommandEncoder> reduce = [command_buffer blitCommandEncoder];
            [reduce generateMipmapsForTexture:effect->meter];
            [reduce copyFromTexture:effect->meter
                        sourceSlice:0
                        sourceLevel:kMeterMipCount - 1
                       sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(1, 1, 1)
                           toBuffer:readback
                  destinationOffset:0
             destinationBytesPerRow:4
           destinationBytesPerImage:4];
            [reduce endEncoding];

            PSParams snapshot = *params;

            [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
               resolve_readback(effect, readback, &snapshot);
            }];

            effect->last_metered_frame = present_token;
         }
      }

      return;
   }

   if (dof_enabled) {
      step_toward(effect, params->dofFocusDistance, params->dofAutoSpeed);

      os_unfair_lock_lock(&effect->lock);
      effect->measured_focus = params->dofFocusDistance;
      os_unfair_lock_unlock(&effect->lock);

      return;
   }

   delta_seconds(effect);
}

void ps_dof_focus_state(PSDoFFocusEffect *effect, float *focus, float *measured) {
   if (effect == NULL) {
      return;
   }

   os_unfair_lock_lock(&effect->lock);

   if (focus != NULL) {
      *focus = effect->current_focus;
   }
   if (measured != NULL) {
      *measured = effect->measured_focus;
   }

   os_unfair_lock_unlock(&effect->lock);
}
