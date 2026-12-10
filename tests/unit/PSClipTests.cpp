#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <unistd.h>
#include <utility>
#include <vector>

#include "PSClipFormat.h"
#include "PSClipSound.h"

// The recording folder format, read back the way prismshade-render and the launcher
// read it: the depth code, frames.bin and clip.json. Everything here runs on the CPU.

namespace fs = std::filesystem;

namespace {

int g_failures = 0;
fs::path g_scratch;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

void write_bytes(const fs::path &path, const std::vector<uint8_t> &bytes) {
   std::ofstream file(path, std::ios::binary | std::ios::trunc);
   file.write(reinterpret_cast<const char *>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
}

// Replaces the value after "key" in clip.json, however the file is spaced.
bool replace_value(std::string &json, const std::string &key, const std::string &value) {
   size_t found = json.find("\"" + key + "\"");

   if (found == std::string::npos) {
      return false;
   }

   size_t start = json.find_first_not_of(" :\n", found + key.size() + 2);
   size_t end = json.find_first_of(",}\n", start);

   if (start == std::string::npos || end == std::string::npos) {
      return false;
   }

   json.replace(start, end - start, value);

   return true;
}

bool same_frame(const PSClipFrame &left, const PSClipFrame &right) {
   bool same_time = left.host_time_ns == right.host_time_ns && left.index == right.index;
   bool same_drops = left.dropped_before == right.dropped_before;
   bool same_planes = left.near_plane == right.near_plane && left.far_plane == right.far_plane;

   return same_time && same_drops && same_planes && left.flags == right.flags;
}

PSClipFrame sample_frame(uint32_t index) {
   PSClipFrame frame;
   frame.host_time_ns = 987654321012345ull + uint64_t(index) * 16666667ull;
   frame.index = index;
   frame.dropped_before = index % 3;
   frame.near_plane = 0.1f;
   frame.far_plane = 3000.0f + float(index);
   frame.flags = kPSClipFrameReversedZ | (index % 2 == 0 ? kPSClipFrameDepthValid : 0u);

   return frame;
}

PSClipInfo sample_info() {
   PSClipInfo info;
   info.state = "complete";
   info.stop_reason = "stopped from the overlay";
   info.created = "2026-09-29T20:15:03-03:00";
   info.prismshade_version = "0.1.0 revision=2d437c0";
   info.roblox_version = "0.740.0.7400927";
   info.pid = 57840;
   info.width = 1856;
   info.height = 1080;
   info.depth_width = 1440;
   info.depth_height = 838;
   info.source_width = 2880;
   info.source_height = 1676;
   info.source_pixel_format = 80;
   info.frame_rate_cap = 60;
   info.start_host_time_ns = 987654321012345ull;
   info.frames = 3600;
   info.dropped_frames = 7;
   info.duration_ns = 60016666667ull;
   info.roblox_ui = false;
   info.audio = true;
   info.seed = 4000000123u;
   info.clip_planes = "settings";

   return info;
}

void test_depth_code_ends() {
   expect(ps_clip_depth_code(0.0f) == 0, "depth 0 takes the code for nothing drawn");
   expect(ps_clip_depth_code(-0.5f) == 0, "negative depth takes the code for nothing drawn");
   expect(ps_clip_depth_code(std::nanf("")) == 0, "NaN depth takes the code for nothing drawn");
   expect(ps_clip_depth_code(1.0f) == 65535, "depth 1 takes the top code");
   expect(ps_clip_depth_code(4.0f) == 65535, "depth above 1 keeps the top code");
   expect(ps_clip_depth_code(1.0e-9f) == 1, "depth below 2^-20 keeps code 1");
   expect(ps_clip_depth_from_code(0) == 0.0f, "the code for nothing drawn reads depth 0");
   expect(ps_clip_depth_from_code(65535) == 1.0f, "the top code reads depth 1");
}

void test_depth_code_precision() {
   float worst = 0.0f;
   uint16_t previous = 0;
   bool rises = true;

   // From code 1 up: depths below it keep code 1 and lose up to one more step.
   double lowest = -20.0 + 20.0 / 65535.0;

   for (int step = 0; step <= 200000; step++) {
      double exponent = lowest - lowest * double(step) / 200000.0;
      float depth = float(std::exp2(exponent));
      uint16_t code = ps_clip_depth_code(depth);
      float back = ps_clip_depth_from_code(code);

      worst = std::max(worst, std::fabs(back - depth) / depth);
      rises = rises && code >= previous;
      previous = code;
   }

   expect(rises, "codes rise with depth");
   expect(worst <= 1.1e-4f, "depth reads back within 0.011% (worst " + std::to_string(worst) + ")");
}

void test_frames_round_trip() {
   std::vector<uint8_t> bytes = ps_clip_frames_header();

   for (uint32_t index = 0; index < 3; index++) {
      ps_clip_append_frame(bytes, sample_frame(index));
   }

   expect(bytes.size() == kPSClipFramesHeaderSize + 3 * kPSClipFrameRecordSize,
          "frames.bin holds the header and three records");

   PSClipFramesRead read = ps_clip_parse_frames(bytes);
   bool all_same = read.frames.size() == 3;

   for (uint32_t index = 0; all_same && index < 3; index++) {
      all_same = same_frame(read.frames[index], sample_frame(index));
   }

   expect(read.valid, "frames.bin reads back: " + read.problem);
   expect(all_same, "every field of every record reads back");
   expect(read.trailing_bytes == 0, "a whole file leaves nothing over");
}

void test_frames_interrupted() {
   std::vector<uint8_t> bytes = ps_clip_frames_header();

   for (uint32_t index = 0; index < 3; index++) {
      ps_clip_append_frame(bytes, sample_frame(index));
   }

   bytes.resize(bytes.size() - 5);

   PSClipFramesRead read = ps_clip_parse_frames(bytes);

   expect(read.valid, "an interrupted frames.bin still reads");
   expect(read.frames.size() == 2, "it reads to the last whole record");
   expect(read.trailing_bytes == kPSClipFrameRecordSize - 5, "the cut record is reported");
}

void test_frames_other_files() {
   std::string text = "not a frames file at all";
   std::vector<uint8_t> other(text.begin(), text.end());

   expect(!ps_clip_parse_frames(other).valid, "a file without the header is refused");
   expect(!ps_clip_parse_frames({}).valid, "an empty file is refused");

   std::vector<uint8_t> small_records = ps_clip_frames_header();
   small_records[12] = 16;

   expect(!ps_clip_parse_frames(small_records).valid, "records shorter than known are refused");

   std::vector<uint8_t> later = ps_clip_frames_header();
   later[8] = 2;
   later[12] = 40;

   for (uint32_t index = 0; index < 2; index++) {
      std::vector<uint8_t> record;
      ps_clip_append_frame(record, sample_frame(index));
      record.resize(40, 0xAB);
      later.insert(later.end(), record.begin(), record.end());
   }

   PSClipFramesRead read = ps_clip_parse_frames(later);
   bool known_fields_read = read.frames.size() == 2 && same_frame(read.frames[1], sample_frame(1));

   expect(read.valid && known_fields_read, "a later version's longer records read their known fields");
}

void test_info_round_trip() {
   PSClipInfo info = sample_info();
   PSClipInfo back;
   std::string problem;

   expect(ps_clip_parse_info(ps_clip_info_json(info), back, problem), "clip.json reads back: " + problem);

   bool same_text = back.state == info.state && back.stop_reason == info.stop_reason
      && back.created == info.created && back.prismshade_version == info.prismshade_version
      && back.roblox_version == info.roblox_version && back.clip_planes == info.clip_planes;
   bool same_sizes = back.width == info.width && back.height == info.height
      && back.depth_width == info.depth_width && back.depth_height == info.depth_height
      && back.source_width == info.source_width && back.source_height == info.source_height
      && back.source_pixel_format == info.source_pixel_format;
   bool same_counts = back.pid == info.pid && back.frame_rate_cap == info.frame_rate_cap
      && back.start_host_time_ns == info.start_host_time_ns && back.frames == info.frames
      && back.dropped_frames == info.dropped_frames && back.duration_ns == info.duration_ns;
   bool same_choices = back.roblox_ui == info.roblox_ui && back.audio == info.audio
      && back.seed == info.seed;

   expect(same_text, "text fields read back");
   expect(same_sizes, "sizes and the pixel format read back");
   expect(same_counts, "times and counts read back");
   expect(same_choices, "the toggles and the seed read back");
}

void test_info_refusals() {
   PSClipInfo info;
   std::string problem;
   std::string json = ps_clip_info_json(sample_info());

   expect(!ps_clip_parse_info("not json", info, problem), "text that is not JSON is refused");
   expect(!ps_clip_parse_info("{}", info, problem), "JSON that is not a clip is refused");

   std::string newer = json;
   expect(replace_value(newer, "version", "2"), "clip.json names its version");
   problem.clear();
   expect(!ps_clip_parse_info(newer, info, problem), "a newer version is refused");
   expect(problem.find("newer") != std::string::npos, "the refusal says the clip is newer");

   std::string other_code = json;
   expect(replace_value(other_code, "code", "\"linear\""), "clip.json names the depth code");
   expect(!ps_clip_parse_info(other_code, info, problem), "an unknown depth code is refused");

   std::string no_depth = json;
   expect(replace_value(no_depth, "depthWidth", "0"), "clip.json gives the depth size");
   problem.clear();
   expect(!ps_clip_parse_info(no_depth, info, problem), "a clip without a depth size is refused");
   expect(problem.find("depth size") != std::string::npos, "the refusal names the depth size");

   std::string extra = json;
   extra.insert(1, "\"futureField\":{\"a\":[1,2]},");
   problem.clear();
   expect(ps_clip_parse_info(extra, info, problem), "fields added later are ignored: " + problem);
}

void test_open_clip() {
   fs::path folder = g_scratch / "Recording 2026-09-29 at 20.15.03.prismclip";
   std::error_code error;
   fs::create_directories(folder, error);

   PSClipInfo info = sample_info();
   info.state = "recording";
   info.frames = 0;
   std::string problem;

   expect(ps_clip_write_info(folder, info, problem), "clip.json is written: " + problem);
   expect(!fs::exists(folder / "clip.json.partial"), "no partial file is left behind");

   std::vector<uint8_t> bytes = ps_clip_frames_header();

   for (uint32_t index = 0; index < 4; index++) {
      ps_clip_append_frame(bytes, sample_frame(index));
   }

   bytes.resize(bytes.size() - 20);
   write_bytes(folder / kPSClipFramesFile, bytes);

   PSClip interrupted = ps_clip_open(folder);

   expect(interrupted.valid, "an interrupted clip opens: " + interrupted.problem);
   expect(interrupted.interrupted, "a clip still recording reads as interrupted");
   expect(interrupted.frames.size() == 3, "an interrupted clip runs to its last whole frame");

   info.state = "complete";
   info.frames = 3;
   expect(ps_clip_write_info(folder, info, problem), "clip.json is rewritten: " + problem);

   PSClip complete = ps_clip_open(folder);

   expect(complete.valid && !complete.interrupted, "a complete clip opens as complete");
   expect(!ps_clip_open(g_scratch / "missing.prismclip").valid, "a missing folder does not open");
}

void test_open_clip_with_times_going_back() {
   fs::path folder = g_scratch / "Recording 2026-09-30 at 09.00.00.prismclip";
   std::error_code error;
   fs::create_directories(folder, error);

   PSClipInfo info = sample_info();
   std::string problem;
   expect(ps_clip_write_info(folder, info, problem), "clip.json is written: " + problem);

   std::vector<uint8_t> bytes = ps_clip_frames_header();
   PSClipFrame earlier = sample_frame(1);
   earlier.host_time_ns = sample_frame(0).host_time_ns - 1;

   ps_clip_append_frame(bytes, sample_frame(0));
   ps_clip_append_frame(bytes, earlier);
   ps_clip_append_frame(bytes, sample_frame(2));
   write_bytes(folder / kPSClipFramesFile, bytes);

   PSClip clip = ps_clip_open(folder);
   expect(!clip.valid && clip.problem.find("back in time at record 1") != std::string::npos,
          "a clip whose frame times go back does not open: " + clip.problem);

   bytes = ps_clip_frames_header();
   PSClipFrame same_time = sample_frame(1);
   same_time.host_time_ns = sample_frame(0).host_time_ns;

   ps_clip_append_frame(bytes, sample_frame(0));
   ps_clip_append_frame(bytes, same_time);
   write_bytes(folder / kPSClipFramesFile, bytes);
   info.frames = 2;
   expect(ps_clip_write_info(folder, info, problem), "clip.json is rewritten: " + problem);

   PSClip repeated = ps_clip_open(folder);
   expect(repeated.valid, "two frames at the same time open: " + repeated.problem);
}

void test_output_size() {
   uint32_t width = 0;
   uint32_t height = 0;

   ps_clip_output_size(2880, 1676, 1080, width, height);
   expect(width == 1856 && height == 1080, "a 2880x1676 frame stores at 1856x1080");

   ps_clip_output_size(1280, 720, 1080, width, height);
   expect(width == 1280 && height == 720, "a frame under the cap keeps its size");

   ps_clip_output_size(4480, 2520, 0, width, height);
   expect(width == 4480 && height == 2520, "no cap keeps the presented size");

   ps_clip_output_size(1437, 893, 1080, width, height);
   expect(width == 1437 && height == 893, "an odd presented size is kept exactly");

   ps_clip_output_size(2875, 1797, 1080, width, height);
   expect(width == 1728 && height == 1080, "a capped width rounds to the nearest pixel");
}

void test_placement() {
   PSClipPlacement scaled = ps_clip_place(2880, 1676, 1856, 1080);
   bool fills = scaled.x == 0 && scaled.y == 0 && scaled.width == 1856 && scaled.height == 1080;

   expect(fills, "a frame of the recorded shape fills the stored frame");
   expect(scaled.taps == 2, "a 1.55 times smaller frame averages 2x2 samples");
   expect(std::fabs(scaled.step_x - 2880.0f / 1856.0f) < 1e-6f, "the step is presented over stored");

   PSClipPlacement same = ps_clip_place(1437, 893, 1437, 893);

   expect(same.width == 1437 && same.taps == 1 && same.step_x == 1.0f,
          "an unscaled frame takes one sample a pixel");

   PSClipPlacement narrower = ps_clip_place(1440, 1080, 1856, 1080);
   bool pillarboxed = narrower.x == 208 && narrower.y == 0 && narrower.width == 1440
      && narrower.height == 1080;

   expect(pillarboxed, "a narrower frame after a resize is centred at its own shape");

   PSClipPlacement smaller = ps_clip_place(960, 540, 1920, 1080);

   expect(smaller.width == 1920 && smaller.taps == 1, "a smaller frame is enlarged to fit");
   expect(ps_clip_place(0, 0, 1920, 1080).width == 0, "an empty frame places nothing");
}

void test_depth_size() {
   uint32_t width = 0;
   uint32_t height = 0;

   ps_clip_depth_size(1440, 900, 1728, 1080, width, height);
   expect(width == 1440 && height == 900, "depth smaller than the stored frame keeps its own size");

   ps_clip_depth_size(1437, 893, 1437, 893, width, height);
   expect(width == 1437 && height == 893, "depth the size of the stored frame keeps its size");

   ps_clip_depth_size(2880, 1800, 1728, 1080, width, height);
   expect(width == 1728 && height == 1080, "larger depth shrinks to the stored frame");

   ps_clip_depth_size(2880, 1200, 1728, 1080, width, height);
   expect(width == 1728 && height == 720, "larger depth of another shape keeps its shape");

   ps_clip_depth_size(0, 0, 1728, 1080, width, height);
   expect(width == 1728 && height == 1080, "unknown depth takes the stored frame's size");
}

void test_folder_name() {
   std::tm time = {};
   time.tm_year = 2026 - 1900;
   time.tm_mon = 8;
   time.tm_mday = 29;
   time.tm_hour = 20;
   time.tm_min = 15;
   time.tm_sec = 3;

   std::string name = ps_clip_folder_name(time);

   expect(name == "Recording 2026-09-29 at 20.15.03.prismclip", "folder name: " + name);
}

// audio.json as the launcher writes it while it records the game's sound.
void test_audio_report() {
   PSClipAudio recording = ps_clip_parse_audio(R"({
      "state": "recording",
      "file": "audio.caf",
      "sampleRate": 48000.0,
      "frames": 96000,
      "anchors": [{"frame": 0, "hostTimeNs": 12}]
   })");
   expect(recording.state == PSClipAudioState::recording, "a report while the sound arrives");
   expect(recording.problem.empty(), "a report with no problem gives none");

   PSClipAudio failed = ps_clip_parse_audio(R"({"state": "failed", "problem": "the tap stopped"})");
   expect(failed.state == PSClipAudioState::failed, "a failed report");
   expect(failed.problem == "the tap stopped", "a failed report says why");

   const std::pair<const char *, PSClipAudioState> states[] = {
      {"waiting", PSClipAudioState::waiting},
      {"starting", PSClipAudioState::starting},
      {"complete", PSClipAudioState::complete},
      {"unavailable", PSClipAudioState::unavailable},
   };

   for (const auto &[name, state] : states) {
      PSClipAudio read = ps_clip_parse_audio(std::string(R"({"state": ")") + name + "\"}");
      expect(read.state == state, std::string("the state ") + name);
   }

   expect(ps_clip_parse_audio(R"({"state": "paused"})").state == PSClipAudioState::unknown,
          "a state this build does not know");
   expect(ps_clip_parse_audio(R"({"state": "recor)").state == PSClipAudioState::unknown,
          "a report cut off while it was written");
   expect(ps_clip_parse_audio("[]").state == PSClipAudioState::unknown, "a report that is not an object");

   PSClipAudio mistyped = ps_clip_parse_audio(R"({"state": 3, "problem": 4})");
   expect(mistyped.state == PSClipAudioState::unknown && mistyped.problem.empty(), "fields of the wrong type");
}

void test_sound_info() {
   PSClipSoundInfo info = ps_clip_parse_sound_info(R"({
      "state": "complete",
      "file": "audio.caf",
      "sampleRate": 48000.0,
      "channels": 2,
      "sampleFormat": "float32",
      "frames": 96000,
      "peak": 0.5,
      "anchors": [
         {"frame": 0, "hostTimeNs": 1000000000},
         {"frame": 48000, "hostTimeNs": 2000000000}
      ]
   })");
   expect(info.report.state == PSClipAudioState::complete, "the sound's state");
   expect(info.sample_rate == 48000.0 && info.channels == 2 && info.sample_format == "float32",
          "the sound's format");
   expect(info.frames == 96000, "the frames written");
   expect(info.anchors.size() == 2 && info.anchors[1].frame == 48000 && info.anchors[1].host_time_ns == 2000000000ull,
          "the anchors in the order written");

