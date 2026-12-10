#pragma once

#import <Metal/Metal.h>

#include <cstdint>

#include "PSFrameCamera.h"

// Where in Roblox's frame a call sits. Effects run at one stage only:
// beneath Roblox's UI on the scene grade, or on the presented image with the
// UI in it, which is where ReShade runs (see ps_fx_after_ui).
enum class PSFXStage {
   before_ui,
   after_ui,
};

// The camera's clip planes in studs, which turn Roblox's reversed-Z depth into
// distance for presets that ask for it (ps_fx_real_depth) and for
// depth-of-field effects in every preset. Those effects get that distance
// encoded the way their RESHADE_DEPTH_* definitions decode depth, so
// ReShade's linearization returns the distance over its far plane (ADR 0009,
// ADR 0010, ADR 0011). For them, planes that are not positive and increasing
// give no depth. Other effects read Roblox's depth unchanged.
struct PSFXClipPlanes {
   float near_plane = 0.0f;
   float far_plane = 0.0f;
};

// Encodes the enabled ReShade FX techniques onto `scene`, in preset order,
// on the caller's command buffer, when `stage` is the stage effects run at.
// `depth` is the frame's resolved depth as Roblox wrote it, or its copy from
// ps_fx_snapshot_depth, or nil. Returns true when anything was encoded.
//
// `scene_epoch` counts the scene renders PrismBridge observed. A grade that
// reaches the same scene texture again without a new render in between must
// not run effects a second time, or every effect would stack on itself.
//
// `camera` is the camera the scene was drawn with, which Steady effects needs
// to smooth over time: nullptr when no camera is read this session, invalid
// when it is not known for this frame.
bool ps_fx_render(id<MTLCommandBuffer> command_buffer, PSFXStage stage, id<MTLTexture> scene,
                  id<MTLTexture> depth, PSFXClipPlanes clip, uint64_t scene_epoch,
                  const PSFrameCamera *camera = nullptr);

// Copies `depth` unchanged into a single-channel float texture on
// `command_buffer` and returns it, or nil while that is not possible. Effects
// after the UI run at present, which can come before, between or after the
// next frame's scene passes, when Roblox's depth may already hold part of that
// next frame. The composite reads a finished scene, so a copy taken on its
// command buffer belongs to one whole frame.
id<MTLTexture> ps_fx_snapshot_depth(id<MTLCommandBuffer> command_buffer, id<MTLTexture> depth);

// For hosts that render recordings: returns what effects carry from one frame
// to the next to how a build leaves it, so frames rendered afterwards do not
// depend on how many were drawn before, such as while effects were still
// building. The textures effects draw into at the current frame size are
// cleared, with their source images loaded again, on `command_buffer`, and
// runtime-driven uniforms such as "pingpong" start over.
void ps_fx_reset_history(id<MTLCommandBuffer> command_buffer);

// For hosts that render recordings: true once the pipelines that give effects
// their depth are ready on `device`. Asking starts building them.
bool ps_fx_depth_ready(id<MTLDevice> device);
