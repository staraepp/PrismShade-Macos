#import "PSGpuWatchdog.h"

#include <dispatch/dispatch.h>
#include <signal.h>
#include <atomic>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "PSDiagnostics.h"
#include "PSGameProfile.h"
#include "PSGpuWatchdogLogic.h"

namespace {

constexpr uint64_t kNanosecondsPerSecond = 1000000000ull;
constexpr useconds_t kLookIntervalMicroseconds = 1000000;
constexpr useconds_t kJournalSettleMicroseconds = 300000;

std::atomic<bool> g_answered{false};

bool is_enabled() {
   const char *setting = getenv("PS_GPU_WATCHDOG");

   if (setting != nullptr && setting[0] == '0') {
      return false;
   }

   if (setting != nullptr && setting[0] == '1') {
      return true;
   }

   return strcmp(ps_game_profile_active()->name, "roblox") != 0;
}

uint64_t now_ns() {
   return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

void end_game(unsigned long long seconds) {
   char line[200];

   snprintf(line, sizeof(line),
            "GPU WATCHDOG the GPU has not answered for %llu seconds, so the game is ending before it hangs macOS",
            seconds);
   ps_diag_event("watchdog", line);
   ps_diag_write("/tmp/prismshade_scene.txt", line);
   ps_diag_flush();
   usleep(kJournalSettleMicroseconds);

   kill(getpid(), SIGKILL);
}

}  // namespace

void ps_gpu_watchdog_start(id<MTLDevice> device) {
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      if (device == nil || !is_enabled()) {
         return;
      }

      ps_diag_event("watchdog", "GPU WATCHDOG started");

      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
         id<MTLCommandQueue> queue = [device newCommandQueue];

         if (queue == nil) {
            return;
         }

         PSGpuWatchdogState state = {};
         uint64_t limit_ns = PS_GPU_WATCHDOG_LIMIT_SECONDS * kNanosecondsPerSecond;

         while (true) {
            uint64_t now = now_ns();
            bool answered = g_answered.load(std::memory_order_acquire);
            PSGpuWatchdogAction action = ps_gpu_watchdog_step(&state, now, answered, limit_ns);

            if (action == PS_GPU_WATCHDOG_END) {
               end_game((now - state.outstanding_since_ns) / kNanosecondsPerSecond);
            }

            if (action == PS_GPU_WATCHDOG_SUBMIT) {
               g_answered.store(false, std::memory_order_release);

               @autoreleasepool {
                  id<MTLCommandBuffer> ping = [queue commandBuffer];

                  [ping addCompletedHandler:^(id<MTLCommandBuffer>) {
                     g_answered.store(true, std::memory_order_release);
                  }];
                  [ping commit];
               }
            }

            usleep(kLookIntervalMicroseconds);
         }
      });
   });
}