   PSClipSoundInfo long_uptime = ps_clip_parse_sound_info(
      R"({"state": "recording", "anchors": [{"frame": 0, "hostTimeNs": 1152921504606846977}]})");
   expect(long_uptime.anchors.size() == 1 && long_uptime.anchors[0].host_time_ns == 1152921504606846977ull,
          "a host time keeps every digit");

   PSClipSoundInfo broken = ps_clip_parse_sound_info(
      R"({"state": "failed", "problem": "the tap stopped", "anchors": [{"frame": 0, "hostTimeNs": 5}, {"frame": "x"}]})");
   expect(broken.report.state == PSClipAudioState::failed && broken.report.problem == "the tap stopped",
          "a report with a bad anchor keeps its state and problem");
   expect(broken.anchors.empty(), "an unreadable anchor leaves none");

   PSClipSoundInfo cut = ps_clip_parse_sound_info(R"({"state": "comp)");
   expect(cut.report.state == PSClipAudioState::unknown && cut.anchors.empty(), "a report cut off while written");
}

void put_be32(std::vector<uint8_t> &bytes, uint32_t value) {
   for (int shift = 24; shift >= 0; shift -= 8) {
      bytes.push_back(uint8_t(value >> shift));
   }
}

void put_be64(std::vector<uint8_t> &bytes, uint64_t value) {
   for (int shift = 56; shift >= 0; shift -= 8) {
      bytes.push_back(uint8_t(value >> shift));
   }
}

