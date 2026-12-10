#pragma once

#import <Metal/Metal.h>

#include <limits.h>

#include "PSParams.h"
#include "PSRenderPipelineSet.h"

typedef struct {
   __strong id<MTLTexture> pack;
   __strong id<MTLTexture> far_field;
   __strong id<MTLTexture> near_field;
   __strong id<MTLTexture> scratch;
   NSUInteger width;
   NSUInteger height;
   unsigned int last_processed_frame;
} PSDoFEffect;

typedef struct {
   __strong id<MTLTexture> pack;
   __strong id<MTLTexture> far_field;
   __strong id<MTLTexture> near_field;
   BOOL active;
} PSDoFOutput;

void ps_dof_effect_reset(PSDoFEffect *effect);
PSDoFOutput ps_dof_effect_encode(PSDoFEffect *effect,
                                 id<MTLCommandBuffer> command_buffer,
                                 const PSRenderPipelineSet *pipelines,
                                 id<MTLTexture> source,
                                 id<MTLTexture> depth,
                                 NSUInteger scene_width,
                                 NSUInteger scene_height,
                                 BOOL depth_usable,
                                 unsigned int present_token,
                                 const PSParams *params);
