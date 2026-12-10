#include "PSGpuWatchdogLogic.h"

namespace {

constexpr uint64_t kNanosecondsPerSecond = 1000000000ull;

}  // namespace

PSGpuWatchdogAction ps_gpu_watchdog_step(PSGpuWatchdogState *state, uint64_t now_ns, bool answered,
                                         uint64_t limit_ns) {
   if (state == nullptr) {
      return PS_GPU_WATCHDOG_WAIT;
   }

   uint64_t gap_ns = now_ns - state->last_step_ns;
   bool thread_was_paused =
      state->last_step_ns != 0 && gap_ns > PS_GPU_WATCHDOG_THREAD_PAUSE_SECONDS * kNanosecondsPerSecond;

   state->last_step_ns = now_ns;

   if (thread_was_paused) {
      state->outstanding = false;
   }

   if (state->outstanding && answered) {
      state->outstanding = false;
   }

   if (state->outstanding) {
      bool has_waited_too_long = now_ns - state->outstanding_since_ns > limit_ns;

      return has_waited_too_long ? PS_GPU_WATCHDOG_END : PS_GPU_WATCHDOG_WAIT;
   }

   state->outstanding = true;
   state->outstanding_since_ns = now_ns;

   return PS_GPU_WATCHDOG_SUBMIT;
}
