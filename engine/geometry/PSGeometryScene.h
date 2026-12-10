#pragma once

#import <Metal/Metal.h>

#include <stdbool.h>
#include <stdint.h>

#include "PSFrameCamera.h"

struct PSRayFrame;

// The bridge side of ray traced reflections (ADR 0029): turns the game's scene-pass draw
// calls into a generic PSRayFrame. Roblox-specific knowledge lives here and stops at the
// frame it produces: which vertex layouts are plain meshes or instanced parts, which constant
// slots hold the view-projection matrix, the object transform, the material color and the
// instance table, and how long a part the camera no longer sees stays in the traced world.
//
// It rides on the encoder hooks of PSGeometryCapture, so it exists only when
// PS_GEOMETRY_CAPTURE=1, and records only while the renderer says it wants a frame.

typedef enum {
   PSScenePipelineOther = 0,
   PSScenePipelineMesh = 1,
   PSScenePipelineInstanced = 2,
   PSScenePipelineExtraStream = 3,
   PSScenePipelineInterleaved = 4,
   PSScenePipelineParts = 5,
} PSScenePipelineClass;

enum {
   PSScenePipelineClassCount = 6,
};

// Names the class of a pipeline from its vertex descriptor, before the pipeline exists.
uint32_t ps_geometry_scene_classify(MTLRenderPipelineDescriptor *descriptor);
void ps_geometry_scene_note_pipeline(id pipeline, uint32_t classification);
const char *ps_geometry_scene_class_name(uint32_t pipeline_class);

// The renderer asks for frames each time it grades one and stops asking when ray traced
// reflections are off, which also drops what was collected.
void ps_geometry_scene_set_wanted(bool wanted);

// Hook entry points. All of them return at once for encoders that are not the game's scene.
// A pass that loads what an earlier one drew and has its size continues that frame's geometry;
// any other pass starts a new set, and the take picks the set that matches the depth buffer.
void ps_geometry_scene_begin_encoder(bool scene_pass, uint32_t width, uint32_t height,
                                     bool continues_previous_pass);
void ps_geometry_scene_set_pipeline(id pipeline);
void ps_geometry_scene_bind_buffer(NSUInteger index, id<MTLBuffer> buffer, NSUInteger offset);
void ps_geometry_scene_bind_offset(NSUInteger index, NSUInteger offset);
void ps_geometry_scene_bind_bytes(NSUInteger index, const void *bytes, NSUInteger length);
void ps_geometry_scene_draw_indexed(NSUInteger primitive, NSUInteger count, NSUInteger index_type,
                                    id<MTLBuffer> index_buffer, NSUInteger index_offset,
                                    NSUInteger instances, NSInteger base_vertex,
                                    NSUInteger base_instance);

// Hands over everything collected since the last call and starts a new frame, preferring the
// pass whose size matches the depth buffer (zero sizes take the fullest pass). Parts the game
// drew in earlier frames and the camera no longer sees are placed again from the game's
// instance table. True when the frame has a valid camera and at least one instance.
bool ps_geometry_scene_take(PSRayFrame *frame, uint32_t depth_width, uint32_t depth_height);

// Who asks for the camera alone. Each turns only its own request on and off, so one stopping
// never takes the camera from another.
enum class PSCameraRequester : uint32_t {
   // The effects, while one follows the camera (ADR 0055) or the Depth page shows it.
   effects = 1u << 0,
   // The present path, for frame generation (ADR 0062) and Steady effects (ADR 0064).
   present = 1u << 1,
};

// Asking for the camera alone needs no geometry: the first mesh or parts draw of each scene
// encoder is read for its camera, and the rest of the encoder's draws cost one flag test. When
// the last requester stops, the camera is forgotten.
void ps_geometry_scene_set_camera_wanted(PSCameraRequester requester, bool wanted);

// The camera the scene's draws last agreed on, when it was read no longer than `max_age_milliseconds`
// ago. False, leaving `camera` alone, when none was read, it is older, or the scene pass is not drawing.
bool ps_geometry_scene_latest_camera(PSFrameCamera *camera, uint32_t max_age_milliseconds);

// Forgets every part remembered from earlier frames, for a level change.
void ps_geometry_scene_forget_parts(void);
