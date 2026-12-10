#pragma once

#import <Metal/Metal.h>

#include <limits.h>

#include "PSParams.h"
#include "PSRenderPipelineSet.h"

typedef struct {
   __strong id<MTLTexture> prepared;
   __strong id<MTLTexture> target;
   __strong id<MTLTexture> scratch;
   __strong id<MTLTexture> depth;
   NSUInteger width;
   NSUInteger height;
   unsigned int last_processed_frame;
} PSGIEffect;

typedef struct {
   __strong id<MTLTexture> illumination;
   __strong id<MTLTexture> depth;
   BOOL active;
} PSGIOutput;

void ps_gi_effect_reset(PSGIEffect *effect);
PSGIOutput ps_gi_effect_encode(PSGIEffect *effect,
                               id<MTLCommandBuffer> command_buffer,
                               const PSRenderPipelineSet *pipelines,
                               id<MTLTexture> source,
                               id<MTLTexture> depth,
                               NSUInteger scene_width,
                               NSUInteger scene_height,
                               BOOL depth_usable,
                               unsigned int present_token,
                               const PSParams *params);
