#import "PSRenderTarget.h"

id<MTLTexture> ps_render_target_create(id<MTLDevice> device,
                                       MTLPixelFormat format,
                                       NSUInteger width,
                                       NSUInteger height,
                                       BOOL mipmapped) {
   bool has_device = device != nil;
   bool has_area = width > 0 && height > 0;
   bool can_allocate = has_device && has_area;

   if (!can_allocate) {
      return nil;
   }

   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                         width:width
                                                        height:height
                                                     mipmapped:mipmapped];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;

   return [device newTextureWithDescriptor:descriptor];
}
