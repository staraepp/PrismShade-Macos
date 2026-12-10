#include "PSClipSound.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <iterator>
#include <limits>
#include <sys/stat.h>
#include <unistd.h>

namespace fs = std::filesystem;

namespace {

constexpr size_t kCafFileHeaderBytes = 8;
constexpr size_t kCafChunkHeaderBytes = 12;
constexpr size_t kCafDescriptionBytes = 32;
constexpr uint64_t kCafEditCountBytes = 4;
constexpr uint32_t kCafFloat = 1u << 0;
constexpr uint32_t kCafLittleEndian = 1u << 1;
constexpr size_t kHeadBytes = 4096;

uint32_t read_be32(const uint8_t *bytes) {
   return uint32_t(bytes[0]) << 24 | uint32_t(bytes[1]) << 16 | uint32_t(bytes[2]) << 8 | uint32_t(bytes[3]);
}

uint64_t read_be64(const uint8_t *bytes) {
   return uint64_t(read_be32(bytes)) << 32 | read_be32(bytes + 4);
}

bool same_tag(const uint8_t *bytes, const char *tag) {
   return std::memcmp(bytes, tag, 4) == 0;
}

// A Kaiser-windowed sinc in kPhases steps across one frame, each step normalised to
// sum to one. Tap t weighs frame floor(position) - (kPSClipSoundHalfTaps - 1) + t.
constexpr int kTaps = 2 * kPSClipSoundHalfTaps;
constexpr int kPhases = 512;
constexpr double kKaiserBeta = 9.0;

double bessel_i0(double x) {
   double sum = 1.0;
   double term = 1.0;

   for (int k = 1; k < 64 && term > sum * 1.0e-17; k++) {
      double factor = x / (2.0 * k);
      term *= factor * factor;
      sum += term;
   }

   return sum;
}

struct Kernel {
   std::array<float, size_t(kPhases + 1) * kTaps> weights = {};
};

const Kernel &kernel() {
   static const Kernel *table = [] {
      auto *made = new Kernel();
      const double pi = std::acos(-1.0);
      const double window_scale = bessel_i0(kKaiserBeta);

      for (int phase = 0; phase <= kPhases; phase++) {
         double fraction = double(phase) / double(kPhases);
         double values[kTaps];
         double sum = 0.0;

         for (int tap = 0; tap < kTaps; tap++) {
            double offset = double(tap - (kPSClipSoundHalfTaps - 1)) - fraction;
            bool on_frame = offset == std::round(offset);
            double sinc = on_frame ? (offset == 0.0 ? 1.0 : 0.0) : std::sin(pi * offset) / (pi * offset);
            double ratio = offset / double(kPSClipSoundHalfTaps);
            double window = std::fabs(ratio) >= 1.0
               ? 0.0
               : bessel_i0(kKaiserBeta * std::sqrt(1.0 - ratio * ratio)) / window_scale;

            values[tap] = sinc * window;
            sum += values[tap];
         }

         for (int tap = 0; tap < kTaps; tap++) {
            made->weights[size_t(phase) * kTaps + size_t(tap)] = float(values[tap] / sum);
         }
      }

      return made;
   }();

   return *table;
}

// Host times are unsigned; a difference can be either side of the origin.
double nanoseconds_after(uint64_t time_ns, uint64_t origin_ns) {
   return time_ns >= origin_ns ? double(time_ns - origin_ns) : -double(origin_ns - time_ns);
}

}  // namespace

PSClipCaf ps_clip_parse_caf(const std::vector<uint8_t> &head, uint64_t file_size) {
   PSClipCaf caf;
   bool is_caf = head.size() >= kCafFileHeaderBytes && same_tag(head.data(), "caff");

   if (!is_caf) {
      caf.problem = "audio.caf is not a Core Audio Format file";

      return caf;
   }

   bool described = false;
   uint32_t format_flags = 0;
   uint32_t bytes_per_packet = 0;
   uint32_t frames_per_packet = 0;
   uint32_t bits = 0;
   bool format_is_pcm = false;
   size_t offset = kCafFileHeaderBytes;

   while (offset + kCafChunkHeaderBytes <= head.size()) {
      const uint8_t *chunk = head.data() + offset;
      uint64_t size = read_be64(chunk + 4);
      size_t body = offset + kCafChunkHeaderBytes;

      if (same_tag(chunk, "desc")) {
         if (size < kCafDescriptionBytes || body + kCafDescriptionBytes > head.size()) {
            break;
         }

         uint64_t rate_bits = read_be64(head.data() + body);
         std::memcpy(&caf.sample_rate, &rate_bits, sizeof(caf.sample_rate));
         format_is_pcm = same_tag(head.data() + body + 8, "lpcm");
         format_flags = read_be32(head.data() + body + 12);
         bytes_per_packet = read_be32(head.data() + body + 16);
         frames_per_packet = read_be32(head.data() + body + 20);
         caf.channels = read_be32(head.data() + body + 24);
         bits = read_be32(head.data() + body + 28);
         described = true;
      } else if (same_tag(chunk, "data")) {
         if (!described) {
            break;
         }

         bool float_samples = format_is_pcm && (format_flags & kCafFloat) != 0
            && (format_flags & kCafLittleEndian) != 0 && bits == 32 && frames_per_packet == 1;
         bool whole_frames = caf.channels > 0 && bytes_per_packet == caf.channels * 4;
         bool usable_rate = std::isfinite(caf.sample_rate) && caf.sample_rate > 0.0;

         if (!float_samples || !whole_frames || !usable_rate) {
            caf.problem = "audio.caf does not hold interleaved 32-bit float samples, the only kind the launcher writes";

            return caf;
         }

         caf.data_offset = uint64_t(body) + kCafEditCountBytes;

         uint64_t bytes_per_frame = uint64_t(caf.channels) * 4;
         uint64_t present = file_size > caf.data_offset ? file_size - caf.data_offset : 0;
         bool size_known = size != std::numeric_limits<uint64_t>::max();
         uint64_t declared = size_known && size >= kCafEditCountBytes ? size - kCafEditCountBytes : present;

         caf.frames = std::min(declared, present) / bytes_per_frame;
         caf.valid = true;

         return caf;
      }

      bool size_unknown = size == std::numeric_limits<uint64_t>::max();

      if (size_unknown || size > file_size) {
         break;
      }

      offset = body + size_t(size);
   }

   caf.problem = "audio.caf ends before its sound starts";

   return caf;
}

