#pragma once

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

// Where frame generation shows its images: a Metal layer in a borderless window of PrismShade's
// own, a child of the game's window laid exactly over the game's layer. It ignores the mouse and
// never takes the keyboard, so every input still reaches the game, and as a child window it moves
// with the game's.
//
// Two images per game frame need drawables the game's layer does not have spare: the game holds
// two of its three while one frame is presented and the next drawn. A layer added inside the
// game's window was composited, but every drawable presented to it was dropped in Roblox, so the
// images go through a window of PrismShade's own instead. While frame generation runs, the window
// shows the generated image and a copy of the game's frame; hidden, it shows the game's again.
//
// The window's drawables come back only as the display moves on, so waiting for one on the
// game's present thread held the game up by up to a refresh. The present thread copies the two
// images into a slot of a few textures of PrismShade's own instead, and a presenter queue of its
// own waits for the drawables, copies the slot in and presents. When every slot is still in use
// the frame's pair is skipped rather than waited for.
//
// Windows and layers are changed on the main thread, so a change asked for from the present thread
// takes effect a frame or two later.

// One game frame's images on their way to the window.
struct PSFrameGenLayerSlot {
   id<MTLTexture> generated = nil;
   id<MTLTexture> frame = nil;
   int index = -1;
};

// The nextDrawable and presentAfterMinimumDuration: implementations from before PrismShade's
// hooks, so the window's drawables never pass through the hooks meant for the game's.
void ps_frame_gen_layer_set_originals(IMP next_drawable, IMP present_after);

// True when the window lies over game_layer with its drawable size and pixel format. Otherwise it
// asks the main thread to set it up and returns false.
bool ps_frame_gen_layer_ready(CAMetalLayer *game_layer);

// A free slot with textures like `like`, or false when every slot is still on its way.
bool ps_frame_gen_layer_take_slot(id<MTLTexture> like, PSFrameGenLayerSlot *slot);

// Hands a filled slot to the presenter. Work that fills it must already be committed to `queue`;
// the presenter's copies are committed to the same queue, after it. Shows the generated image,
// when there is one, then the frame, each held for at least hold_seconds.
void ps_frame_gen_layer_submit(const PSFrameGenLayerSlot &slot, id<MTLCommandQueue> queue, bool has_generated,
                               double hold_seconds);

// Gives back a slot that was taken but will not be submitted.
void ps_frame_gen_layer_give_back(const PSFrameGenLayerSlot &slot);

// Hides the window, uncovering the game's.
void ps_frame_gen_layer_hide(void);
