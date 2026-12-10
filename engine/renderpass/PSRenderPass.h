#pragma once

#import <Metal/Metal.h>

#include <stdint.h>

#include "PSFrameCamera.h"
#include "PSRenderState.h"

#ifdef __cplusplus
extern "C" {
#endif

// Encodes the grade onto the scene texture: blit scene -> intermediate, build
// the bloom pyramid, then render the composite back into the scene as a color
// attachment. Timed by the caller to land right before the UI composite reads
// the scene. Internally lazy-builds pipelines and sizes resources to the scene.
// `scene_epoch` counts the scene renders observed so far; the ReShade FX stage
// uses it to run once per fresh scene. `camera` is the scene's camera for the
// ReShade FX stage, as ps_fx_render takes it.
void ps_render_scene_grade(id<MTLCommandBuffer> command_buffer,
                           id<MTLTexture> scene,
                           id<MTLTexture> depth,
                           uint64_t scene_epoch,
                           const PSFrameCamera *camera);

// Present-path variant: grade straight onto the drawable texture. Kept for the
// present hook; disabled by default in favour of the scene-pass grade.
void ps_render_post_process(id<MTLCommandBuffer> command_buffer, id drawable);

// ReShade FX on the presented image, UI included, for when the devs apply
// effects after Roblox's UI as ReShade does. `depth` must belong to the scene
// this image shows, or be nil, and `camera` likewise, as ps_fx_render takes it.
// Returns YES when the command buffer holds work to commit; it encodes nothing
// while effects run before the UI.
BOOL ps_render_present_effects_wanted(void);
BOOL ps_render_present_effects(id<MTLCommandBuffer> command_buffer, id<MTLTexture> target,
                               id<MTLTexture> depth, uint64_t present_index, const PSFrameCamera *camera);

// For readers of depth at present time, effects after the UI, the recorder and frame
// generation: copies the frame's depth on the composite's command buffer, where the scene
// is finished, and returns the copy to hand to them. other_reader is true when the recorder
// or frame generation reads it. Nil when nothing reads it.
id<MTLTexture> ps_render_snapshot_present_depth(id<MTLCommandBuffer> command_buffer, id<MTLTexture> depth,
                                                BOOL other_reader);

// The clip planes effects are given with that depth.
void ps_render_present_clip_planes(float *near_plane, float *far_plane);

// Smoothed GPU time of the grade command buffer, sampled every eighth grade.
// Note this is command-buffer residency, not isolated work: it includes time
// the buffer spent queued behind Roblox's own rendering.
void ps_render_reset(void);

// Live auto-exposure state: the adapted EV currently being applied and the
// average scene luminance the meter last resolved. Either pointer may be NULL.

// Live god ray state: the eased sun position the shafts are marching toward, the
// confidence the centroid meter resolved, and the raw measurement before the
// source mode applied an anchor or an offset. Any pointer may be NULL.

// Writable single-sample stand-in for a non-writable MSAA resolve target.
id<MTLTexture> ps_resolve_swap_for(id<MTLTexture> reference);

// Sampleable single-sample depth target to resolve a multisample depth buffer.
id<MTLTexture> ps_depth_resolve_for(id<MTLTexture> reference);

#ifdef __cplusplus
}
#endif
