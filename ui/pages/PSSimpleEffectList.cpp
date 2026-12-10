#include "PSSimpleEffectList.h"

#include <algorithm>
#include <cstdio>
#include <string>

std::string ps_simple_empty_notice(const PSSimpleEmptyState &state) {
   if (state.listed_count > 0) {
      return "";
   }

   if (!state.started) {
      bool waited_long = state.seconds_not_started >= kPSSimpleSceneDoubtSeconds;

      if (waited_long) {
         return "Effects load when the game renders its first frame, and PrismShade has not seen one yet. "
                "That is normal on the Home screen and in menus; in a game that lasts, save logs for the devs "
                "from the launcher's Diagnostics.";
      }

      return "Effects load when the game renders its first frame.";
   }

   if (state.effect_count == 0) {
      return "No effect files were found. Put .fx files in the Shaders folder (launcher: Settings, Folders, "
             "Shaders) and press Reload.";
   }

   bool all_failed = state.failed_count >= state.effect_count && state.compiling_count == 0;

   if (all_failed) {
      return "None of the " + std::to_string(state.effect_count)
         + " effects could load. The advanced view shows each one's error.";
   }

   if (state.compiling_count > 0) {
      return "This preset turns no effects on. Add one with Add effect; " + std::to_string(state.compiling_count) + " of "
         + std::to_string(state.effect_count) + " effects are still loading and can be added as they finish.";
   }

   return "This preset turns no effects on. Add one with Add effect, from the " + std::to_string(state.effect_count)
      + " effects found.";
}

namespace {

constexpr size_t kNamedFiles = 6;

std::string named_files(const std::vector<std::string> &files) {
   std::string names;

   for (size_t index = 0; index < files.size() && index < kNamedFiles; index++) {
      names += (index == 0 ? "" : ", ") + files[index];
   }

   if (files.size() > kNamedFiles) {
      names += " and " + std::to_string(files.size() - kNamedFiles) + " more";
   }

   return names;
}

}  // namespace

std::string ps_simple_preset_notice(const std::vector<std::string> &missing_files,
                                    const std::vector<std::string> &failed_files) {
   std::string notice;

   if (!missing_files.empty()) {
      notice += "This preset uses " + std::string(missing_files.size() == 1 ? "an effect file that is" : "effect files that are")
         + " not in the Shaders folder: " + named_files(missing_files)
         + ". The look is not the author's until "
         + (missing_files.size() == 1 ? "it is" : "they are") + " added under that name.";
   }

   if (!failed_files.empty()) {
      notice += std::string(notice.empty() ? "" : " ") + "Failed to load: " + named_files(failed_files)
         + ". The advanced view shows the error.";
   }

   return notice;
}

std::string ps_simple_cost_text(double gpu_ms) {
   bool measured = gpu_ms > 0.0;

   if (!measured) {
      return "";
   }

   if (gpu_ms < 0.05) {
      return "<0.1 ms";
   }

   char text[32];
   snprintf(text, sizeof(text), "%.1f ms", gpu_ms);

   return text;
}

std::string ps_simple_total_cost_text(double total_ms, const std::string &costliest, double costliest_ms) {
   if (!(total_ms > 0.0)) {
      return "";
   }

   char text[160];
   snprintf(text, sizeof(text), "Effects take %.1f ms of GPU time a frame", total_ms);

   std::string line = text;
   bool names_costliest = !costliest.empty() && costliest_ms >= 0.5 && costliest_ms >= total_ms * 0.4;

   if (names_costliest) {
      snprintf(text, sizeof(text), ", %.1f of it %s", costliest_ms, costliest.c_str());
      line += text;
   }

   return line + ".";
}

const std::vector<size_t> &PSSimpleEffectList::update(const std::string &preset,
                                                      const std::vector<PSSimpleTechnique> &techniques) {
   if (preset != preset_) {
      preset_ = preset;
      used_.clear();
   }

   for (const PSSimpleTechnique &technique : techniques) {
      bool newly_used = technique.listable && technique.enabled
         && std::find(used_.begin(), used_.end(), technique.id) == used_.end();

      if (newly_used) {
         used_.push_back(technique.id);
      }
   }

   shown_.clear();

   for (const PSSimpleTechnique &technique : techniques) {
      bool is_used = std::find(used_.begin(), used_.end(), technique.id) != used_.end();

      if (technique.listable && is_used) {
         shown_.push_back(technique.id);
      }
   }

   return shown_;
}
