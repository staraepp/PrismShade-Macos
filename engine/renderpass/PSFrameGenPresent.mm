#include "PSFrameGenPresent.h"
#include "PSFrameGenStage.h"

#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

#include <mutex>

#include "PSDiagnostics.h"
#include "PSFXRuntime.h"
#include "PSFrameGen.h"
#include "PSFrameGenPacing.h"
#include "PSGeometryCapture.h"

namespace {

constexpr uint32_t kPresentsPerReport = 600;
constexpr uint32_t kPresentsPerRefreshRead = 120;

struct Window {
   uint32_t presents = 0;
   uint32_t generated = 0;
   uint32_t shown = 0;
   uint32_t paused = 0;
   uint32_t no_gain = 0;
   uint32_t no_depth = 0;
   uint32_t no_camera = 0;
   uint32_t camera_cut = 0;
   uint32_t too_far_apart = 0;
   uint32_t starting = 0;
   uint32_t not_shown = 0;
   uint32_t on_screen_generated = 0;
   uint32_t on_screen_frames = 0;
   uint32_t dropped = 0;
   double generated_after_frame = 0.0;
   uint32_t generated_after_frame_count = 0;
   double frame_after_generated = 0.0;
   uint32_t frame_after_generated_count = 0;
};

struct State {
   std::mutex mutex;
   PSFrameGen *frame_gen = nullptr;
   bool tried_create = false;
   std::string unavailable;
   PSFrameGenPacing pacing;
   double refresh_hz = 0.0;
   uint32_t presents_since_refresh_read = kPresentsPerRefreshRead;
   double last_shown_seconds = 0.0;
   // The rate last generated, kept while the menu pauses generation, which is whenever the
   // menu shows this status.
   std::string last_rate;
   std::string reason;
   double last_frame_on_screen = 0.0;
   double last_generated_on_screen = 0.0;
   Window window;
};

State &state() {
   static State *shared = new State();

   return *shared;
}

// The main display's refresh rate, or 0 when it does not say (some adaptive-sync displays).
double main_display_refresh_hz() {
   CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());

   if (mode == nullptr) {
      return 0.0;
   }

   double refresh_hz = CGDisplayModeGetRefreshRate(mode);

   CGDisplayModeRelease(mode);

   return refresh_hz;
}

const char *menu_reason(PSFrameGenVerdict verdict) {
   switch (verdict) {
      case PSFrameGenVerdict::no_depth: return "this frame has no depth";
      case PSFrameGenVerdict::no_camera: return "the camera is not known yet";
      case PSFrameGenVerdict::camera_cut: return "the camera cut to another view";
      case PSFrameGenVerdict::too_far_apart: return "the game stalled";
      case PSFrameGenVerdict::failed: return "the interpolator could not be prepared";
      case PSFrameGenVerdict::unsupported: return "frame generation is not available";
      case PSFrameGenVerdict::first_frame:
      case PSFrameGenVerdict::warming_up:
      case PSFrameGenVerdict::size_changed:
      case PSFrameGenVerdict::generated: return "starting";
   }

   return "starting";
}

void count(Window &window, PSFrameGenVerdict verdict) {
   switch (verdict) {
      case PSFrameGenVerdict::generated: window.generated += 1; break;
      case PSFrameGenVerdict::no_depth: window.no_depth += 1; break;
      case PSFrameGenVerdict::no_camera: window.no_camera += 1; break;
      case PSFrameGenVerdict::camera_cut: window.camera_cut += 1; break;
      case PSFrameGenVerdict::too_far_apart: window.too_far_apart += 1; break;
      case PSFrameGenVerdict::first_frame:
      case PSFrameGenVerdict::warming_up:
      case PSFrameGenVerdict::size_changed:
      case PSFrameGenVerdict::unsupported:
      case PSFrameGenVerdict::failed: window.starting += 1; break;
   }
}

void report_if_due_locked(State &shared) {
   Window &window = shared.window;

   window.presents += 1;

   if (window.presents < kPresentsPerReport) {
      return;
   }

   double hold_ms = ps_frame_gen_pacing_hold(shared.pacing.interval_seconds, shared.refresh_hz) * 1000.0;
   double generated_after_ms = window.generated_after_frame_count > 0
      ? window.generated_after_frame * 1000.0 / window.generated_after_frame_count : 0.0;
   double frame_after_ms = window.frame_after_generated_count > 0
      ? window.frame_after_generated * 1000.0 / window.frame_after_generated_count : 0.0;
   char line[560];

   snprintf(line, sizeof(line),
            "FRAMEGEN presents=%u generated=%u shown=%u notShown=%u paused=%u noGain=%u noDepth=%u "
            "noCamera=%u cut=%u stalled=%u starting=%u intervalMs=%.2f holdMs=%.2f refreshHz=%.1f "
            "onScreen generated=%u frames=%u dropped=%u generatedAfterFrameMs=%.2f frameAfterGeneratedMs=%.2f "
            "lastReason=\"%s\"",
            window.presents, window.generated, window.shown, window.not_shown, window.paused, window.no_gain,
            window.no_depth, window.no_camera, window.camera_cut, window.too_far_apart, window.starting,
            shared.pacing.interval_seconds * 1000.0, hold_ms, shared.refresh_hz, window.on_screen_generated,
            window.on_screen_frames, window.dropped, generated_after_ms, frame_after_ms, shared.reason.c_str());
   ps_diag_write("/tmp/prismshade_scene.txt", line);

   window = Window();
}

}  // namespace

