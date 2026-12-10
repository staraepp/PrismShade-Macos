#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

#include "PSExportPlan.h"

// What an export of a clip renders and writes, worked out before anything is decoded:
// the frames shown at a constant rate, the warm-up, the encoded size and the effects'
// clock. Everything here runs on the CPU.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

std::string listed(const std::vector<uint32_t> &values) {
   std::string text;

   for (uint32_t value : values) {
      text += (text.empty() ? "" : ",") + std::to_string(value);
   }

   return text;
}

constexpr uint64_t kStart = 9000000000ull;

// A clip whose frames were presented at these times, in milliseconds after the first.
PSClip clip_with_times(const std::vector<double> &milliseconds, uint32_t frame_rate_cap = 30) {
   PSClip clip;
   clip.valid = true;
   clip.info.state = "complete";
   clip.info.width = 1920;
   clip.info.height = 1080;
   clip.info.frame_rate_cap = frame_rate_cap;
   clip.info.seed = 77;
   clip.info.created = "2026-09-29T23:59:59+02:00";
   clip.info.start_host_time_ns = kStart;

   for (size_t index = 0; index < milliseconds.size(); index++) {
      PSClipFrame frame;
      frame.index = uint32_t(index);
      frame.host_time_ns = kStart + uint64_t(std::llround(milliseconds[index] * 1.0e6));
      clip.frames.push_back(frame);
   }

   return clip;
}

std::vector<double> steady_times(size_t count, double fps) {
   std::vector<double> times;

   for (size_t index = 0; index < count; index++) {
      times.push_back(double(index) * 1000.0 / fps);
   }

   return times;
}

void test_same_rate_with_jitter() {
   PSClip clip = clip_with_times({0.0, 33.9, 66.1, 100.2, 132.8, 166.9});
   PSExportPlan plan = ps_export_plan(clip, PSExportRequest());

   expect(plan.valid, "a plan for a whole clip: " + plan.problem);
   expect(plan.fps == 30, "the recording's frame-rate cap is the default rate");
   expect(listed(plan.shown) == "0,1,2,3,4,5", "each frame once at the rate it was recorded at: " + listed(plan.shown));
   expect(plan.origin_ns == kStart, "time zero is the first frame's");
}

void test_gap_repeats_a_frame() {
   PSClip clip = clip_with_times({0.0, 33.3, 66.7, 166.7, 200.0});
   PSExportPlan plan = ps_export_plan(clip, PSExportRequest());

   expect(listed(plan.shown) == "0,1,2,2,2,3,4", "a frame shows through the gap after it: " + listed(plan.shown));
}

void test_other_rates() {
   PSClip thirty = clip_with_times(steady_times(6, 30.0));
   PSExportRequest faster;
   faster.fps = 60;
   PSExportPlan doubled = ps_export_plan(thirty, faster);
   expect(listed(doubled.shown) == "0,0,1,1,2,2,3,3,4,4,5,5",
          "at twice the rate each frame shows twice: " + listed(doubled.shown));

   PSClip sixty = clip_with_times(steady_times(8, 60.0), 60);
   PSExportRequest slower;
   slower.fps = 30;
   PSExportPlan halved = ps_export_plan(sixty, slower);
   expect(listed(halved.shown) == "0,2,4,6", "at half the rate every other frame shows: " + listed(halved.shown));

   PSClip every_frame = clip_with_times(steady_times(3, 60.0), 0);
   expect(ps_export_plan(every_frame, PSExportRequest()).fps == 60, "a recording of every frame exports at 60");

   PSExportRequest too_fast;
   too_fast.fps = kPSExportMaxFps + 1;
   expect(!ps_export_plan(thirty, too_fast).valid, "a rate past the limit is refused");
}

void test_range_and_warmup() {
   PSClip clip = clip_with_times(steady_times(120, 30.0));
   PSExportRequest request;
   request.first = 60;
   request.last = 89;
   PSExportPlan plan = ps_export_plan(clip, request);

   expect(plan.valid && plan.first == 60 && plan.last == 89, "a trimmed range: " + plan.problem);
   expect(plan.warmup_first == 30, "a second of warm-up before the first frame: " + std::to_string(plan.warmup_first));
   expect(plan.shown.size() == 30 && plan.shown.front() == 60 && plan.shown.back() == 89,
          "the trimmed range, once each: " + listed(plan.shown));
   expect(plan.origin_ns == clip.frames[60].host_time_ns, "time zero is the first frame of the range");

   request.first = 10;
   expect(ps_export_plan(clip, request).warmup_first == 0, "the warm-up stops at the recording's start");

   request.warmup_seconds = 0.0;
   expect(ps_export_plan(clip, request).warmup_first == 10, "no warm-up");

   PSExportRequest past_end;
   past_end.first = 100;
   past_end.last = 500;
   PSExportPlan clamped = ps_export_plan(clip, past_end);
   expect(clamped.valid && clamped.last == 119, "a last frame past the end is the recording's last");

   PSExportRequest backwards;
   backwards.first = 50;
   backwards.last = 40;
   PSExportPlan refused = ps_export_plan(clip, backwards);
   expect(!refused.valid && !refused.problem.empty(), "a first frame after the last is refused");

   PSClip empty = clip_with_times({});
   expect(!ps_export_plan(empty, PSExportRequest()).valid, "a clip without frames is refused");

   PSExportRequest single;
   single.first = 5;
   single.last = 5;
   expect(listed(ps_export_plan(clip, single).shown) == "5", "one frame exports as one frame");
}

