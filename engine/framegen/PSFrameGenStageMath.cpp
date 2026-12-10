#include "PSFrameGenStageMath.h"

namespace {

constexpr double kStartRatio = 1.25;
constexpr double kStopRatio = 1.08;
constexpr double kLongestRatio = 8.0;
constexpr double kSettleShare = 0.05;
constexpr double kAnalysisMargin = 0.5;
constexpr double kMostReadyLagSeconds = 0.12;
constexpr double kStartHoldSeconds = 0.4;
constexpr double kStopHoldSeconds = 0.25;
constexpr double kLeastRunSeconds = 1.0;

}

int ps_framegen_should_run(int running_now, double mean_interval, double refresh_period) {
   bool has_measurements = mean_interval > 0.0 && refresh_period > 0.0;

   if (!has_measurements) {
      return 0;
   }

   double ratio = mean_interval / refresh_period;
   bool too_slow_to_bridge = ratio > kLongestRatio;
   double threshold = running_now != 0 ? kStopRatio : kStartRatio;

   return ratio >= threshold && !too_slow_to_bridge ? 1 : 0;
}

int ps_framegen_may_change(int running_now, double wanted_for, double running_for) {
   if (running_now == 0) {
      return wanted_for >= kStartHoldSeconds ? 1 : 0;
   }

   bool has_waited = wanted_for >= kStopHoldSeconds;
   bool has_run_long_enough = running_for >= kLeastRunSeconds;

   return has_waited && has_run_long_enough ? 1 : 0;
}

double ps_framegen_target_delay(double mean_interval, double refresh_period, double lead,
                                double ready_lag) {
   bool has_measurements = mean_interval > 0.0 && refresh_period > 0.0;

   if (!has_measurements) {
      return 0.0;
   }

   double capped_lag = ready_lag < kMostReadyLagSeconds ? ready_lag : kMostReadyLagSeconds;
   double least_margin = kAnalysisMargin * refresh_period;
   double margin = capped_lag > least_margin ? capped_lag : least_margin;

   return mean_interval + lead + margin;
}

double ps_framegen_settle_delay(double delay, double target_delay, double tick) {
   double step = kSettleShare * tick;
   double difference = target_delay - delay;

   if (difference > step) {
      return delay + step;
   }

   if (difference < -step) {
      return delay - step;
   }

   return target_delay;
}

int ps_framegen_playout(const double *times, int count, double moment, double longest_bridge,
                        int *index, double *fraction) {
   bool has_pair = times != nullptr && count >= 2 && index != nullptr && fraction != nullptr;

   if (!has_pair) {
      return 0;
   }

   int last = count - 1;

   if (moment <= times[0]) {
      *index = 0;
      *fraction = 0.0;

      return 1;
   }

   if (moment >= times[last]) {
      *index = last - 1;
      *fraction = 1.0;

      return 1;
   }

   int earlier = 0;

   while (earlier + 1 < last && times[earlier + 1] <= moment) {
      earlier += 1;
   }

   double gap = times[earlier + 1] - times[earlier];
   bool is_a_cut = gap > longest_bridge;

   *index = earlier;
   *fraction = is_a_cut || gap <= 0.0 ? 0.0 : (moment - times[earlier]) / gap;

   return 1;
}
