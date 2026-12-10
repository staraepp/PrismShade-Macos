#pragma once

#import <Metal/Metal.h>

#include <limits.h>

#include "PSParams.h"
#include "PSRenderPipelineSet.h"

typedef struct {
   __strong id<MTLTexture> prepared;
   __strong id<MTLTexture> target;
   __strong id<MTLTexture> scratch;
   NSUInteger width;
   NSUInteger height;
   unsigned int last_processed_frame;
} PSAOEffect;

typedef struct {
   __strong id<MTLTexture> occlusion;
   __strong id<MTLTexture> prepared;
   BOOL active;
} PSAOOutput;

void ps_ao_effect_reset(PSAOEffect *effect);
PSAOOutput ps_ao_effect_encode(PSAOEffect *effect,
                               id<MTLCommandBuffer> command_buffer,
                               const PSRenderPipelineSet *pipelines,
                               id<MTLTexture> source,
                               id<MTLTexture> depth,
                               NSUInteger scene_width,
                               NSUInteger scene_height,
                               BOOL depth_usable,
                               unsigned int present_token,
                               const PSParams *params);
