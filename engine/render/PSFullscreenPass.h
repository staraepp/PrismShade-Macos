#pragma once

#import <Metal/Metal.h>

#include "PSParams.h"

void ps_fullscreen_encode(id<MTLCommandBuffer> command_buffer,
                          id<MTLRenderPipelineState> pipeline,
                          id<MTLTexture> target,
                          MTLLoadAction load_action,
                          id<MTLTexture> source0,
                          id<MTLTexture> source1,
                          id<MTLTexture> source2,
                          id<MTLTexture> source3,
                          id<MTLTexture> source4,
                          id<MTLTexture> source5,
                          id<MTLTexture> source6,
                          id<MTLTexture> source7,
                          id<MTLTexture> source8,
                          const PSParams *params);

void ps_fullscreen_encode_list(id<MTLCommandBuffer> command_buffer,
                               id<MTLRenderPipelineState> pipeline,
                               id<MTLTexture> target,
                               MTLLoadAction load_action,
                               id<MTLTexture> const *sources,
                               NSUInteger count,
                               const PSParams *params);

void ps_fullscreen_encode_mrt(id<MTLCommandBuffer> command_buffer,
                              id<MTLRenderPipelineState> pipeline,
                              id<MTLTexture> target0,
                              id<MTLTexture> target1,
                              id<MTLTexture> source,
                              const PSParams *params);

void ps_fullscreen_encode_mrt_list(id<MTLCommandBuffer> command_buffer,
                                   id<MTLRenderPipelineState> pipeline,
                                   id<MTLTexture> target0,
                                   id<MTLTexture> target1,
                                   id<MTLTexture> const *sources,
                                   NSUInteger count,
                                   const PSParams *params);