// audio.caf as the launcher's caf.rs writes it: the data chunk's size left unknown
// while it records, and given once it stops.
std::vector<uint8_t> caf_bytes(double sample_rate, uint32_t channels, const std::vector<float> &samples,
                               bool finished) {
   std::vector<uint8_t> bytes = {'c', 'a', 'f', 'f', 0, 1, 0, 0};
   uint64_t rate_bits = 0;
   std::memcpy(&rate_bits, &sample_rate, sizeof(rate_bits));

   bytes.insert(bytes.end(), {'d', 'e', 's', 'c'});
   put_be64(bytes, 32);
   put_be64(bytes, rate_bits);
   bytes.insert(bytes.end(), {'l', 'p', 'c', 'm'});
   put_be32(bytes, 3);
   put_be32(bytes, channels * 4);
   put_be32(bytes, 1);
   put_be32(bytes, channels);
   put_be32(bytes, 32);

   bytes.insert(bytes.end(), {'d', 'a', 't', 'a'});
   put_be64(bytes, finished ? uint64_t(4 + samples.size() * 4) : ~uint64_t(0));
   put_be32(bytes, 0);

   for (float sample : samples) {
      uint8_t little[4];
      std::memcpy(little, &sample, sizeof(little));
      bytes.insert(bytes.end(), little, little + 4);
   }

   return bytes;
}