// The switch now drives the stage in engine/framegen (PSFrameGenStage.mm); this MetalFX path
// stays built but no longer runs.
bool ps_frame_gen_present_wanted(void) {
   return false;
}

PSFrameGenPresentPlan ps_frame_gen_present_encode(id<MTLCommandBuffer> command_buffer,
                                                  const PSFrameGenPresentFrame &frame) {
   PSFrameGenPresentPlan plan;
   State &shared = state();
   std::lock_guard<std::mutex> lock(shared.mutex);
   bool switch_on = ps_fx_frame_generation();
   bool has_camera_source = ps_geometry_capture_enabled();

   if (!switch_on || !has_camera_source || frame.color == nil) {
      ps_frame_gen_reset(shared.frame_gen);
      shared.pacing = PSFrameGenPacing();

      return plan;
   }

   ps_frame_gen_pacing_note(shared.pacing, frame.seconds);

   if (frame.refresh_hz > 0.0) {
      shared.refresh_hz = frame.refresh_hz;
   } else if (++shared.presents_since_refresh_read >= kPresentsPerRefreshRead) {
      shared.presents_since_refresh_read = 0;
      shared.refresh_hz = main_display_refresh_hz();
   }

   if (!shared.tried_create) {
      shared.tried_create = true;
      shared.frame_gen = ps_frame_gen_create(frame.color.device, shared.unavailable);

      std::string line = shared.frame_gen != nullptr ? std::string("FRAMEGEN ready")
                                                     : "FRAMEGEN unavailable: " + shared.unavailable;
      ps_diag_write("/tmp/prismshade_scene.txt", line.c_str());
   }

   if (shared.frame_gen == nullptr) {
      return plan;
   }

   report_if_due_locked(shared);

   if (frame.pause_reason != nullptr) {
      ps_frame_gen_reset(shared.frame_gen);
      shared.reason = frame.pause_reason;
      shared.window.paused += 1;

      return plan;
   }

   double hold = ps_frame_gen_pacing_hold(shared.pacing.interval_seconds, shared.refresh_hz);

   if (hold <= 0.0) {
      bool pace_known = shared.pacing.interval_seconds > 0.0;

      ps_frame_gen_reset(shared.frame_gen);
      shared.reason = pace_known ? "Roblox already runs about as fast as the display" : "starting";
      shared.window.no_gain += 1;

      return plan;
   }

   PSFrameGenFrame generator_frame;

   generator_frame.color = frame.color;
   generator_frame.depth = frame.depth;
   generator_frame.camera = frame.camera;
   generator_frame.seconds = frame.seconds;

   id<MTLTexture> generated = nil;
   PSFrameGenVerdict verdict = ps_frame_gen_encode(shared.frame_gen, command_buffer, generator_frame, &generated);

   count(shared.window, verdict);

   if (generated == nil) {
      shared.reason = menu_reason(verdict);
   }

   plan.generated = generated;
   plan.hold_seconds = hold;

   return plan;
}

void ps_frame_gen_present_on_screen(bool generated, double presented_seconds) {
   State &shared = state();
   std::lock_guard<std::mutex> lock(shared.mutex);
   Window &window = shared.window;

   if (presented_seconds <= 0.0) {
      window.dropped += 1;

      return;
   }

   if (generated) {
      bool follows_frame = shared.last_frame_on_screen > 0.0 && presented_seconds > shared.last_frame_on_screen;

      window.on_screen_generated += 1;
      window.generated_after_frame += follows_frame ? presented_seconds - shared.last_frame_on_screen : 0.0;
      window.generated_after_frame_count += follows_frame ? 1 : 0;
      shared.last_generated_on_screen = presented_seconds;

      return;
   }

   bool follows_generated = shared.last_generated_on_screen > 0.0
      && presented_seconds > shared.last_generated_on_screen;

   window.on_screen_frames += 1;
   window.frame_after_generated += follows_generated ? presented_seconds - shared.last_generated_on_screen : 0.0;
   window.frame_after_generated_count += follows_generated ? 1 : 0;
   shared.last_frame_on_screen = presented_seconds;
}

void ps_frame_gen_present_shown(const char *problem) {
   State &shared = state();
   std::lock_guard<std::mutex> lock(shared.mutex);

   if (problem != nullptr) {
      shared.reason = problem;
      shared.window.not_shown += 1;

      return;
   }

   shared.last_shown_seconds = CACurrentMediaTime();
   shared.window.shown += 1;

   if (shared.pacing.interval_seconds > 0.0) {
      char rate[64];

      snprintf(rate, sizeof(rate), "about %d frames a second from %d",
               static_cast<int>(std::lround(2.0 / shared.pacing.interval_seconds)),
               static_cast<int>(std::lround(1.0 / shared.pacing.interval_seconds)));
      shared.last_rate = rate;
   }
}

std::string ps_frame_gen_present_status(void) {
   if (!ps_fx_frame_generation()) {
      return std::string();
   }

   double shown = ps_framegen_shown_per_second();

   if (shown > 0.5) {
      char line[96];
      snprintf(line, sizeof(line), "On, showing %d frames a second", static_cast<int>(std::lround(shown)));

      return line;
   }

   return "Ready: starts while the game runs below the display's rate";
}
