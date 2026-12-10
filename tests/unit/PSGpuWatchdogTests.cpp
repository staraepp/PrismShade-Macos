#include <cstdio>
#include <string>

#include "PSGpuWatchdogLogic.h"

// When the GPU watchdog ends a game, and when it leaves one alone. Everything runs on the CPU.

namespace {

constexpr uint64_t kSecond = 1000000000ull;
constexpr uint64_t kLimit = PS_GPU_WATCHDOG_LIMIT_SECONDS * kSecond;

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

}  // namespace

int main() {
   {
      PSGpuWatchdogState state = {};
      uint64_t now = 100 * kSecond;

      expect(ps_gpu_watchdog_step(&state, now, false, kLimit) == PS_GPU_WATCHDOG_SUBMIT, "the first look asks the GPU");

      for (int second = 1; second <= 200; second++) {
         now += kSecond;

         expect(ps_gpu_watchdog_step(&state, now, true, kLimit) == PS_GPU_WATCHDOG_SUBMIT,
                "a GPU that answers each question is asked the next one");
      }
   }

   {
      PSGpuWatchdogState state = {};
      uint64_t now = 100 * kSecond;
      bool ended = false;

      ps_gpu_watchdog_step(&state, now, false, kLimit);

      for (int second = 1; second <= 12; second++) {
         now += kSecond;

         PSGpuWatchdogAction action = ps_gpu_watchdog_step(&state, now, false, kLimit);

         if (action == PS_GPU_WATCHDOG_END) {
            ended = true;

            expect(second == PS_GPU_WATCHDOG_LIMIT_SECONDS + 1, "the game ends just past the limit");

            break;
         }

         expect(action == PS_GPU_WATCHDOG_WAIT, "an unanswered question is waited on, not repeated");
      }

      expect(ended, "a GPU that never answers ends the game");
   }

   {
      PSGpuWatchdogState state = {};
      uint64_t now = 100 * kSecond;

      ps_gpu_watchdog_step(&state, now, false, kLimit);

      now += 20 * kSecond;

      expect(ps_gpu_watchdog_step(&state, now, false, kLimit) == PS_GPU_WATCHDOG_SUBMIT,
             "a thread that was stopped for a long time is forgiven and asks again");
   }

   {
      PSGpuWatchdogState state = {};
      uint64_t now = 100 * kSecond;

      ps_gpu_watchdog_step(&state, now, false, kLimit);

      for (int second = 1; second <= 6; second++) {
         now += kSecond;

         expect(ps_gpu_watchdog_step(&state, now, false, kLimit) == PS_GPU_WATCHDOG_WAIT, "six seconds is still inside the limit");
      }

      now += kSecond;

      expect(ps_gpu_watchdog_step(&state, now, true, kLimit) == PS_GPU_WATCHDOG_SUBMIT,
             "an answer that arrives late but inside the limit is accepted");
   }

   expect(ps_gpu_watchdog_step(nullptr, 1, false, kLimit) == PS_GPU_WATCHDOG_WAIT, "no state does nothing");

   if (g_failures == 0) {
      std::puts("gpu watchdog tests passed");
   }

   return g_failures == 0 ? 0 : 1;
}
