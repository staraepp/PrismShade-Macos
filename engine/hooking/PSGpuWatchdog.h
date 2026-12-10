#pragma once

#import <Metal/Metal.h>

// Ends the game when the GPU stops answering. A game whose GPU work never completes leaves
// WindowServer waiting on the same GPU until macOS gives up on it, so the game goes first.
// Roblox keeps its behaviour unless PS_GPU_WATCHDOG=1; PS_GPU_WATCHDOG=0 turns it off.
void ps_gpu_watchdog_start(id<MTLDevice> device);
