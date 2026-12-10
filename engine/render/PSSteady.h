#pragma once

#import <Metal/Metal.h>

#include <cstdint>
#include <string>

#include "PSFrameCamera.h"

// Steady effects: smooths what a run of noisy depth effects (ambient occlusion, reflections,
// global illumination) added to the image, without touching the effects themselves. The image
// is kept before the run; after it, the run's contribution, taken per channel relative to the
// colour underneath so surface detail and colour stay sharp, is averaged over a box across and
// then down as wide as the effects' noise pattern, weighted by how well each neighbour's distance
// fits the surface through the centre. A pattern repeating that often, such as an 8x8 Bayer
// dither over eight pixels, averages out exactly.
// With a valid camera this frame and last, the result is also blended with last frame's,
// reprojected through both cameras and rejected where the distance does not match or the
// value falls outside what the neighbourhood holds now; without one it is never assumed that
// the same pixel shows the same point.
//
// Depth is reversed with no far plane: a pixel at view distance z holds near / z, the sky 0.
// Nothing here names the game or an effect; the caller decides which techniques form a run.

struct PSSteady;

enum class PSSteadyVerdict {
   // Nothing was changed: no depth, or the textures could not be made.
   skipped,
   // Smoothed in the image only.
   spatial,
   // Smoothed in the image and over time.
   over_time,
};

const char *ps_steady_verdict_text(PSSteadyVerdict verdict);

// Starts building the kernels in the background; nullptr only without a device.
PSSteady *ps_steady_create(id<MTLDevice> device);
void ps_steady_destroy(PSSteady *steady);

// True once everything needed for images of `format` is built. Asking for a format the first
// time starts building its last pass in the background.
bool ps_steady_ready(PSSteady *steady, MTLPixelFormat format);

// Why the kernels did not build, or empty.
std::string ps_steady_problem(PSSteady *steady);

// Keeps `scene` as it is before run `group`'s techniques encode onto it. `group_key` names
// the run's techniques; a run whose key changes starts its history again. False when the
// image cannot be kept, and then ps_steady_finish must not be called for this run.
bool ps_steady_begin(PSSteady *steady, id<MTLCommandBuffer> command_buffer, id<MTLTexture> scene, uint32_t group,
                     uint64_t group_key);

// After run `group`'s techniques: replaces their contribution to `scene` with the smoothed one.
// `depth` is the frame's depth, any size, read through its first channel. `pattern_pixels` is how
// often the techniques' noise repeats, 2 to 8; the box is no wider, so detail is kept.
PSSteadyVerdict ps_steady_finish(PSSteady *steady, id<MTLCommandBuffer> command_buffer, id<MTLTexture> scene,
                                 id<MTLTexture> depth, const PSFrameCamera &camera, uint32_t group,
                                 uint32_t pattern_pixels);

// Forgets every run's history.
void ps_steady_reset(PSSteady *steady);
