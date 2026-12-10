#pragma once

#import <Metal/Metal.h>

#include <stdint.h>
#include <vector>

#include "PSRayFrame.h"

// The render core's ray traced scene: a cache of bottom-level acceleration structures, one
// per mesh the bridge hands over, and a top-level structure rebuilt every frame in view
// space. View space is where the screen-space effects reconstruct positions, so a ray cast
// from a pixel needs no further transform, and positions stay small near the camera whatever
// the world's coordinates are.

// The record the trace shader reads for each instance. The Metal mirror in PSRayTrace.metal
// must stay field-for-field identical.
typedef struct {
   uint64_t positions;
   uint64_t indices;
   int32_t baseVertex;
   uint32_t flags;
   uint32_t reserved0;
   uint32_t reserved1;
   float albedo[4];
   float viewTransform[12];
} PSRayInstanceInfo;

static_assert(sizeof(PSRayInstanceInfo) == 96, "the trace shader's instance record is 96 bytes");

enum {
   PSRayInstanceFlagIndices32Bit = 1u << 0,
   // A part the game's own depth shows is not drawn, which a ray passes through.
   PSRayInstanceFlagGhost = 1u << 1,
};

typedef struct {
   uint32_t instances;
   uint32_t instancesSkipped;
   uint32_t blasTotal;
   uint32_t blasBuilt;
   uint32_t blasDeferred;
   uint32_t blasRejected;
   uint32_t blasEvicted;
   uint64_t blasBytes;
   uint64_t trianglesBuilt;
} PSRayStats;

typedef struct {
   bool ready;
   // True when the only thing missing is a free slot for the top-level structure, which is a
   // reason to reuse the last frame's result instead of dropping the reflections.
   bool slotsBusy;
   id<MTLAccelerationStructure> tlas;
   id<MTLBuffer> instanceInfo;
   NSArray<id<MTLAccelerationStructure>> *blas;
   NSArray<id<MTLBuffer>> *buffers;
   PSRayStats stats;
   // The identity of each instance in the top-level structure, in order, so feedback from the
   // GPU about instance number n can be turned back into the object it was.
   std::vector<uint64_t> keys;
} PSRayEncodeResult;

typedef struct PSRayScene PSRayScene;

// Null when the device cannot trace rays.
PSRayScene *ps_ray_scene_create(id<MTLDevice> device);
void ps_ray_scene_destroy(PSRayScene *scene);

// Drops every structure, for a device change or when the feature is turned off.
void ps_ray_scene_reset(PSRayScene *scene);

// Instances whose key is set aside are flagged in the instance records of the frames that follow,
// so the trace can pass through them. Safe to call from any thread. True when this changed
// whether the instance is set aside.
bool ps_ray_scene_set_ghost(PSRayScene *scene, uint64_t key, bool ghost);
void ps_ray_scene_clear_ghosts(PSRayScene *scene);
uint32_t ps_ray_scene_ghost_count(PSRayScene *scene);

// Builds what the frame needs that is not built yet, within the per-frame budget, and the
// frame's top-level structure, all encoded on the command buffer. The result is not ready
// when there is nothing to trace or no free slot for the structure. frame_number only has
// to rise from one call to the next.
PSRayEncodeResult ps_ray_scene_encode(PSRayScene *scene, id<MTLCommandBuffer> command_buffer,
                                      const PSRayFrame &frame, uint64_t frame_number);