PSClipSoundTimeline::PSClipSoundTimeline(const std::vector<PSClipSoundAnchor> &anchors, double sample_rate,
                                         uint64_t frames, uint64_t origin_ns) {
   bool usable = std::isfinite(sample_rate) && sample_rate > 0.0 && frames > 0;

   if (!usable) {
      return;
   }

   std::vector<PSClipSoundAnchor> ordered;

   for (const PSClipSoundAnchor &anchor : anchors) {
      bool rising = ordered.empty()
         || (anchor.frame > ordered.back().frame && anchor.host_time_ns > ordered.back().host_time_ns);

      if (rising && anchor.frame < frames) {
         ordered.push_back(anchor);
      }
   }

   const double nominal = sample_rate / 1.0e9;
   double measured = nominal;

   for (size_t index = 0; index < ordered.size(); index++) {
      const PSClipSoundAnchor &anchor = ordered[index];
      bool last = index + 1 == ordered.size();
      uint64_t end_frame = last ? frames : ordered[index + 1].frame;
      double stretch_frames = double(end_frame - anchor.frame);

      Stretch stretch;
      stretch.start_ns = nanoseconds_after(anchor.host_time_ns, origin_ns);
      stretch.first_frame = double(anchor.frame);
      stretch.frames_per_ns = measured;

      if (!last) {
         double next_start = nanoseconds_after(ordered[index + 1].host_time_ns, origin_ns);
         double measured_ns = next_start - stretch.start_ns;
         double nominal_ns = stretch_frames / nominal;
         bool follows_on = std::fabs(measured_ns - nominal_ns) <= kPSClipSoundSkipNs + nominal_ns * 1.0e-3;

         if (follows_on) {
            measured = stretch_frames / measured_ns;
            stretch.frames_per_ns = measured;
         }

         stretch.end_ns = std::min(next_start, stretch.start_ns + stretch_frames / stretch.frames_per_ns);
      } else {
         stretch.end_ns = stretch.start_ns + stretch_frames / stretch.frames_per_ns;
      }

      stretches_.push_back(stretch);
   }
}

double PSClipSoundTimeline::frame_at(double time_ns) const {
   auto after = std::upper_bound(stretches_.begin(), stretches_.end(), time_ns,
                                 [](double time, const Stretch &stretch) { return time < stretch.start_ns; });

   if (after == stretches_.begin()) {
      return -1.0;
   }

   const Stretch &stretch = *(after - 1);

   if (time_ns >= stretch.end_ns) {
      return -1.0;
   }

   return stretch.first_frame + (time_ns - stretch.start_ns) * stretch.frames_per_ns;
}

void ps_clip_sound_interpolate(const float *window, uint64_t window_first, uint64_t window_frames,
                               uint32_t channels, double position, float *out) {
   std::fill(out, out + channels, 0.0f);

   if (!(position >= 0.0) || channels == 0) {
      return;
   }

   double nearest = std::round(position);

   if (std::fabs(position - nearest) < 1.0e-6) {
      position = nearest;
   }

   double base = std::floor(position);
   double phase_position = (position - base) * double(kPhases);
   int phase = std::min(int(phase_position), kPhases - 1);
   float blend = float(phase_position - double(phase));
   const float *low = kernel().weights.data() + size_t(phase) * kTaps;
   const float *high = low + kTaps;
   int64_t first_frame = int64_t(base) - (kPSClipSoundHalfTaps - 1);
   int64_t window_end = int64_t(window_first + window_frames);

   for (int tap = 0; tap < kTaps; tap++) {
      int64_t frame = first_frame + tap;
      bool inside = frame >= int64_t(window_first) && frame < window_end;
      float weight = blend == 0.0f ? low[tap] : low[tap] + (high[tap] - low[tap]) * blend;

      if (!inside || weight == 0.0f) {
         continue;
      }

      const float *samples = window + size_t(frame - int64_t(window_first)) * channels;

      for (uint32_t channel = 0; channel < channels; channel++) {
         out[channel] += weight * samples[channel];
      }
   }
}

