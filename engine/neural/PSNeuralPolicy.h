#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace ps_neural {

// Completed grade timings, not display callbacks, drive this policy. The target is 60 Hz;
// 30 Hz remains the documented minimum. Cadence-skipped samples do not erase inferred-observation
// streaks; invisible or invalid samples reset them.
class AdaptivePolicy {
public:
   static constexpr double targetBudgetMs = 1000.0 / 60.0;
   static constexpr double floorBudgetMs = 1000.0 / 30.0;
   static constexpr int maximumBucket = 2;
   static constexpr int maximumFrequency = 3;

   explicit AdaptivePolicy(int initialBucket = 1)
      : bucket_(std::clamp(initialBucket, 0, maximumBucket)) {}

   bool observe(uint64_t completionSerial, double gpuMs, bool sampleWasNeural,
                bool neuralModeActive, bool adaptive, bool sampleVisible = true) {
      if (completionSerial <= consumedSerial_) {
         return false;
      }

      consumedSerial_ = completionSerial;

      bool valid = adaptive && neuralModeActive && sampleVisible
         && std::isfinite(gpuMs) && gpuMs > 0.0;

      if (!valid) {
         slowStreak_ = 0;
         fastStreak_ = 0;

         return false;
      }

      if (!sampleWasNeural) {
         return false;
      }

      if (gpuMs > targetBudgetMs) {
         slowStreak_++;
         fastStreak_ = 0;
      } else if (gpuMs < targetBudgetMs * 0.75) {
         fastStreak_++;
         slowStreak_ = 0;
      } else {
         slowStreak_ = 0;
         fastStreak_ = 0;
      }

      int previousBucket = bucket_;
      int previousFrequency = frequency_;

      if (slowStreak_ > 8) {
         if (bucket_ > 0) {
            bucket_--;
         } else if (frequency_ < maximumFrequency) {
            frequency_++;
         }

         slowStreak_ = 0;
      }

      if (fastStreak_ > 120) {
         if (frequency_ > 1) {
            frequency_--;
         } else if (bucket_ < maximumBucket) {
            bucket_++;
         }

         fastStreak_ = 0;
      }

      return bucket_ != previousBucket || frequency_ != previousFrequency;
   }

   bool shouldInfer(bool neuralModeActive, uint64_t frame, bool cameraMoving,
                    bool historyReady) const {
      return neuralModeActive && (cameraMoving || !historyReady
                                  || frame % static_cast<uint64_t>(frequency_) == 0);
   }

   int bucket() const { return bucket_; }
   int frequency() const { return frequency_; }
   uint64_t consumedSerial() const { return consumedSerial_; }

private:
   int bucket_ = 1;
   int frequency_ = 1;
   int slowStreak_ = 0;
   int fastStreak_ = 0;
   uint64_t consumedSerial_ = 0;
};

} // namespace ps_neural
