#pragma once

#include <cstddef>
#include <cstdint>
#include <deque>
#include <string>

// Hard limits on the GPU work effects may cause (ADR 0019). A Mac whose GPU is
// kept busy by long frames, or whose driver is asked to make frame resources
// over and over, can stop drawing the screen; macOS then panics once the
// window server has not answered for two minutes. Each limit turns effects off
// with a notice rather than let that happen.

// Frames carrying effects that average longer than this on the GPU over the
// window below pause the effects until their settings change. The time is the
// whole command buffer's, which also holds the game's own work.
inline constexpr double kPSFXLoadLimitMs = 100.0;
inline constexpr double kPSFXLoadWindowSeconds = 2.0;

// Each new frame size gets its own command queue and full-size textures.
inline constexpr size_t kPSFXFrameSizeBuildsPerWindow = 8;
inline constexpr double kPSFXFrameSizeBuildWindowSeconds = 60.0;

// Texture memory the effects of one frame size may hold: a quarter of the
// GPU's recommended working set and at most 2 GiB, so the two sizes kept
// together stay under half of it. 1 GiB when the device reports no working set.
uint64_t ps_fx_texture_budget(uint64_t recommended_working_set);

// Effects share the GPU with the game. A discrete GPU asked for more memory than it has pages
// resources over the bus and can stop answering the window server, so a request is refused when
// everything the device already holds plus the request would pass this share of its recommended
// working set (ADR 0024). The device's own figure includes the game's resources and ours.
inline constexpr uint64_t kPSFXGpuMemoryCeilingPercent = 90;

// A new frame size is only started when there is room for about this many full-size RGBA16F
// targets, which is what a few effects hold at once.
inline constexpr uint64_t kPSFXFrameSizeTargets = 4;

// True when `request` more bytes keep `allocated` plus `request` within the ceiling. A device
// that reports no working set (0) is not limited here.
bool ps_fx_gpu_has_headroom(uint64_t allocated, uint64_t request, uint64_t recommended_working_set);

// The room a new frame size of this many pixels needs before effects start for it.
uint64_t ps_fx_frame_size_request(uint32_t width, uint32_t height);

// Metal's MTLCommandBufferErrorAccessRevoked: the process lost the GPU, which is not a
// shader's doing. Checked against the SDK's value where Metal is available.
inline constexpr long kPSFXGpuErrorAccessRevoked = 4;

// Whether a failed command buffer with this Metal error code and description may be an
// effect's fault. A GPU reset another process caused discards every command buffer in
// flight as an "innocent victim", and a revoked GPU is the system's decision; blaming the
// effect changed last for those would turn effects off for nothing.
bool ps_fx_gpu_error_blames_effects(long code, const std::string &description);

// Follows how long frames with effects take on the GPU.
class PSFXLoadWatch {
public:
   explicit PSFXLoadWatch(double limit_ms = kPSFXLoadLimitMs, double window_seconds = kPSFXLoadWindowSeconds);

   // Adds a frame that finished at `seconds`, on any steady clock, after
   // `gpu_ms` on the GPU. True once frames have been seen for a whole window
   // and those of the last window average over the limit.
   bool over_limit_after(double seconds, double gpu_ms);

   // The average over the last window, for the notice.
   double average_ms() const;

   double limit_ms() const;

   // Forgets every frame, as after the effects' settings change.
   void clear();

private:
   struct Frame {
      double seconds = 0.0;
      double gpu_ms = 0.0;
   };

   double limit_ms_;
   double window_seconds_;
   std::deque<Frame> frames_;
   double sum_ms_ = 0.0;
   double first_seconds_ = 0.0;
   bool seen_any_ = false;
};

// Allows at most `count` events in any `window_seconds`.
class PSFXRateLimit {
public:
   PSFXRateLimit(size_t count, double window_seconds);

   // True, and counted, when fewer than `count` events were allowed in the
   // window before `seconds`. A refused event is not counted.
   bool allow(double seconds);

private:
   size_t count_;
   double window_seconds_;
   std::deque<double> allowed_;
};
