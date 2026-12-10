#pragma once

#include <stdbool.h>
#include <stdint.h>

// The decision half of the GPU watchdog. A thread asks the GPU a trivial question once a
// second; this says when the answer has been missing for so long that the game must end
// before the stalled GPU takes WindowServer down with it. All times are nanoseconds on a clock
// that stands still while the Mac sleeps.

typedef enum {
   PS_GPU_WATCHDOG_WAIT = 0,
   PS_GPU_WATCHDOG_SUBMIT,
   PS_GPU_WATCHDOG_END,
} PSGpuWatchdogAction;

typedef struct {
   bool outstanding;
   uint64_t outstanding_since_ns;
   uint64_t last_step_ns;
} PSGpuWatchdogState;

enum {
   // How long the GPU may leave the question unanswered. A healthy GPU answers in milliseconds,
   // and WindowServer gives up after 40 seconds.
   PS_GPU_WATCHDOG_LIMIT_SECONDS = 8,
   // A gap this long between two looks means the thread itself was stopped, by a debugger or a
   // suspended process, and says nothing about the GPU.
   PS_GPU_WATCHDOG_THREAD_PAUSE_SECONDS = 3,
};

// `answered` is true once the question asked at the last SUBMIT has come back.
PSGpuWatchdogAction ps_gpu_watchdog_step(PSGpuWatchdogState *state, uint64_t now_ns, bool answered,
                                         uint64_t limit_ns);
