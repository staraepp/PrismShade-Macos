#include "PSExportPlan.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>

namespace {

constexpr uint32_t kDefaultFps = 60;
constexpr double kNanoseconds = 1.0e9;

double interval_ns(uint32_t fps) {
   return kNanoseconds / double(fps);
}

// The median time between frames in [first, last], or 0 for a single frame.
double median_interval_ns(const std::vector<PSClipFrame> &frames, uint32_t first, uint32_t last) {
   std::vector<uint64_t> intervals;

   for (uint32_t index = first + 1; index <= last; index++) {
      intervals.push_back(frames[index].host_time_ns - frames[index - 1].host_time_ns);
   }

   if (intervals.empty()) {
      return 0.0;
   }

   auto middle = intervals.begin() + std::ptrdiff_t(intervals.size() / 2);
   std::nth_element(intervals.begin(), middle, intervals.end());

   return double(*middle);
}

uint32_t even(uint32_t value) {
   return value & ~1u;
}

}  // namespace

PSExportPlan ps_export_plan(const PSClip &clip, const PSExportRequest &request) {
   PSExportPlan plan;
   const std::vector<PSClipFrame> &frames = clip.frames;

   if (frames.empty()) {
      plan.problem = "the recording has no frames";

      return plan;
   }

   for (size_t index = 1; index < frames.size(); index++) {
      if (frames[index].host_time_ns < frames[index - 1].host_time_ns) {
         plan.problem = "the recording's frame times go back at frame " + std::to_string(index);

         return plan;
      }
   }

   plan.first = request.first;
   plan.last = std::min<uint32_t>(request.last, uint32_t(frames.size() - 1));

   if (plan.first > plan.last) {
      plan.problem = "the first frame, " + std::to_string(request.first) + ", comes after the last, " +
         std::to_string(plan.last);

      return plan;
   }

   uint32_t recorded_fps = clip.info.frame_rate_cap != 0 ? clip.info.frame_rate_cap : kDefaultFps;
   plan.fps = request.fps != 0 ? request.fps : recorded_fps;

   if (plan.fps > kPSExportMaxFps) {
      plan.problem = "the frame rate is over " + std::to_string(kPSExportMaxFps);

      return plan;
   }

   plan.crop_width = even(clip.info.width);
   plan.crop_height = even(clip.info.height);

   if (plan.crop_width == 0 || plan.crop_height == 0) {
      plan.problem = "the recording's frames are too small to encode";

      return plan;
   }

   uint32_t asked_height = even(request.height);
   bool scales_down = asked_height > 0 && asked_height < plan.crop_height;
   plan.height = scales_down ? asked_height : plan.crop_height;

   double scaled_width = double(plan.crop_width) * double(plan.height) / double(plan.crop_height);
   plan.width = scales_down ? std::max(2u, uint32_t(std::llround(scaled_width / 2.0)) * 2) : plan.crop_width;

   plan.origin_ns = frames[plan.first].host_time_ns;

   double warmup_ns = std::max(0.0, request.warmup_seconds) * kNanoseconds;
   plan.warmup_first = plan.first;

   while (plan.warmup_first > 0
          && double(plan.origin_ns - frames[plan.warmup_first - 1].host_time_ns) <= warmup_ns) {
      plan.warmup_first--;
   }

   double period = interval_ns(plan.fps);
   double median = median_interval_ns(frames, plan.first, plan.last);
   double recorded_interval = median > 0.0 ? median : period;
   double boundary = std::min(recorded_interval, period) / 2.0;
   double span = double(frames[plan.last].host_time_ns - plan.origin_ns);
   double output_length = std::max(1.0, std::round((span + recorded_interval) / period));

   if (output_length > kPSExportMaxSeconds * double(plan.fps)) {
      plan.problem = "the export would last more than 24 hours";

      return plan;
   }

   size_t output_frames = size_t(output_length);
   uint32_t shown = plan.first;

   plan.shown.reserve(output_frames);

   for (size_t output = 0; output < output_frames; output++) {
      double limit = double(output) * period + boundary;

      while (shown < plan.last && double(frames[shown + 1].host_time_ns - plan.origin_ns) < limit) {
         shown++;
      }

      plan.shown.push_back(shown);
   }

   plan.valid = true;

   return plan;
}

PSFXFrameClock ps_export_frame_clock(const PSClip &clip, size_t index) {
   const std::vector<PSClipFrame> &frames = clip.frames;
   PSFXFrameClock clock;
   clock.seed = clip.info.seed;

   if (index >= frames.size()) {
      return clock;
   }

   uint64_t start_ns = clip.info.start_host_time_ns != 0 && clip.info.start_host_time_ns <= frames[index].host_time_ns
      ? clip.info.start_host_time_ns
      : frames.front().host_time_ns;
   uint32_t recorded_fps = clip.info.frame_rate_cap != 0 ? clip.info.frame_rate_cap : kDefaultFps;

   clock.frame_number = frames[index].index;
   clock.timer_ms = (frames[index].host_time_ns - start_ns) / 1000000ull;

   if (index > 0) {
      clock.frame_time_ms = double(frames[index].host_time_ns - frames[index - 1].host_time_ns) / 1.0e6;
   } else if (frames.size() > 1) {
      clock.frame_time_ms = double(frames[1].host_time_ns - frames[0].host_time_ns) / 1.0e6;
   } else {
      clock.frame_time_ms = 1000.0 / double(recorded_fps);
   }

   // The recording's local start time, as the game's clock read it, moved on by the
   // whole seconds since then. The offset after the time is not needed.
   int year = 0;
   int month = 0;
   int day = 0;
   int hour = 0;
   int minute = 0;
   int second = 0;
   bool dated = std::sscanf(clip.info.created.c_str(), "%4d-%2d-%2dT%2d:%2d:%2d", &year, &month, &day, &hour, &minute,
                            &second) == 6;

   if (!dated) {
      return clock;
   }

   std::tm fields = {};
   fields.tm_year = year - 1900;
   fields.tm_mon = month - 1;
   fields.tm_mday = day;
   fields.tm_hour = hour;
   fields.tm_min = minute;
   fields.tm_sec = second;

   std::time_t moved = timegm(&fields) + std::time_t((frames[index].host_time_ns - start_ns) / 1000000000ull);
   std::tm now = {};
   gmtime_r(&moved, &now);

   clock.date[0] = now.tm_year + 1900;
   clock.date[1] = now.tm_mon + 1;
   clock.date[2] = now.tm_mday;
   clock.date[3] = now.tm_hour * 3600 + now.tm_min * 60 + now.tm_sec;

   return clock;
}

uint32_t ps_export_bit_rate(uint32_t width, uint32_t height, uint32_t fps, bool hevc) {
   double bits_per_pixel = hevc ? 0.1 : 0.15;

   return uint32_t(std::llround(double(width) * double(height) * double(fps) * bits_per_pixel));
}