void test_caf_layout() {
   std::vector<float> samples = {0.1f, -0.1f, 0.2f, -0.2f, 0.3f, -0.3f};
   std::vector<uint8_t> recording = caf_bytes(48000.0, 2, samples, false);

   PSClipCaf open_file = ps_clip_parse_caf(recording, recording.size());
   expect(open_file.valid, "a file still being written: " + open_file.problem);
   expect(open_file.sample_rate == 48000.0 && open_file.channels == 2, "its rate and channels");
   expect(open_file.data_offset == 68 && open_file.frames == 3, "its samples start after the edit count, three frames");

   std::vector<uint8_t> cut = recording;
   cut.resize(cut.size() - 5);
   expect(ps_clip_parse_caf(cut, cut.size()).frames == 2, "a file cut off mid-frame counts its whole frames");

   std::vector<uint8_t> head(recording.begin(), recording.begin() + 68);
   expect(ps_clip_parse_caf(head, recording.size()).frames == 3, "the header and the file's size are enough");

   std::vector<uint8_t> finished = caf_bytes(44100.0, 1, samples, true);
   finished.insert(finished.end(), {'f', 'r', 'e', 'e', 0, 0, 0, 0, 0, 0, 0, 0});
   PSClipCaf closed = ps_clip_parse_caf(finished, finished.size());
   expect(closed.valid && closed.channels == 1 && closed.frames == 6,
          "a finished file counts the frames its data chunk gives, not what follows it");

   std::vector<uint8_t> integers = recording;
   integers[35] = 2;
   PSClipCaf refused = ps_clip_parse_caf(integers, integers.size());
   expect(!refused.valid && refused.problem.find("32-bit float") != std::string::npos,
          "samples other than 32-bit float are refused: " + refused.problem);

   std::vector<uint8_t> short_header(recording.begin(), recording.begin() + 30);
   expect(!ps_clip_parse_caf(short_header, short_header.size()).valid, "a header cut short");

   std::vector<uint8_t> not_caf = recording;
   not_caf[0] = 'X';
   expect(!ps_clip_parse_caf(not_caf, not_caf.size()).valid, "a file that is not CAF");
}

