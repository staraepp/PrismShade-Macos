#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Records which meshes the game draws, so a ray tracer knows what it could build
// acceleration structures from: per render pass, the draw and triangle counts, the
// buffers and their storage, the vertex layouts of the pipelines and a sample of the
// bytes each draw binds. Nothing it records feeds the renderer. Inert, and no method
// is swizzled, unless PS_GEOMETRY_CAPTURE=1, which the launcher sets from its ray
// traced reflections switch, or a request below. PS_GEOMETRY_CAPTURE=0 keeps it off
// whatever asks for it.
bool ps_geometry_capture_enabled(void);

// The choice ps_geometry_capture_enabled makes once: PS_GEOMETRY_CAPTURE's value when it is set,
// otherwise whether something requested the capture.
bool ps_geometry_capture_decide(const char *environment_value, bool requested);

// Turns the capture on for this launch as PS_GEOMETRY_CAPTURE=1 does, for a setting or a game that
// needs the game's camera. Only a call before the first ps_geometry_capture_enabled counts.
void ps_geometry_capture_request(void);

// Hooks the pipeline creation calls on the device class. It has to run before the
// game builds its pipelines, because a pipeline made earlier cannot be described
// afterwards, so it is called from the dylib constructor.
void ps_geometry_capture_install_device_hooks(void);

// Hooks the draw and binding calls on the game's concrete encoder class, once.
void ps_geometry_capture_install(id render_encoder);

// Called for every render encoder the game or the effect chain creates, right after
// it exists, with the descriptor it was made from. scene_pass says the encoder renders the
// game's scene, whose draws the ray traced reflections collect (PSGeometryScene.h).
void ps_geometry_capture_begin_encoder(id render_encoder, MTLRenderPassDescriptor *descriptor,
                                       bool scene_pass);

// Brackets work PrismShade itself does on a thread, so the encoders it creates inside
// are not recorded as the game's. The game's own calls never run inside a bracket, and a
// thread that only ever does PrismShade's work enters one and never leaves.
void ps_geometry_capture_enter_own_work(void);
void ps_geometry_capture_leave_own_work(void);

// Called once per frame from the layer's nextDrawable hook.
void ps_geometry_capture_frame(void);

#ifdef __cplusplus
}
#endif

#ifdef __cplusplus
// Enters a bracket for as long as it lives.
struct PSGeometryOwnWork {
   PSGeometryOwnWork() {
      ps_geometry_capture_enter_own_work();
   }

   ~PSGeometryOwnWork() {
      ps_geometry_capture_leave_own_work();
   }

   PSGeometryOwnWork(const PSGeometryOwnWork &) = delete;
   PSGeometryOwnWork &operator=(const PSGeometryOwnWork &) = delete;
};
#endif
