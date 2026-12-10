#pragma once

#import <Metal/Metal.h>

id<MTLRenderPipelineState> ps_pipeline_build_fragment(id<MTLDevice> device,
                                                      id<MTLLibrary> library,
                                                      id<MTLFunction> vertex_function,
                                                      NSString *fragment_name,
                                                      MTLPixelFormat color_format,
                                                      BOOL additive_blend);

id<MTLRenderPipelineState> ps_pipeline_build_mrt(id<MTLDevice> device,
                                                 id<MTLLibrary> library,
                                                 id<MTLFunction> vertex_function,
                                                 NSString *fragment_name,
                                                 MTLPixelFormat color_format,
                                                 MTLPixelFormat color_format1);
