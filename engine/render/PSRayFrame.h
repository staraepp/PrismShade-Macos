#pragma once

#import <Metal/Metal.h>

#include <stdint.h>
#include <vector>

#include "PSFrameCamera.h"

// What the ray traced reflections consume for one frame: the meshes the frame drew, one
// instance per draw with its object-to-world transform, and the camera. Nothing here names
// the game; the bridge fills it and the render core reads it.

struct PSRayMesh {
   id<MTLBuffer> positions;
   id<MTLBuffer> indices;
   uint32_t positionOffset;
   int32_t baseVertex;
   uint32_t indexOffset;
   uint32_t indexCount;
   bool indexIs32Bit;
};

struct PSRayInstance {
   uint32_t mesh;
   float objectToWorld[12];
   float albedo[3];
   // Identity that stays the same while the same object is drawn, so the render core can
   // remember which instances to set aside from one frame to the next.
   uint64_t key;
};

struct PSRayFrameStats {
   uint32_t draws;
   uint32_t accepted;
   uint32_t rejectedPipeline;
   uint32_t rejectedInstanced;
   uint32_t rejectedPrimitive;
   uint32_t rejectedConstants;
   uint32_t rejectedCamera;
   uint32_t rejectedUnreadable;
   uint32_t rejectedOverCapacity;
   uint32_t pipelineClassCounts[6];
   uint32_t partDraws;
   uint32_t partsDrawn;
   uint32_t partsRetained;
   uint32_t partsTranslucent;
   uint32_t partsInvalid;
   uint32_t partsKnown;
   uint32_t meshesKnown;
   uint32_t partsPlaced;
};

struct PSRayFrame {
   PSFrameCamera camera;
   std::vector<PSRayMesh> meshes;
   std::vector<PSRayInstance> instances;
   PSRayFrameStats stats;
};
