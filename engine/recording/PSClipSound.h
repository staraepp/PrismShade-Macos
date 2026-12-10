#pragma once

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

#include "PSClipFormat.h"

// A clip's sound (ADR 0017) placed back on the host clock frames.bin uses, for exports:
// where audio.caf's samples are, where each belongs in time, and reading them at the
// positions an export's timeline asks for.

// Where audio.caf's samples start and how many whole frames it holds. The launcher
// writes interleaved 32-bit little-endian floats and leaves the data chunk's size
// unknown until it stops, so a file cut off by a crash counts the whole frames up to
// its end.
struct PSClipCaf {
   bool valid = false;
   std::string problem;
   double sample_rate = 0.0;
   uint32_t channels = 0;
   uint64_t data_offset = 0;  // bytes from the start of the file to the first sample
   uint64_t frames = 0;
};

// `head` is the start of the file, at least as far as the data chunk's header, and
// `file_size` the whole file's size.
PSClipCaf ps_clip_parse_caf(const std::vector<uint8_t> &head, uint64_t file_size);

// Where audio.caf's frames fall on the host clock, in nanoseconds after `origin_ns`.
// Each anchor gives one frame's host time. Between two anchors whose times agree with
// the sample rate, within kPSClipSoundSkipNs, the sound plays at the rate the two
// measure, which follows drift between the sound's clock and the host clock without a
// jump; where they disagree, the device's sample time skipped, so the sound before the
// later anchor keeps the nominal rate and silence fills the rest of the gap. The last
// stretch keeps the last rate measured.
inline constexpr double kPSClipSoundSkipNs = 2.0e6;

class PSClipSoundTimeline {
public:
   PSClipSoundTimeline() = default;
   PSClipSoundTimeline(const std::vector<PSClipSoundAnchor> &anchors, double sample_rate, uint64_t frames,
                       uint64_t origin_ns);

   // The fractional frame of audio.caf playing `time_ns` after the origin, or a
   // negative value where nothing was recorded.
   double frame_at(double time_ns) const;

   bool empty() const { return stretches_.empty(); }

private:
   struct Stretch {
      double start_ns = 0.0;
      double end_ns = 0.0;
      double first_frame = 0.0;
      double frames_per_ns = 0.0;
   };

   std::vector<Stretch> stretches_;
};

// Frames on each side of a position the interpolation reads.
inline constexpr int kPSClipSoundHalfTaps = 16;

// Interleaved samples at a fractional frame position, through a Kaiser-windowed sinc, so
// the small rate changes that follow clock drift stay clean. A whole-frame position reads
// that frame exactly. `window` holds `window_frames` frames from frame `window_first` of
// the file; frames outside it read as silence. Writes `channels` samples to `out`.
void ps_clip_sound_interpolate(const float *window, uint64_t window_first, uint64_t window_frames,
                               uint32_t channels, double position, float *out);

// Reads a clip's sound onto an export's timeline: output frame n, at audio.caf's own
// rate, plays what the game sounded like n / rate seconds after `origin_ns` on the host
// clock, and silence where nothing was recorded.
class PSClipSoundReader {
public:
   PSClipSoundReader() = default;
   ~PSClipSoundReader();
   PSClipSoundReader(const PSClipSoundReader &) = delete;
   PSClipSoundReader &operator=(const PSClipSoundReader &) = delete;

   // False, with the reason in `problem`, when the clip has no sound to place.
   bool open(const std::filesystem::path &clip, uint64_t origin_ns, std::string &problem);

   double sample_rate() const { return caf_.sample_rate; }
   uint32_t channels() const { return caf_.channels; }

   // Fills `count` interleaved output frames starting at output frame `first`.
   void read(uint64_t first, size_t count, float *out);

private:
   bool load_window(uint64_t first_frame, uint64_t last_frame);

   int file_ = -1;
   PSClipCaf caf_;
   PSClipSoundTimeline timeline_;
   std::vector<float> window_;
   uint64_t window_first_ = 0;
   uint64_t window_frames_ = 0;
};
