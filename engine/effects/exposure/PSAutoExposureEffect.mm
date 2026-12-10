#import <QuartzCore/QuartzCore.h>

#include <math.h>
#include <unistd.h>

#include "PSAutoExposureEffect.h"

#include "PSDiagnostics.h"
#include "PSFullscreenPass.h"

static const NSUInteger kMeterSize = 64;
static const NSUInteger kMeterMipCount = 7;
static const NSUInteger kReadbackCount = 3;

// Bloom, flare, god rays and the composite all scale by exp2 of the adapted EV,
// which overflows to infinity from 128 EV. Typed rails can ask for far more.
static const float kAdaptationLimitEV = 64.0f;

static void prepare_meter(PSAutoExposureEffect *effect, id<MTLDevice> device) {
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

   ps_diag_write("/tmp/prismshade_scene.txt", "AE meter 64x64 mips=7");
}

static double delta_seconds(PSAutoExposureEffect *effect) {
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

static double step_toward(PSAutoExposureEffect *effect, float target_ev,
                          float speed_up, float speed_down) {
   double delta = delta_seconds(effect);

   os_unfair_lock_lock(&effect->lock);
   float current = effect->current_ev;
   float speed = target_ev > current ? speed_down : speed_up;
   float blend = 1.0f - expf(-(float)delta * fmaxf(speed, 0.01f));
   effect->current_ev = current + (target_ev - current) * blend;
   os_unfair_lock_unlock(&effect->lock);

   return delta;
}

static void release_toward_neutral(PSAutoExposureEffect *effect, const PSParams *params) {
   os_unfair_lock_lock(&effect->lock);
   BOOL already_neutral = fabsf(effect->current_ev) < 1e-4f;
   os_unfair_lock_unlock(&effect->lock);

   if (already_neutral) {
      os_unfair_lock_lock(&effect->lock);
      effect->current_ev = 0.0f;
      os_unfair_lock_unlock(&effect->lock);
      delta_seconds(effect);

      return;
   }

   step_toward(effect, 0.0f, params->aeSpeedUp, params->aeSpeedDown);
}

static void resolve_readback(PSAutoExposureEffect *effect, id<MTLBuffer> readback,
                             const PSParams *params) {
   const __fp16 *packed = (const __fp16 *)readback.contents;
   float weighted_log = (float)packed[0];
   float weight = (float)packed[1];

   if (!(weight > 0.0f)) {
      return;
   }

   float average_luma = exp2f(weighted_log / weight);
   float safe_target = fmaxf(params->aeTargetLuma, 1e-6f);
   float safe_luma = fmaxf(average_luma, 1e-6f);
   float target = log2f(safe_target / safe_luma) + params->aeCompensation;
   target = fminf(fmaxf(target, params->aeMinEV), params->aeMaxEV);
   target = fminf(fmaxf(target, -kAdaptationLimitEV), kAdaptationLimitEV);

   os_unfair_lock_lock(&effect->lock);
   float current = effect->current_ev;
   os_unfair_lock_unlock(&effect->lock);

   double delta;
   BOOL inside_deadband = fabsf(target - current) < 0.03f;

   if (inside_deadband) {
      delta = delta_seconds(effect);
   } else {
      delta = step_toward(effect, target, params->aeSpeedUp, params->aeSpeedDown);
   }

   os_unfair_lock_lock(&effect->lock);
   effect->average_luma = average_luma;
   current = effect->current_ev;
   os_unfair_lock_unlock(&effect->lock);

   static unsigned long long report_tick = 0;
   BOOL should_report = (report_tick++ % 300) == 0;

   if (!should_report) {
      return;
   }

   char line[192];
   snprintf(line, sizeof(line),
            "AE pid=%d luma=%.5f targetEV=%.3f ev=%.3f dt=%.4f target=%.3f min=%.2f max=%.2f comp=%.2f",
            getpid(), average_luma, target, current, delta, params->aeTargetLuma,
            params->aeMinEV, params->aeMaxEV, params->aeCompensation);
   ps_diag_write("/tmp/prismshade_ae.txt", line);
}

void ps_auto_exposure_reset(PSAutoExposureEffect *effect) {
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
   effect->current_ev = 0.0f;
   effect->average_luma = 0.0f;
   effect->last_time = 0.0;
   os_unfair_lock_unlock(&effect->lock);
}

float ps_auto_exposure_update(PSAutoExposureEffect *effect,
                              id<MTLCommandBuffer> command_buffer,
                              const PSRenderPipelineSet *pipelines,
                              id<MTLTexture> source,
                              unsigned int present_token,
                              BOOL active,
                              const PSParams *params) {
   BOOL arguments_are_valid = effect != NULL && command_buffer != nil && pipelines != NULL;
   arguments_are_valid = arguments_are_valid && source != nil && params != NULL;

   if (!arguments_are_valid) {
      return 0.0f;
   }

   if (!active) {
      release_toward_neutral(effect, params);

      os_unfair_lock_lock(&effect->lock);
      float current = effect->current_ev;
      os_unfair_lock_unlock(&effect->lock);

      return current;
   }

   BOOL already_metered = effect->last_metered_frame == present_token;

   if (!already_metered) {
      prepare_meter(effect, source.device);

      NSUInteger slot = effect->readback_cursor % kReadbackCount;
      id<MTLBuffer> readback = effect->readbacks[slot];
      effect->readback_cursor = (effect->readback_cursor + 1) % kReadbackCount;

      BOOL meter_ready = pipelines->ae_meter != nil && effect->meter != nil && readback != nil;

      if (meter_ready) {
         ps_fullscreen_encode(command_buffer, pipelines->ae_meter, effect->meter,
                              MTLLoadActionDontCare, source, nil, nil, nil, nil, nil,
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

   os_unfair_lock_lock(&effect->lock);
   float current = effect->current_ev;
   os_unfair_lock_unlock(&effect->lock);

   return current;
}

void ps_auto_exposure_state(PSAutoExposureEffect *effect, float *ev, float *average_luma) {
   if (effect == NULL) {
      return;
   }

   os_unfair_lock_lock(&effect->lock);

   if (ev != NULL) {
      *ev = effect->current_ev;
   }
   if (average_luma != NULL) {
      *average_luma = effect->average_luma;
   }

   os_unfair_lock_unlock(&effect->lock);
}
