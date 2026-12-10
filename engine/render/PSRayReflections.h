#pragma once

#import <Metal/Metal.h>

#include <stdint.h>

#include "PSParams.h"
#include "PSRayFrame.h"

// Ray traced reflections (ADR 0029), the render core's half: traces one reflection ray per pixel
// of a reduced target for the pixels the screen-space march could not resolve, against the
// frame's view-space scene (PSRayScene), and hands back the result for the SSR chain to merge.
// It reads the SSR chain's textures and the generic frame, and knows nothing about the game.
//
// The traced world is checked against the game's own depth every frame, parts the depth shows
// are not drawn are set aside, a world that disagrees is not used at all, and the cost is held to
// a GPU time budget. On a device that cannot trace rays, or after repeated GPU trouble, it turns
// itself off and the reflections stay screen space.

typedef struct PSRayReflections PSRayReflections;

typedef struct {
   BOOL produced;
   // Premultiplied radiance in rgb and the hit weight in a, at the target size.
   __strong id<MTLTexture> color;
   // The premultiplied view depth of the hit in r.
   __strong id<MTLTexture> hitDepth;
   uint32_t targetWidth;
   uint32_t targetHeight;
} PSRayReflectionOutput;

// What the last completed trace measured, for the logs and the tests.
typedef struct {
   uint64_t frameNumber;
   uint32_t instances;
   uint32_t agreeing;
   uint32_t checked;
   uint32_t nearer;
   uint32_t farther;
   uint32_t none;
   uint32_t eligible;
   uint32_t hits;
   uint32_t misses;
   uint32_t tilted;
   uint32_t ghosts;
   uint32_t targetWidth;
   uint32_t targetHeight;
   BOOL gated;
   float lightScale;
   float gpuMilliseconds;
} PSRayReflectionReport;

// Null when the device cannot trace rays or the kernels do not build. `library` is the shader
// library the SSR pipelines came from.
PSRayReflections *ps_ray_reflections_create(id<MTLDevice> device, id<MTLLibrary> library);
void ps_ray_reflections_destroy(PSRayReflections *reflections);

// Drops the structures and targets, for a device change or when the feature is turned off.
void ps_ray_reflections_reset(PSRayReflections *reflections);

// True once the feature has switched itself off for this run.
BOOL ps_ray_reflections_failed(const PSRayReflections *reflections);

// True once when the traced world contradicted the game's depth for long enough that the parts
// remembered from earlier frames should be forgotten, as after a level change.
BOOL ps_ray_reflections_take_memory_flush(PSRayReflections *reflections);

// Encodes the structures the frame needs and the trace on the command buffer. `pack` holds the
// scene color in rgb, `depth` the view depth, and `meta` the march's metadata, all at the SSR
// chain's size. The output is not produced when there is nothing to trace.
PSRayReflectionOutput ps_ray_reflections_encode(PSRayReflections *reflections,
                                                id<MTLCommandBuffer> command_buffer,
                                                const PSRayFrame &frame, uint64_t frame_number,
                                                id<MTLTexture> pack, id<MTLTexture> depth,
                                                id<MTLTexture> meta, const PSParams &params);

// False before the first trace completes.
BOOL ps_ray_reflections_last_report(PSRayReflections *reflections, PSRayReflectionReport *report);