void test_sizes() {
   PSClip clip = clip_with_times(steady_times(2, 30.0));
   PSExportPlan same = ps_export_plan(clip, PSExportRequest());
   expect(same.crop_width == 1920 && same.crop_height == 1080 && same.width == 1920 && same.height == 1080,
          "an even size is kept");

   clip.info.width = 1917;
   clip.info.height = 1079;
   PSExportPlan odd = ps_export_plan(clip, PSExportRequest());
   expect(odd.crop_width == 1916 && odd.crop_height == 1078 && odd.width == 1916 && odd.height == 1078,
          "an odd size loses its last column and row");

   clip.info.width = 1920;
   clip.info.height = 1080;
   PSExportRequest smaller;
   smaller.height = 720;
   PSExportPlan scaled = ps_export_plan(clip, smaller);
   expect(scaled.crop_width == 1920 && scaled.crop_height == 1080 && scaled.width == 1280 && scaled.height == 720,
          "scaled to 720 rows with the shape kept");

   smaller.height = 2160;
   PSExportPlan never_up = ps_export_plan(clip, smaller);
   expect(never_up.width == 1920 && never_up.height == 1080, "never scaled up");

   smaller.height = 481;
   PSExportPlan rounded = ps_export_plan(clip, smaller);
   expect(rounded.height == 480 && rounded.width == 854, "scaled sizes are even: " + std::to_string(rounded.width) +
                                                             "x" + std::to_string(rounded.height));
}

void test_frame_clock() {
   PSClip clip = clip_with_times({0.0, 16.0, 50.0, 1500.0});
   PSFXFrameClock first = ps_export_frame_clock(clip, 0);
   PSFXFrameClock third = ps_export_frame_clock(clip, 2);
   PSFXFrameClock last = ps_export_frame_clock(clip, 3);

   expect(first.frame_number == 0 && third.frame_number == 2, "frames are numbered as recorded");
   expect(std::fabs(third.frame_time_ms - 34.0) < 1.0e-9, "the frame time is the time since the frame before");
   expect(std::fabs(first.frame_time_ms - 16.0) < 1.0e-9, "the first frame takes the next frame's interval");
   expect(third.timer_ms == 50 && last.timer_ms == 1500, "the timer counts from the recording's first frame");
   expect(first.date[0] == 2026 && first.date[1] == 9 && first.date[2] == 29 && first.date[3] == 86399,
          "the date and time the recording started");
   expect(last.date[0] == 2026 && last.date[1] == 9 && last.date[2] == 30 && last.date[3] == 0,
          "a frame past midnight has the next day's date");
   expect(first.seed == 77 && last.seed == 77, "the clip's seed");

   clip.info.start_host_time_ns = 0;
   expect(ps_export_frame_clock(clip, 3).timer_ms == 1500, "an interrupted clip counts from its first frame");

   clip.info.created = "yesterday";
   PSFXFrameClock undated = ps_export_frame_clock(clip, 1);
   expect(undated.date[0] == 0 && undated.date[3] == 0, "an unreadable start leaves the date empty");

   PSClip single = clip_with_times({0.0});
   expect(std::fabs(ps_export_frame_clock(single, 0).frame_time_ms - 1000.0 / 30.0) < 1.0e-9,
          "a lone frame takes the frame-rate cap's interval");
}

// Frames are recorded in order, so their times never go back; a clip whose times
// do is corrupt. Before, the planner subtracted the times unsigned and reserved an
// output frame for every period of the wrapped difference.
void test_corrupt_times() {
   PSClip backwards = clip_with_times({20.0, 0.0, 1000.0});
   PSExportPlan refused = ps_export_plan(backwards, PSExportRequest());
   expect(!refused.valid && refused.problem.find("back") != std::string::npos,
          "a clip whose frame times go back is refused: " + refused.problem);

   PSExportRequest later;
   later.first = 2;
   PSExportPlan later_refused = ps_export_plan(backwards, later);
   expect(!later_refused.valid, "it is refused when the range starts after the times go back");

   PSClip day_long = clip_with_times({0.0, 25.0 * 3600.0 * 1000.0});
   PSExportPlan too_long = ps_export_plan(day_long, PSExportRequest());
   expect(!too_long.valid && too_long.problem.find("24 hours") != std::string::npos,
          "an export lasting more than 24 hours is refused: " + too_long.problem);

   PSClip hours_apart = clip_with_times({0.0, 2.0 * 3600.0 * 1000.0});
   PSExportPlan held = ps_export_plan(hours_apart, PSExportRequest());
   expect(held.valid && held.shown.size() == 432000,
          "two frames two hours apart each show for two hours: " + std::to_string(held.shown.size()));
}

void test_bit_rate() {
   expect(ps_export_bit_rate(1920, 1080, 60, false) == 18662400, "H.264 at 1080p60");
   expect(ps_export_bit_rate(1920, 1080, 60, true) == 12441600, "HEVC at 1080p60");
}

}  // namespace

int main() {
   test_same_rate_with_jitter();
   test_gap_repeats_a_frame();
   test_other_rates();
   test_range_and_warmup();
   test_sizes();
   test_frame_clock();
   test_corrupt_times();
   test_bit_rate();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d export plan test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("Export plan unit tests passed\n");

   return 0;
}
