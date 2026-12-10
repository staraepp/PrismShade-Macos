#import "PSSceneDetect.h"

#include "PSGameProfile.h"
#include "PSSceneSignature.h"

static_assert(PS_GAME_FORMAT_BGRA8_UNORM == MTLPixelFormatBGRA8Unorm, "profile formats follow Metal");
static_assert(PS_GAME_FORMAT_RGB10A2_UNORM == MTLPixelFormatRGB10A2Unorm, "profile formats follow Metal");
static_assert(PS_GAME_FORMAT_RGBA16_FLOAT == MTLPixelFormatRGBA16Float, "profile formats follow Metal");

static unsigned long g_reference_drawable_width = 0;
static unsigned long g_reference_drawable_height = 0;

void ps_scene_detect_note_drawable_size(unsigned long width, unsigned long height) {
   __atomic_store_n(&g_reference_drawable_width, width, __ATOMIC_RELAXED);
   __atomic_store_n(&g_reference_drawable_height, height, __ATOMIC_RELAXED);
}

id<MTLTexture> ps_scene_grade_texture(MTLRenderPassDescriptor *descriptor) {
   id<MTLTexture> color0 = descriptor.colorAttachments[0].texture;

   if (color0.sampleCount == 1) {
      return color0;
   }

   return descriptor.colorAttachments[0].resolveTexture;
}

static BOOL signature_matches_scene(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor, BOOL needs_gradeable) {
   BOOL has_depth = descriptor.depthAttachment.texture != nil;

   id<MTLTexture> gradeable = ps_scene_grade_texture(descriptor);
   BOOL has_single_sample_target = gradeable != nil || !needs_gradeable;

   BOOL is_scene_format = ps_game_profile_accepts_scene_format(ps_game_profile_active(),
                                                                (unsigned long)color0.pixelFormat);
   unsigned long drawable_width = __atomic_load_n(&g_reference_drawable_width, __ATOMIC_RELAXED);
   unsigned long drawable_height = __atomic_load_n(&g_reference_drawable_height, __ATOMIC_RELAXED);

   PSSceneSignature signature = {};
   signature.has_depth = has_depth;
   signature.has_gradeable_target = has_single_sample_target;
   signature.has_scene_format = is_scene_format;
   signature.color_width = color0.width;
   signature.color_height = color0.height;
   signature.drawable_width = drawable_width;
   signature.drawable_height = drawable_height;

   return ps_scene_signature_matches(signature);
}

BOOL ps_signature_is_scene(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor) {
   return signature_matches_scene(color0, descriptor, YES);
}

BOOL ps_signature_is_scene_geometry(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor) {
   return signature_matches_scene(color0, descriptor, NO);
}
