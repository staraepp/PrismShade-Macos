#pragma once

#import <Metal/Metal.h>

#ifdef __cplusplus
extern "C" {
#endif

// Given a render pass, returns the single-sample target we can actually grade:
// the color attachment itself when it is not multisampled, otherwise its
// resolve texture. Returns nil when neither is gradeable.
id<MTLTexture> ps_scene_grade_texture(MTLRenderPassDescriptor *descriptor);

// Signature match for Roblox's 3D scene pass: a depth attachment present, a
// gradeable single-sample target, an HDR scene color format, and a large area.
// Robust to 4x MSAA and half-res because it keys off the resolve target.
BOOL ps_signature_is_scene(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor);

// The same signature without the gradeable target, which only the pass that resolves has. It
// matches every pass that draws the 3D scene, including the first, which clears and stores the
// multisampled target without a resolve, and is what the ray traced reflections collect from.
BOOL ps_signature_is_scene_geometry(id<MTLTexture> color0, MTLRenderPassDescriptor *descriptor);

// Records the active layer's drawable size so the scene-area floor can scale
// with the display rather than using a fixed pixel count. Called each frame
// from the nextDrawable hook.
void ps_scene_detect_note_drawable_size(unsigned long width, unsigned long height);

#ifdef __cplusplus
}
#endif
