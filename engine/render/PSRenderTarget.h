#pragma once

#import <Metal/Metal.h>

id<MTLTexture> ps_render_target_create(id<MTLDevice> device,
                                       MTLPixelFormat format,
                                       NSUInteger width,
                                       NSUInteger height,
                                       BOOL mipmapped);
