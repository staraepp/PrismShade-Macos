#include "PSDepthConvention.h"

namespace {

constexpr double kClearTolerance = 1e-6;

}  // namespace

int ps_depth_clear_bucket(double clear_depth) {
   if (clear_depth >= -kClearTolerance && clear_depth <= kClearTolerance) {
      return 0;
   }

   if (clear_depth >= 1.0 - kClearTolerance && clear_depth <= 1.0 + kClearTolerance) {
      return 1;
   }

   return 2;
}

void ps_depth_clear_tally_note(PSDepthClearTally *tally, double clear_depth) {
   if (tally == nullptr) {
      return;
   }

   int bucket = ps_depth_clear_bucket(clear_depth);

   if (bucket == 0) {
      tally->cleared_to_zero++;
   } else if (bucket == 1) {
      tally->cleared_to_one++;
   } else {
      tally->cleared_to_other++;
   }
}

PSDepthConvention ps_depth_convention_decide(const PSDepthClearTally *tally) {
   if (tally == nullptr) {
      return PS_DEPTH_CONVENTION_UNKNOWN;
   }

   unsigned long long total = tally->cleared_to_zero + tally->cleared_to_one + tally->cleared_to_other;
   bool has_enough_clears = total >= PS_DEPTH_CONVENTION_MINIMUM_CLEARS;

   if (!has_enough_clears) {
      return PS_DEPTH_CONVENTION_UNKNOWN;
   }

   bool zero_dominates = tally->cleared_to_zero * 10 >= total * 9;
   bool one_dominates = tally->cleared_to_one * 10 >= total * 9;

   if (zero_dominates) {
      return PS_DEPTH_CONVENTION_REVERSED;
   }

   if (one_dominates) {
      return PS_DEPTH_CONVENTION_STANDARD;
   }

   return PS_DEPTH_CONVENTION_UNKNOWN;
}

const char *ps_depth_convention_name(PSDepthConvention convention) {
   switch (convention) {
      case PS_DEPTH_CONVENTION_STANDARD:
         return "standard";
      case PS_DEPTH_CONVENTION_REVERSED:
         return "reversed";
      case PS_DEPTH_CONVENTION_UNKNOWN:
         break;
   }

   return "unknown";
}
