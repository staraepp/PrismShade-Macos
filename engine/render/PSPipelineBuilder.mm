#import "PSPipelineBuilder.h"

#include <stdio.h>

#include "PSDiagnostics.h"

id<MTLRenderPipelineState> ps_pipeline_build_fragment(id<MTLDevice> device,
                                                      id<MTLLibrary> library,
                                                      id<MTLFunction> vertex_function,
                                                      NSString *fragment_name,
                                                      MTLPixelFormat color_format,
                                                      BOOL additive_blend) {
   id<MTLFunction> fragment_function = [library newFunctionWithName:fragment_name];

   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
   descriptor.vertexFunction = vertex_function;
   descriptor.fragmentFunction = fragment_function;
   descriptor.colorAttachments[0].pixelFormat = color_format;

   if (additive_blend) {
      descriptor.colorAttachments[0].blendingEnabled = YES;
      descriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
      descriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
      descriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
      descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
      descriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      descriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
   }

   NSError *error = nil;
   id<MTLRenderPipelineState> state =
      [device newRenderPipelineStateWithDescriptor:descriptor error:&error];

   if (state == nil) {
      char line[256];
      snprintf(line, sizeof(line), "pipeline %s build failed: %s",
               fragment_name.UTF8String, error.localizedDescription.UTF8String);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   }

   return state;
}

id<MTLRenderPipelineState> ps_pipeline_build_mrt(id<MTLDevice> device,
                                                 id<MTLLibrary> library,
                                                 id<MTLFunction> vertex_function,
                                                 NSString *fragment_name,
                                                 MTLPixelFormat color_format,
                                                 MTLPixelFormat color_format1) {
   id<MTLFunction> fragment_function = [library newFunctionWithName:fragment_name];

   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
   descriptor.vertexFunction = vertex_function;
   descriptor.fragmentFunction = fragment_function;
   descriptor.colorAttachments[0].pixelFormat = color_format;
   descriptor.colorAttachments[1].pixelFormat = color_format1;

   NSError *error = nil;
   id<MTLRenderPipelineState> state =
      [device newRenderPipelineStateWithDescriptor:descriptor error:&error];

   if (state == nil) {
      char line[256];
      snprintf(line, sizeof(line), "mrt pipeline %s build failed: %s",
               fragment_name.UTF8String, error.localizedDescription.UTF8String);
      ps_diag_write("/tmp/prismshade_scene.txt", line);
   }

   return state;
}