bool near_frame(double value, double expected) {
   return std::fabs(value - expected) < 1.0e-6;
}

void test_sound_timeline() {
   const uint64_t origin = 5000000000ull;
   const uint64_t second = 1000000000ull;

   PSClipSoundTimeline steady({{0, origin}, {48000, origin + second}, {96000, origin + 2 * second}}, 48000.0, 120000,
                              origin);
   expect(near_frame(steady.frame_at(0.0), 0.0) && near_frame(steady.frame_at(0.5e9), 24000.0),
          "anchors that agree with the rate give it");
   expect(near_frame(steady.frame_at(2.25e9), 108000.0), "past the last anchor the sound runs on to its last frame");
   expect(steady.frame_at(-1.0) < 0.0, "before the first anchor nothing was recorded");
   expect(steady.frame_at(2.5e9 + 1.0e6) < 0.0, "after the last frame nothing was recorded");

   PSClipSoundTimeline drifting({{0, origin}, {48000, origin + 1000100000ull}, {96000, origin + 2000200000ull}},
                                48000.0, 100800, origin);
   expect(near_frame(drifting.frame_at(1000100000.0), 48000.0) && near_frame(drifting.frame_at(500050000.0), 24000.0),
          "between anchors the sound follows its own clock, 100 ppm slow");
   expect(near_frame(drifting.frame_at(2000200000.0 + 50005000.0), 98400.0),
          "after the last anchor it keeps the last rate measured");

   PSClipSoundTimeline skipping({{0, origin}, {48000, origin + second}, {72000, origin + 2 * second}}, 48000.0, 96000,
                                origin);
   expect(near_frame(skipping.frame_at(1.25e9), 60000.0), "sound before a skip keeps the rate");
   expect(skipping.frame_at(1.75e9) < 0.0, "the skipped time is silent");
   expect(near_frame(skipping.frame_at(2.0e9), 72000.0) && near_frame(skipping.frame_at(2.25e9), 84000.0),
          "the sound after a skip starts at its anchor");

   PSClipSoundTimeline later({{0, origin}, {48000, origin + second}}, 48000.0, 96000, origin + second / 2);
   expect(near_frame(later.frame_at(0.0), 24000.0) && later.frame_at(-0.6e9) < 0.0, "times count from the origin");

   PSClipSoundTimeline unordered({{0, origin}, {48000, origin + second}, {24000, origin + 3 * second}}, 48000.0, 96000,
                                 origin);
   expect(near_frame(unordered.frame_at(1.5e9), 72000.0), "an anchor out of order is passed over");

   PSClipSoundTimeline none({}, 48000.0, 1000, origin);
   expect(none.empty() && none.frame_at(0.0) < 0.0, "no anchors place nothing");
}

