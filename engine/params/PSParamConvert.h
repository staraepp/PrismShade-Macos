#pragma once

#include <limits.h>
#include <math.h>

// Saved parameters hold any finite value a config or Ctrl+click input gives
// them, and converting a float outside the int range to int is undefined
// behavior. This saturates instead and reads NaN as zero, which is what the
// ARM64 conversion instruction gives, so values on Apple silicon are unchanged.
static inline int ps_param_int(float value) {
   if (isnan(value)) {
      return 0;
   }

   if (value >= 2147483648.0f) {
      return INT_MAX;
   }

   if (value <= -2147483648.0f) {
      return INT_MIN;
   }

   return (int)value;
}