PSClipSoundReader::~PSClipSoundReader() {
   if (file_ >= 0) {
      close(file_);
   }
}

bool PSClipSoundReader::open(const fs::path &clip, uint64_t origin_ns, std::string &problem) {
   std::ifstream info_file(clip / kPSClipAudioInfoFile, std::ios::binary);

   if (!info_file) {
      problem = "the clip has no audio.json";

      return false;
   }

   std::string json((std::istreambuf_iterator<char>(info_file)), std::istreambuf_iterator<char>());
   PSClipSoundInfo info = ps_clip_parse_sound_info(json);

   if (info.report.state == PSClipAudioState::unknown) {
      problem = "audio.json could not be read";

      return false;
   }

   fs::path caf_path = clip / kPSClipAudioFile;
   int file = ::open(caf_path.c_str(), O_RDONLY | O_CLOEXEC);

   if (file < 0) {
      problem = info.report.problem.empty() ? "the clip has no audio.caf" : info.report.problem;

      return false;
   }

   struct stat status = {};
   std::vector<uint8_t> head(kHeadBytes);
   ssize_t head_bytes = fstat(file, &status) == 0 ? pread(file, head.data(), head.size(), 0) : -1;
   head.resize(head_bytes > 0 ? size_t(head_bytes) : 0);

   PSClipCaf caf = ps_clip_parse_caf(head, status.st_size > 0 ? uint64_t(status.st_size) : 0);
   PSClipSoundTimeline timeline(info.anchors, caf.sample_rate, caf.frames, origin_ns);

   if (!caf.valid || caf.frames == 0 || timeline.empty()) {
      problem = !caf.valid ? caf.problem
         : caf.frames == 0 ? "audio.caf holds no sound"
                           : "audio.json has no anchors to place the sound by";
      close(file);

      return false;
   }

   if (file_ >= 0) {
      close(file_);
   }

   file_ = file;
   caf_ = caf;
   timeline_ = timeline;
   window_.clear();
   window_first_ = 0;
   window_frames_ = 0;

   return true;
}

bool PSClipSoundReader::load_window(uint64_t first_frame, uint64_t last_frame) {
   bool held = first_frame >= window_first_ && last_frame <= window_first_ + window_frames_;

   if (held) {
      return true;
   }

   uint64_t frames = last_frame > first_frame ? last_frame - first_frame : 0;
   size_t bytes = size_t(frames) * caf_.channels * sizeof(float);
   off_t offset = off_t(caf_.data_offset + first_frame * caf_.channels * sizeof(float));

   window_.assign(size_t(frames) * caf_.channels, 0.0f);

   ssize_t read_bytes = bytes > 0 ? pread(file_, window_.data(), bytes, offset) : 0;
   uint64_t whole_frames = read_bytes > 0 ? uint64_t(read_bytes) / (caf_.channels * sizeof(float)) : 0;

   window_.resize(size_t(whole_frames) * caf_.channels);
   window_first_ = first_frame;
   window_frames_ = whole_frames;

   return whole_frames > 0;
}

void PSClipSoundReader::read(uint64_t first, size_t count, float *out) {
   std::fill(out, out + count * caf_.channels, 0.0f);

   if (file_ < 0 || count == 0) {
      return;
   }

   const double ns_per_frame = 1.0e9 / caf_.sample_rate;
   std::vector<double> positions(count);
   double lowest = std::numeric_limits<double>::infinity();
   double highest = -1.0;

   for (size_t index = 0; index < count; index++) {
      double position = timeline_.frame_at(double(first + index) * ns_per_frame);
      positions[index] = position;

      if (position >= 0.0) {
         lowest = std::min(lowest, position);
         highest = std::max(highest, position);
      }
   }

   if (highest < 0.0) {
      return;
   }

   uint64_t lowest_frame = uint64_t(std::floor(lowest));
   uint64_t window_first = lowest_frame > kPSClipSoundHalfTaps ? lowest_frame - kPSClipSoundHalfTaps : 0;
   uint64_t window_last = std::min(caf_.frames, uint64_t(std::floor(highest)) + kPSClipSoundHalfTaps + 1);

   if (!load_window(window_first, window_last)) {
      return;
   }

   for (size_t index = 0; index < count; index++) {
      if (positions[index] >= 0.0) {
         ps_clip_sound_interpolate(window_.data(), window_first_, window_frames_, caf_.channels, positions[index],
                                   out + index * caf_.channels);
      }
   }
}
