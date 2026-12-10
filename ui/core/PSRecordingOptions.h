#pragma once

#include <cstdint>
#include <string>

#include "PSClipFormat.h"

// The recording sizes and frame rates the overlay offers, and how it words a
// recording's length, size and sound.

struct PSRecordingChoice {
   uint32_t value;
   const char *label;
};

// Rows a recording is scaled down to, keeping its shape; 0 keeps the presented size.
extern const PSRecordingChoice kPSRecordingHeights[];
extern const int kPSRecordingHeightCount;

// Frames a second a recording takes at most; 0 takes every presented frame.
extern const PSRecordingChoice kPSRecordingRates[];
extern const int kPSRecordingRateCount;

inline constexpr uint32_t kPSRecordingDefaultHeight = 1080;
inline constexpr uint32_t kPSRecordingDefaultRate = 60;

// Where `value` is among the choices, or where the default is when it is not one.
int ps_recording_height_index(uint32_t value);
int ps_recording_rate_index(uint32_t value);

// "0:07", "12:05", "1:02:03".
std::string ps_recording_elapsed_text(double seconds);

// "740 MB", "1.3 GB", counted in thousands as Finder counts.
std::string ps_recording_size_text(uint64_t bytes);

// "Recording 1:15, 1.3 GB", with the size once it has been measured.
std::string ps_recording_progress_text(double seconds, uint64_t bytes);

// How a recording ended, as the recorder put it, with the length, size, dropped
// frames and any sound note of a clip that was kept.
std::string ps_recording_result_text(const std::string &message, bool kept, double seconds, uint64_t bytes,
                                     uint64_t dropped, const char *sound_note = nullptr);

// Seconds a recording gives the PrismShade app to answer before it says no sound
// is coming. The app answers within a second when it runs.
inline constexpr double kPSRecordingSoundAnswerSeconds = 5.0;

// What the overlay says about the game's sound for a clip that asked for it.
struct PSRecordingSound {
   std::string line;  // for Home and the Stop tooltip
   const char *alert = nullptr;  // for the indicator while the overlay is closed, when worth a look
   bool missing = false;  // no sound is being recorded; drawn in the danger colour
   const char *result_note = nullptr;  // for how the recording ended, when the clip has no sound
};

// From the launcher's last report and how long the clip has recorded.
PSRecordingSound ps_recording_sound(PSClipAudioState state, const std::string &problem, double seconds);
