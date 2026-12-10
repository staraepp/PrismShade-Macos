#pragma once

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
   int capture;
   int slot;
   int drop;
} PSFrameGenPlan;

// What the stage borrows from whoever hooks the game's layer. Both calls are the layer's and the
// command buffer's own, unhooked, so a frame of the stage's never goes through the stages again.
// next_drawable returns a retained drawable, or NULL. queue_present puts the drawable's present
// into the command buffer, for the display to show at the first refresh at or after the given time,
// in the clock of CACurrentMediaTime.
typedef struct {
   void *(*next_drawable)(void *layer);
   void (*queue_present)(void *command_buffer, void *drawable, double time);
} PSFrameGenHost;

// The menu's Frame generation switch turns the stage on and off, also while it is showing.
// PS_FRAMEGEN_DISPLAY_HZ=<n> replaces the refresh rate read from the main display.
void ps_framegen_set_wanted(int wanted);
int ps_framegen_enabled(void);

void ps_framegen_set_host(PSFrameGenHost host);

// Pictures the stage has put on the display per second, measured over about half a second and
// zero while it is not presenting. For one reader that asks once a frame, such as the overlay's
// readout.
double ps_framegen_shown_per_second(void);

// Called once for each present the game makes, with the texture of the drawable it is presenting,
// the game's layer and the game's command queue. It counts the gap since the last present and
// decides whether the game is slow enough to fill. While it is, the plan says to capture the frame
// into the slot it names, and from the moment two captured frames can be told apart the stage
// shows the game on a layer of its own at the display's rate and the plan says to drop: the game's
// frame is not presented, because the stage shows it later, between its neighbours.
//
// Nothing is captured while frame generation is not running. When it stops, the stage's layer is
// taken away before this returns, so the game's next present is the only thing on screen.
PSFrameGenPlan ps_framegen_begin(void *real_texture_ref, void *layer_ref, void *queue_ref);

// What the frame the next ps_framegen_encode_frame captures was drawn with, for whoever knows it:
// the scene depth texture its effects read, which is one texture every frame overwrites, with the
// number of depth copies made so far so that a frame whose chain did not run is told from one that
// did, and the frame's camera as sixteen floats, position and horizontal focal length, right axis
// and vertical focal length, up axis and near plane, forward axis and a flag. Either may be NULL.
void ps_framegen_note_scene(void *depth_texture_ref, unsigned long long depth_copies,
                            const float *camera);

// The stage's compute kernels as Metal source, for a test that runs them on their own.
const char *ps_framegen_shader_source(void);

// The three numbers the warp kernel takes as its look, buffer 1, for each look the stage can wear
// (normal, sharp, nearest, in that order, as the marker files choose between them): half the width
// of the stretch of the way over which the two frames share the picture, and the range of difference
// between them over which a vector stops being trusted. Returns zero past the last look.
int ps_framegen_warp_look(int index, float *band, float *trust_low, float *trust_high);

// Copies the frame into its slot and builds what the stage needs to place it between its
// neighbours: three smaller pictures and the motion since the previous capture. The slot is
// handed to the presenter when the command buffer has run. The caller keeps the drawable alive
// until then, so nothing draws over it first.
void ps_framegen_encode_frame(void *command_buffer_ref, void *real_texture_ref, int slot);

#ifdef __cplusplus
}
#endif