void test_sound_interpolation() {
   std::vector<float> stereo(200 * 2);

   for (size_t frame = 0; frame < 200; frame++) {
      stereo[frame * 2] = float(frame) * 0.001f;
      stereo[frame * 2 + 1] = -float(frame) * 0.001f;
   }

   float out[2] = {};
   ps_clip_sound_interpolate(stereo.data(), 100, 200, 2, 150.0, out);
   expect(out[0] == stereo[100] && out[1] == stereo[101], "a whole-frame position reads that frame exactly");

   ps_clip_sound_interpolate(stereo.data(), 100, 200, 2, 150.0 + 1.0e-9, out);
   expect(out[0] == stereo[100], "a position a hair off a frame reads that frame");

   ps_clip_sound_interpolate(stereo.data(), 100, 200, 2, 50.0, out);
   expect(out[0] == 0.0f && out[1] == 0.0f, "frames outside the window are silent");

   const double rate = 48000.0;
   const double pi = std::acos(-1.0);
   std::vector<float> tone(4800);

   for (size_t frame = 0; frame < tone.size(); frame++) {
      tone[frame] = float(0.5 * std::sin(2.0 * pi * 1000.0 * double(frame) / rate));
   }

   double worst = 0.0;

   for (int step = 0; step < 1000; step++) {
      double position = 1000.37 + double(step) * 1.00005;
      float value = 0.0f;
      ps_clip_sound_interpolate(tone.data(), 0, tone.size(), 1, position, &value);
      worst = std::max(worst, std::fabs(double(value) - 0.5 * std::sin(2.0 * pi * 1000.0 * position / rate)));
   }

   expect(worst < 1.0e-3, "a 1 kHz tone read between frames stays within -66 dB (" + std::to_string(worst) + ")");
}

