#pragma once

#include <algorithm>
#include <cstdint>
#include <limits>
#include <type_traits>

// One press of a ReShade step button: the value moved by the step and stopped at
// the limit it moves toward, unless Ctrl lets the step pass the limits. Either
// way it stops at what the type holds: the step is taken in a wider type, so an
// unsigned value never wraps below zero and a signed one never overflows.
template <typename T>
T ps_step_value(T value, T step, bool up, T minimum, T maximum, bool ignore_limits) {
   using Wide = std::conditional_t<std::is_floating_point_v<T>, double, int64_t>;
   static_assert(std::is_floating_point_v<T> || sizeof(T) < sizeof(Wide), "the step needs a wider type");

   Wide moved = up ? Wide(value) + Wide(step) : Wide(value) - Wide(step);
   bool past_maximum = up && moved > Wide(maximum);
   bool past_minimum = !up && moved < Wide(minimum);

   if (!ignore_limits && past_maximum) {
      moved = Wide(maximum);
   }

   if (!ignore_limits && past_minimum) {
      moved = Wide(minimum);
   }

   moved = std::clamp(moved, Wide(std::numeric_limits<T>::lowest()), Wide(std::numeric_limits<T>::max()));

   return static_cast<T>(moved);
}
