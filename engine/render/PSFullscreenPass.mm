#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "PSFullscreenPass.h"

void ps_fullscreen_encode(id<MTLCommandBuffer> command_buffer,
                            id<MTLRenderPipelineState> pipeline,
                            id<MTLTexture> target,
                            MTLLoadAction load_action,
                            id<MTLTexture> src0,
                            id<MTLTexture> src1,
                            id<MTLTexture> src2,
                            id<MTLTexture> src3,
                            id<MTLTexture> src4,
                            id<MTLTexture> src5,
                            id<MTLTexture> src6,
                            id<MTLTexture> src7,
                            id<MTLTexture> src8,
                            const PSParams *params) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = load_action;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];

   if (src0 != nil) {
      [encoder setFragmentTexture:src0 atIndex:0];
   }
   if (src1 != nil) {
      [encoder setFragmentTexture:src1 atIndex:1];
   }
   if (src2 != nil) {
      [encoder setFragmentTexture:src2 atIndex:2];
   }
   if (src3 != nil) {
      [encoder setFragmentTexture:src3 atIndex:3];
   }
   if (src4 != nil) {
      [encoder setFragmentTexture:src4 atIndex:4];
   }
   if (src5 != nil) {
      [encoder setFragmentTexture:src5 atIndex:5];
   }
   if (src6 != nil) {
      [encoder setFragmentTexture:src6 atIndex:6];
   }
   if (src7 != nil) {
      [encoder setFragmentTexture:src7 atIndex:7];
   }
   if (src8 != nil) {
      [encoder setFragmentTexture:src8 atIndex:8];
   }

   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// Texture-list form for passes that bind more than the positional helper above
// carries. The composite is one of them now that depth of field adds three.
void ps_fullscreen_encode_list(id<MTLCommandBuffer> command_buffer,
                                 id<MTLRenderPipelineState> pipeline,
                                 id<MTLTexture> target,
                                 MTLLoadAction load_action,
                                 id<MTLTexture> const *sources,
                                 NSUInteger count,
                                 const PSParams *params) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target;
   pass.colorAttachments[0].loadAction = load_action;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];

   for (NSUInteger index = 0; index < count; index++) {
      if (sources[index] != nil) {
         [encoder setFragmentTexture:sources[index] atIndex:index];
      }
   }

   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

void ps_fullscreen_encode_mrt(id<MTLCommandBuffer> command_buffer,
                                id<MTLRenderPipelineState> pipeline,
                                id<MTLTexture> target0,
                                id<MTLTexture> target1,
                                id<MTLTexture> source,
                                const PSParams *params) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target0;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[1].texture = target1;
   pass.colorAttachments[1].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[1].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];
   [encoder setFragmentTexture:source atIndex:0];
   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

void ps_fullscreen_encode_mrt_list(id<MTLCommandBuffer> command_buffer,
                                     id<MTLRenderPipelineState> pipeline,
                                     id<MTLTexture> target0,
                                     id<MTLTexture> target1,
                                     id<MTLTexture> const *sources,
                                     NSUInteger count,
                                     const PSParams *params) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = target0;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[1].texture = target1;
   pass.colorAttachments[1].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[1].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];

   for (NSUInteger index = 0; index < count; index++) {
      if (sources[index] != nil) {
         [encoder setFragmentTexture:sources[index] atIndex:index];
      }
   }

   [encoder setFragmentBytes:params length:sizeof(*params) atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}
