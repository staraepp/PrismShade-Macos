#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Swizzles -[CAMetalLayer nextDrawable]. From there the hooking layer discovers
// the AGX command-buffer class, installs the present and renderCommandEncoder
// hooks, and installs the CAMetalDrawable present hooks. Call once from
// ps_runtime_start. Returns nonzero on success.
int ps_hooking_install_layer_hook(void);

// Source-level frame-pacing controls. The compiled default is hands-off. When
// explicitly forced, OFF selects a 300 FPS target and disables both scheduler
// caps; ON restores target 0 and both caps. Changes apply to the active layer
// and layers created later. Scheduler controls return zero when the build does
// not match the clamp.
int ps_hooking_set_vsync_enabled(int enabled);
int ps_hooking_toggle_vsync(void);
int ps_hooking_vsync_enabled(void);
int ps_hooking_set_scheduler_target_fps(int fps);
int ps_hooking_scheduler_target_fps(void);
int ps_hooking_set_scheduler_cap_enabled(int enabled);
int ps_hooking_scheduler_cap_enabled(void);
int ps_hooking_scheduler_controls_available(void);

// Per-frame workload the hooking layer actually observed. Encoder and grade
// counts are latched at each present, so they describe one complete frame; the
// scene fields describe the last pass that matched the scene signature.
typedef struct {
   unsigned long long render_encoders;
   unsigned long long grade_passes;
   unsigned long long grade_total;
   unsigned long scene_width;
   unsigned long scene_height;
   unsigned long scene_samples;
   int scene_has_depth;
} PSHookingFrameStats;

void ps_hooking_frame_stats(PSHookingFrameStats *stats);

// Roblox's own MTLCommandQueue, captured from the first render encoder it
// creates. Overlay work must be submitted here rather than on a private queue:
// same-queue submissions execute in order with automatic hazard tracking, so
// they need no cross-queue synchronisation. Returns NULL until first capture.
void *ps_hooking_render_queue(void);

// Marks a command buffer as PrismShade-owned so the render-encoder hook does
// not mistake its full-size BGRA pass for Roblox's composite boundary.
void ps_hooking_mark_overlay_command_buffer(void *command_buffer_ref);

#ifdef __cplusplus
}
#endif