void test_sound_reader() {
   fs::path clip = g_scratch / "Sound.prismclip";
   fs::create_directories(clip);

   const uint64_t origin = 7000000000ull;
   std::vector<float> samples(48000 * 2);

   for (size_t frame = 0; frame < 48000; frame++) {
      samples[frame * 2] = float(frame) * 1.0e-5f;
      samples[frame * 2 + 1] = -float(frame) * 1.0e-5f;
   }

   write_bytes(clip / kPSClipAudioFile, caf_bytes(48000.0, 2, samples, false));
   std::ofstream(clip / kPSClipAudioInfoFile)
      << R"({"state": "recording", "sampleRate": 48000.0, "channels": 2, "sampleFormat": "float32", )"
      << R"("frames": 48000, "anchors": [{"frame": 0, "hostTimeNs": 7000000000}, )"
      << R"({"frame": 24000, "hostTimeNs": 7500000000}]})";

   PSClipSoundReader reader;
   std::string problem;
   expect(reader.open(clip, origin, problem), "a clip's sound opens: " + problem);
   expect(reader.sample_rate() == 48000.0 && reader.channels() == 2, "at the file's rate and channels");

   std::vector<float> out(1000 * 2);
   reader.read(100, 1000, out.data());
   expect(out[0] == samples[200] && out[1999] == samples[1099 * 2 + 1],
          "at the anchors' own rate, output frames are the file's frames");

   PSClipSoundReader early;
   std::vector<float> lead(5000 * 2);
   expect(early.open(clip, origin - 100000000ull, problem), "the sound opens with an origin before it");
   early.read(0, 5000, lead.data());
   bool silent_before = std::all_of(lead.begin(), lead.begin() + 4800 * 2, [](float value) { return value == 0.0f; });
   expect(silent_before && lead[4801 * 2] == samples[2], "a tenth of a second of silence, then the sound");

   PSClipSoundReader missing;
   expect(!missing.open(g_scratch / "None.prismclip", origin, problem) && !problem.empty(),
          "a clip without sound says so: " + problem);
}

}  // namespace

int main() {
   g_scratch = fs::temp_directory_path() / ("ps_clip_unit_" + std::to_string(getpid()));
   std::error_code error;
   fs::create_directories(g_scratch, error);

   test_depth_code_ends();
   test_depth_code_precision();
   test_frames_round_trip();
   test_frames_interrupted();
   test_frames_other_files();
   test_info_round_trip();
   test_info_refusals();
   test_open_clip();
   test_open_clip_with_times_going_back();
   test_output_size();
   test_placement();
   test_depth_size();
   test_folder_name();
   test_audio_report();
   test_sound_info();
   test_caf_layout();
   test_sound_timeline();
   test_sound_interpolation();
   test_sound_reader();

   fs::remove_all(g_scratch, error);

   if (g_failures != 0) {
      std::fprintf(stderr, "%d clip unit test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("Clip unit tests passed\n");

   return 0;
}
