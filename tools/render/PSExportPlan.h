#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "PSClipFormat.h"
#include "PSFXUniforms.h"

// What an export renders and writes, worked out from the clip before anything is
// decoded. Every recorded frame from the warm-up's start to the last one renders once,
// in order, so effects that keep history see the recording as it played.
//
// The export has a constant frame rate. Output frame n shows the last recorded frame
// from before n / fps seconds past the first frame plus half the shorter frame interval,
// the recording's (its median) or the output's. That keeps the boundaries between frames
// rather than on them, so jitter in when frames were presented does not decide which
// one shows: each frame shows once at the rate it was recorded at, twice at double
// that, a frame repeats through a gap, and frames that came faster than the rate are
// passed over. The last frame lasts one median interval.

struct PSExportRequest {
   uint32_t first = 0;  // recorded frames, both included
   uint32_t last = UINT32_MAX;
   uint32_t fps = 0;  // 0 takes the recording's frame-rate cap, or 60 without one
   double warmup_seconds = 1.0;  // rendered before the first frame and not written
   uint32_t height = 0;  // rows to scale down to; 0 keeps the recorded size
};

inline constexpr uint32_t kPSExportMaxFps = 240;
inline constexpr double kPSExportMaxSeconds = 24.0 * 60.0 * 60.0;

struct PSExportPlan {
   bool valid = false;
   std::string problem;
   uint32_t first = 0;
   uint32_t last = 0;
   uint32_t warmup_first = 0;  // the first recorded frame rendered
   uint32_t fps = 0;
   uint64_t origin_ns = 0;  // host time at the output's time zero: the first frame's
   std::vector<uint32_t> shown;  // for each output frame, the recorded frame it shows
   uint32_t crop_width = 0;  // the part of the recorded frame encoded, from the top left,
   uint32_t crop_height = 0;  // even-sized as the encoders need
   uint32_t width = 0;  // the encoded size: the crop, or smaller when scaled down
   uint32_t height = 0;
};

PSExportPlan ps_export_plan(const PSClip &clip, const PSExportRequest &request);

// The effects' clock for recorded frame `index` (ps_fx_set_frame_clock): its number,
// the time since the frame recorded before it, the time since the recording's first
// frame, the local date and time it was recorded, and the clip's seed.
PSFXFrameClock ps_export_frame_clock(const PSClip &clip, size_t index);

// A bit rate for the encoded size and rate: 0.15 bits a pixel for H.264 and 0.1 for
// HEVC, the rates streamed game footage is usually uploaded at.
uint32_t ps_export_bit_rate(uint32_t width, uint32_t height, uint32_t fps, bool hevc);
