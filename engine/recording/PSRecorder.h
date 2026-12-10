#pragma once

#include <cstdint>
#include <string>

#include "PSClipFormat.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

// Records the presented frame and its depth into a clip folder for the launcher's
// editor (docs/RECORDING-AND-EDITOR-PLAN.md). Capture never waits for the GPU or the
// encoder: a frame that finds no free buffer is dropped and counted.

enum class PSRecorderPhase {
   idle,
   starting,  // the clip opens at the next presented frame
   recording,
   finishing,  // no more frames are taken; the files are being closed
};

struct PSRecordOptions {
   uint32_t max_height = 1080;  // 0 records the presented size
   uint32_t frame_rate_cap = 60;  // 0 records every presented frame
   bool audio = false;  // the launcher records the game's sound beside the clip
};

struct PSRecorderStatus {
   PSRecorderPhase phase = PSRecorderPhase::idle;
   double seconds = 0.0;  // so far, or once the clip closes, how long its movies play
   uint64_t frames = 0;
   uint64_t dropped = 0;
   uint32_t width = 0;
   uint32_t height = 0;
   uint64_t bytes = 0;  // both movies, measured every few seconds and when the clip closes
   std::string clip;  // the current or last clip folder
   std::string message;  // how the last recording ended, or why one could not start
   bool failed = false;  // the last recording ended on an error or never started
   bool audio = false;  // the clip asked the launcher for the game's sound
   PSClipAudio audio_report;  // the launcher's last word on it, read about once a second
};

bool ps_recorder_start(const PSRecordOptions &options);

// ~/Movies/PrismShade/Recordings, or PS_RECORD_DIR when set.
std::string ps_recorder_directory();

void ps_recorder_stop(const char *reason);
PSRecorderStatus ps_recorder_status();

// The phase alone, without the status's strings, so it can be asked on every present.
PSRecorderPhase ps_recorder_phase();

// True from ps_recorder_start until the recording stops taking frames. Live effects
// pause for that span, so the recording holds Roblox's own frame and any look can be
// applied to it later.
bool ps_recorder_capturing();

// With PS_RECORD_CONTROL=1 set at launch, "start", "start <max height>",
// "start <max height> <rate>", any of them ending in " audio" to ask for the game's
// sound, and "stop" written to /tmp/prismshade_record_request drive the recorder
// without the overlay.
void ps_recorder_poll_control();

#ifdef __OBJC__
struct PSRecorderFrame {
   id<MTLTexture> color = nil;  // the frame about to be presented
   id<MTLTexture> depth = nil;  // its R32Float depth copy, or nil without one
   float near_plane = 0.0f;  // the clip planes effects would get for this frame
   float far_plane = 0.0f;
};

// From the present path, before PrismShade's overlay draws. Encodes the frame's
// capture into command_buffer and returns true when it did; the caller commits the
// buffer and holds the present until the buffer is scheduled.
bool ps_recorder_encode(id<MTLCommandBuffer> command_buffer, const PSRecorderFrame &frame);
#endif
