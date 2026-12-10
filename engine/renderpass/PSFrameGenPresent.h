#pragma once

#import <Metal/Metal.h>

#include <string>

#include "PSFrameCamera.h"
#include "PSFrameGenStatus.h"

// Frame generation at present time, behind its switch: for each game frame, the frame halfway
// between it and the one before is shown first, then the game's own, each held on screen for
// whole refreshes so the pair fits in one game frame. The present hooks own the drawables;
// this owns the generator, its pacing, why it is not generating, and its diagnostics.

struct PSFrameGenPresentFrame {
   // The image about to be presented, effects included and PrismShade's overlay not yet drawn.
   id<MTLTexture> color = nil;

   // The frame's depth copied at the composite, or nil.
   id<MTLTexture> depth = nil;

   // The camera kept with that depth.
   PSFrameCamera camera = {};

   double seconds = 0.0;

   // The refresh rate of the screen the frame goes to, or 0 when it is not known, and the main
   // display's is used.
   double refresh_hz = 0.0;

   // Set when the caller must not show a generated image this frame, such as while the menu is
   // open; the history starts again afterwards.
   const char *pause_reason = nullptr;
};

// The pause reason for while PrismShade's menu is open, which the status reads specially.
inline constexpr const char *kPSFrameGenPauseMenuOpen = "the menu is open";

// True while the switch is on, so the composite keeps a depth copy and the camera with it.
bool ps_frame_gen_present_wanted(void);

struct PSFrameGenPresentPlan {
   // The image to show before the frame, or nil.
   id<MTLTexture> generated = nil;

   // How long each image stays on screen at least.
   double hold_seconds = 0.0;
};

// Called for every present. Encodes into command_buffer, which the caller commits whatever this
// returns. With the switch off, a nil command buffer and color only let the scene's camera go.
PSFrameGenPresentPlan ps_frame_gen_present_encode(id<MTLCommandBuffer> command_buffer,
                                                  const PSFrameGenPresentFrame &frame);

// When a drawable of a generated pair reached the screen, from its presented handler; 0 when it
// was dropped.
void ps_frame_gen_present_on_screen(bool generated, double presented_seconds);

// What became of the image the last encode returned: nullptr when it was presented, or why not.
void ps_frame_gen_present_shown(const char *problem);
