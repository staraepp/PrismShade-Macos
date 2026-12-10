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
   float current_focus;
   float measured_focus;
   double last_time;
   os_unfair_lock lock;
} PSDoFFocusEffect;

void ps_dof_focus_reset(PSDoFFocusEffect *effect);
void ps_dof_focus_update(PSDoFFocusEffect *effect,
                         id<MTLCommandBuffer> command_buffer,
                         const PSRenderPipelineSet *pipelines,
                         id<MTLTexture> depth,
                         unsigned int present_token,
                         BOOL dof_enabled,
                         const PSParams *params);
void ps_dof_focus_state(PSDoFFocusEffect *effect, float *focus, float *measured);
