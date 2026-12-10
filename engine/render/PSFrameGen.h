#pragma once

#import <Metal/Metal.h>

#include <string>

#include "PSFrameCamera.h"

// Frame generation: a frame halfway between two finished frames, made by MetalFX frame
// interpolation from both frames, the newer one's depth and motion vectors worked out from
// that depth and the two frames' cameras. Nothing here names the game; the caller hands in
// generic frames and presents what comes back.
//
// Without object motion vectors, anything that moves by itself (avatars, vehicles) is
// moved as if it were still, by the camera's motion only. A frame whose camera, depth or
// size cannot be trusted generates nothing, and the next one starts the history again.

struct PSFrameGenFrame {
   // The finished frame, before PrismShade's overlay. Read only.
   id<MTLTexture> color;

   // Reversed-Z depth of the same frame, 32-bit float or a 32-bit depth format, single
   // sample. Its size may differ from the color's; nil when the frame has none.
   id<MTLTexture> depth;

   PSFrameCamera camera;

   // When the frame was presented, in seconds on any steady clock.
   double seconds;
};

enum class PSFrameGenVerdict {
   generated,
   first_frame,
   warming_up,
   unsupported,
   no_depth,
   no_camera,
   camera_cut,
   size_changed,
   too_far_apart,
   failed,
};

const char *ps_frame_gen_verdict_text(PSFrameGenVerdict verdict);

struct PSFrameGen;

// Nullptr with the reason when this Mac cannot generate frames (macOS before 26, a GPU
// MetalFX frame interpolation does not support, or a kernel that did not build).
PSFrameGen *ps_frame_gen_create(id<MTLDevice> device, std::string &problem);
void ps_frame_gen_destroy(PSFrameGen *frame_gen);

// Encodes into command_buffer: keeps a copy of frame.color for the next call and, when the
// frame before it can be trusted, the frame halfway between that one and this into
// *generated, a private texture of frame.color's size and format that stays the module's
// and is overwritten by the next call. *generated is nil unless the verdict is generated.
PSFrameGenVerdict ps_frame_gen_encode(PSFrameGen *frame_gen, id<MTLCommandBuffer> command_buffer,
                                      const PSFrameGenFrame &frame, id<MTLTexture> *generated);

// Forgets the previous frames. MetalFX needs two frames after a reset before it interpolates,
// so the next two calls generate nothing.
void ps_frame_gen_reset(PSFrameGen *frame_gen);

// For checks: the motion texture the last call wrote, as a fraction of the frame, towards
// where each pixel was in the previous frame.
id<MTLTexture> ps_frame_gen_motion(PSFrameGen *frame_gen);

// For checks: generate with every motion vector zero, which MetalFX then reads as a scene
// that did not move.
void ps_frame_gen_set_zero_motion(PSFrameGen *frame_gen, bool zero_motion);
