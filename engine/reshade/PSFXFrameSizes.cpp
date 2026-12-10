#include "PSFXFrameSizes.h"

size_t ps_fx_frame_size_to_drop(const std::vector<uint64_t> &last_used, size_t in_use,
                                size_t capacity) {
   if (last_used.size() <= capacity) {
      return SIZE_MAX;
   }

   size_t least_recent = SIZE_MAX;

   for (size_t index = 0; index < last_used.size(); index++) {
      bool is_candidate = index != in_use;
      bool is_older = least_recent == SIZE_MAX || last_used[index] < last_used[least_recent];

      if (is_candidate && is_older) {
         least_recent = index;
      }
   }

   return least_recent;
}
