#pragma once

#import <Metal/Metal.h>
#import <os/lock.h>

#include <limits.h>

#include "PSParams.h"
#include "PSRenderPipelineSet.h"

typedef struct {
   __strong id<MTLTexture> meter;
   __strong id<MTLBuffer> readbacks[3];
   NSUInteger readback_cursor;
   unsigned int last_metered_frame;
   float current_ev;
   float average_luma;
   double last_time;
   os_unfair_lock lock;
} PSAutoExposureEffect;

void ps_auto_exposure_reset(PSAutoExposureEffect *effect);
float ps_auto_exposure_update(PSAutoExposureEffect *effect,
                              id<MTLCommandBuffer> command_buffer,
                              const PSRenderPipelineSet *pipelines,
                              id<MTLTexture> source,
                              unsigned int present_token,
                              BOOL active,
                              const PSParams *params);
void ps_auto_exposure_state(PSAutoExposureEffect *effect, float *ev, float *average_luma);
