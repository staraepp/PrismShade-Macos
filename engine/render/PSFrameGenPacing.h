#pragma once

#include <cmath>

// When the two images of one game frame, the generated one and the game's own, are shown.
// Both are presented with a minimum time on screen, so each stays up for whole refreshes and
// the pair fits in one game frame; a pair that took longer would slow the game down.

struct PSFrameGenPacing {
   double interval_seconds = 0.0;
   double last_present_seconds = 0.0;
};

// Farther apart than this, two presents are not neighbours, and the average starts again.
constexpr double kFrameGenPacingGapSeconds = 0.1;

// The two images of a frame need a refresh each, so generation fits only when the game's frame
// lasts about two refreshes or more; a little less is allowed for a game frame that runs early.
constexpr double kFrameGenPacingMinimumRefreshes = 1.96;

// Notes one game present and keeps a smoothed time between presents.
inline void ps_frame_gen_pacing_note(PSFrameGenPacing &pacing, double now_seconds) {
   double since_last = now_seconds - pacing.last_present_seconds;
   bool is_neighbour = pacing.last_present_seconds > 0.0 && since_last > 0.0
      && since_last < kFrameGenPacingGapSeconds;

   pacing.last_present_seconds = now_seconds;

   if (!is_neighbour) {
      pacing.interval_seconds = 0.0;

      return;
   }

   bool is_first_interval = pacing.interval_seconds <= 0.0;

   pacing.interval_seconds = is_first_interval ? since_last : pacing.interval_seconds * 0.9 + since_last * 0.1;
}

// The minimum time on screen for each of the two images, or 0 when generating adds nothing:
// the game already runs about as fast as the display, or its pace is not known yet. A refresh
// rate of 0 means the display did not say, and the hold is then a little under half a frame.
inline double ps_frame_gen_pacing_hold(double interval_seconds, double refresh_hz) {
   if (interval_seconds <= 0.0) {
      return 0.0;
   }

   if (refresh_hz <= 0.0) {
      return interval_seconds * 0.45;
   }

   double refresh_seconds = 1.0 / refresh_hz;

   if (interval_seconds < refresh_seconds * kFrameGenPacingMinimumRefreshes) {
      return 0.0;
   }

   // A quarter refresh short of whole refreshes, so a present that arrives a little late still
   // goes up on the refresh it was meant for.
   double refreshes = std::floor(interval_seconds * 0.5 / refresh_seconds + 0.05);

   refreshes = refreshes < 1.0 ? 1.0 : refreshes;

   return (refreshes - 0.25) * refresh_seconds;
}
