#include "PSRecordingOptions.h"

#include <cmath>
#include <cstdio>

const PSRecordingChoice kPSRecordingHeights[] = {
   {0, "Presented size"},
   {2160, "2160p"},
   {1440, "1440p"},
   {1080, "1080p"},
   {720, "720p"},
};
const int kPSRecordingHeightCount = int(sizeof(kPSRecordingHeights) / sizeof(kPSRecordingHeights[0]));

const PSRecordingChoice kPSRecordingRates[] = {
   {30, "30 fps"},
   {60, "60 fps"},
   {0, "Every frame"},
};
const int kPSRecordingRateCount = int(sizeof(kPSRecordingRates) / sizeof(kPSRecordingRates[0]));

namespace {

int choice_index(const PSRecordingChoice *choices, int count, uint32_t value, uint32_t fallback) {
   int fallback_index = 0;

   for (int index = 0; index < count; index++) {
      if (choices[index].value == value) {
         return index;
      }

      if (choices[index].value == fallback) {
         fallback_index = index;
      }
   }

   return fallback_index;
}

}  // namespace

int ps_recording_height_index(uint32_t value) {
   return choice_index(kPSRecordingHeights, kPSRecordingHeightCount, value, kPSRecordingDefaultHeight);
}

int ps_recording_rate_index(uint32_t value) {
   return choice_index(kPSRecordingRates, kPSRecordingRateCount, value, kPSRecordingDefaultRate);
}

std::string ps_recording_elapsed_text(double seconds) {
   long whole = seconds > 0.0 ? long(std::floor(seconds)) : 0;
   long hours = whole / 3600;
   long minutes = whole / 60 % 60;
   long remainder = whole % 60;
   char text[32];

   if (hours > 0) {
      snprintf(text, sizeof(text), "%ld:%02ld:%02ld", hours, minutes, remainder);
   } else {
      snprintf(text, sizeof(text), "%ld:%02ld", minutes, remainder);
   }

   return text;
}

std::string ps_recording_size_text(uint64_t bytes) {
   double megabytes = double(bytes) / 1.0e6;
   char text[32];

   if (megabytes < 1000.0) {
      snprintf(text, sizeof(text), "%.0f MB", megabytes);
   } else {
      snprintf(text, sizeof(text), "%.1f GB", megabytes / 1000.0);
   }

   return text;
}

std::string ps_recording_progress_text(double seconds, uint64_t bytes) {
   std::string text = "Recording " + ps_recording_elapsed_text(seconds);

   if (bytes > 0) {
      text += ", " + ps_recording_size_text(bytes);
   }

   return text;
}

std::string ps_recording_result_text(const std::string &message, bool kept, double seconds, uint64_t bytes,
                                     uint64_t dropped, const char *sound_note) {
   std::string text = message;

   if (kept) {
      text += ", " + ps_recording_elapsed_text(seconds) + ", " + ps_recording_size_text(bytes);
   }

   if (kept && dropped > 0) {
      text += ", " + std::to_string(dropped) + " frames dropped";
   }

   if (kept && sound_note != nullptr) {
      text += std::string(", ") + sound_note;
   }

   return text;
}

PSRecordingSound ps_recording_sound(PSClipAudioState state, const std::string &problem, double seconds) {
   constexpr const char *kNoSound = "No game sound";
   constexpr const char *kWithoutSound = "without game sound";
   PSRecordingSound sound;
   sound.result_note = kWithoutSound;

   switch (state) {
      case PSClipAudioState::unknown:
         if (seconds < kPSRecordingSoundAnswerSeconds) {
            sound.line = "Game sound: waiting for the PrismShade app";
         } else {
            sound.line = "No game sound: the PrismShade app has not answered. It records the sound while it is "
                         "open.";
            sound.alert = kNoSound;
            sound.missing = true;
         }

         break;
      case PSClipAudioState::waiting:
         sound.line = "Game sound: waiting for Roblox to play a sound";
         break;
      case PSClipAudioState::starting:
         sound.line = "Game sound: starting. The first time, macOS asks whether PrismShade may record other "
                      "apps' sound.";
         sound.alert = "Game sound: starting";
         break;
      case PSClipAudioState::recording:
      case PSClipAudioState::complete: {
         const char *progress = state == PSClipAudioState::recording ? "recording" : "recorded";
         sound.line = "Game sound: " + (problem.empty() ? std::string(progress) : problem);
         sound.result_note = nullptr;
         break;
      }
      case PSClipAudioState::unavailable:
      case PSClipAudioState::failed:
         sound.line = problem.empty() ? std::string(kNoSound) : std::string(kNoSound) + ": " + problem;
         sound.alert = kNoSound;
         sound.missing = true;
         break;
   }

   return sound;
}
