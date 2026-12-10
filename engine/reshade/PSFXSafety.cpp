#include "PSFXSafety.h"

#include <algorithm>

namespace {

constexpr uint64_t kTextureBudgetCap = 2ull * 1024ull * 1024ull * 1024ull;
constexpr uint64_t kTextureBudgetUnknown = 1ull * 1024ull * 1024ull * 1024ull;

}  // namespace

uint64_t ps_fx_texture_budget(uint64_t recommended_working_set) {
   if (recommended_working_set == 0) {
      return kTextureBudgetUnknown;
   }

   return std::min(kTextureBudgetCap, recommended_working_set / 4);
}

bool ps_fx_gpu_has_headroom(uint64_t allocated, uint64_t request, uint64_t recommended_working_set) {
   if (recommended_working_set == 0) {
      return true;
   }

   uint64_t ceiling = recommended_working_set / 100 * kPSFXGpuMemoryCeilingPercent;

   return allocated <= ceiling && request <= ceiling - allocated;
}

uint64_t ps_fx_frame_size_request(uint32_t width, uint32_t height) {
   constexpr uint64_t kBytesPerPixelRgba16f = 8;

   return kPSFXFrameSizeTargets * width * height * kBytesPerPixelRgba16f;
}

bool ps_fx_gpu_error_blames_effects(long code, const std::string &description) {
   if (code == kPSFXGpuErrorAccessRevoked) {
      return false;
   }

   bool innocent_victim = description.find("InnocentVictim") != std::string::npos
      || description.find("victim of GPU error") != std::string::npos;

   return !innocent_victim;
}

PSFXLoadWatch::PSFXLoadWatch(double limit_ms, double window_seconds)
   : limit_ms_(limit_ms), window_seconds_(window_seconds) {}

bool PSFXLoadWatch::over_limit_after(double seconds, double gpu_ms) {
   if (!seen_any_) {
      seen_any_ = true;
      first_seconds_ = seconds;
   }

   frames_.push_back({seconds, gpu_ms});
   sum_ms_ += gpu_ms;

   while (!frames_.empty() && frames_.front().seconds <= seconds - window_seconds_) {
      sum_ms_ -= frames_.front().gpu_ms;
      frames_.pop_front();
   }

   bool whole_window_seen = seconds - first_seconds_ >= window_seconds_;

   return whole_window_seen && average_ms() > limit_ms_;
}

double PSFXLoadWatch::average_ms() const {
   return frames_.empty() ? 0.0 : sum_ms_ / static_cast<double>(frames_.size());
}

double PSFXLoadWatch::limit_ms() const {
   return limit_ms_;
}

void PSFXLoadWatch::clear() {
   frames_.clear();
   sum_ms_ = 0.0;
   seen_any_ = false;
}

PSFXRateLimit::PSFXRateLimit(size_t count, double window_seconds) : count_(count), window_seconds_(window_seconds) {}

bool PSFXRateLimit::allow(double seconds) {
   while (!allowed_.empty() && allowed_.front() <= seconds - window_seconds_) {
      allowed_.pop_front();
   }

   if (allowed_.size() >= count_) {
      return false;
   }

   allowed_.push_back(seconds);

   return true;
}
