#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cfloat>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <string>
#include <thread>
#include <vector>

#include "PSClipFormat.h"
#include "PSExportWriter.h"

// Exports a synthetic recording with prismshade-render as the launcher will and reads the
// videos back: a pass-through export is the recording within codec error and, before
// encoding, exactly the decoded recording; the same export twice gives the same frames;
// effects that keep history start from nothing; a trimmed export warms up into the frames
// the whole export has there; effects get each frame's depth, clock and frame number; the
// rate, size and codec follow the request, and a smaller export is the recording scaled
// in place; an interrupted recording exports what its movies hold; a cancelled export
// leaves nothing behind, also when the writer is stopped while it finishes; and the
// game's sound lands on the frame it was heard with, through a clock that drifts from the
// host's. A poster is the recorded frame asked for, a third of the way through by
// default. Needs a Metal device and the video encoders; takes a few seconds.

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

extern char **environ;

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

std::string number(double value, int decimals = 2) {
   char text[64];
   snprintf(text, sizeof(text), "%.*f", decimals, value);

   return text;
}

constexpr uint32_t kWidth = 320;
constexpr uint32_t kHeight = 180;
constexpr uint32_t kFrames = 60;
constexpr uint32_t kFps = 30;
constexpr uint32_t kFlashFrame = 30;
constexpr uint32_t kFrameWithoutDepth = 45;
constexpr uint64_t kBaseNs = 50000000000ull;

// The clock view puts a frame at 4 grey levels, so a wrong frame is off by 4. The encoder
// in an x86_64 process, measured through Rosetta, leaves up to 2 levels where arm64 leaves
// 1.3; the frames it is given are identical, as the digest checks show.
#if defined(__x86_64__)
constexpr double kClockTolerance = 2.5;
#else
constexpr double kClockTolerance = 1.5;
#endif
constexpr uint64_t kIntervalNs = 33333333ull;
constexpr double kSampleRate = 48000.0;
constexpr uint32_t kChannels = 2;
constexpr uint64_t kSoundStartNs = kBaseNs + 250000000ull;
constexpr double kSoundClockScale = 1.0001;  // the sound's clock runs 100 ppm slow
constexpr size_t kBurstFrames = 480;
constexpr double kBurstHz = 1000.0;

uint64_t frame_time_ns(uint32_t index) {
   return kBaseNs + uint64_t(index) * kIntervalNs;
}

// Reversed-Z depth: near at the top, far at the bottom, the same across each row.
float depth_at(uint32_t y) {
   return 0.05f + 0.9f * (1.0f - float(y) / float(kHeight - 1));
}

// Smooth gradients and a square moving 4 pixels a frame, with one white frame.
void color_at(uint32_t x, uint32_t y, uint32_t index, uint8_t bgra[4]) {
   bool flash = index == kFlashFrame;
   bool in_square = x >= 20 + index * 4 && x < 60 + index * 4 && y >= 70 && y < 110;

   bgra[0] = flash ? 255 : in_square ? 64 : 128;
   bgra[1] = flash ? 255 : in_square ? 64 : uint8_t(40 + y);
   bgra[2] = flash ? 255 : in_square ? 200 : uint8_t(30 + (x * 180) / kWidth);
   bgra[3] = 255;
}

void tag_colors(CVPixelBufferRef buffer) {
   CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                         kCVAttachmentMode_ShouldPropagate);
   CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
                         kCVAttachmentMode_ShouldPropagate);
   CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                         kCVAttachmentMode_ShouldPropagate);
}

// A movie as the recorder writes one: ProRes 4444 from 16-bit RGBA, times in host
// nanoseconds after the first frame.
bool write_movie(const fs::path &path, uint32_t frames, bool depth) {
   NSError *error = nil;
   AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:@(path.c_str())]
                                                    fileType:AVFileTypeQuickTimeMovie
                                                       error:&error];
   NSDictionary *settings = @{
      AVVideoCodecKey: AVVideoCodecTypeAppleProRes4444,
      AVVideoWidthKey: @(kWidth),
      AVVideoHeightKey: @(kHeight),
   };
   AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                  outputSettings:settings];
   input.expectsMediaDataInRealTime = NO;
   input.mediaTimeScale = 60000;

   AVAssetWriterInputPixelBufferAdaptor *adaptor =
      [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                       sourcePixelBufferAttributes:nil];

   if (writer == nil || ![writer canAddInput:input]) {
      return false;
   }

   [writer addInput:input];

   if (![writer startWriting]) {
      return false;
   }

   [writer startSessionAtSourceTime:kCMTimeZero];

   for (uint32_t index = 0; index < frames; index++) {
      CVPixelBufferRef buffer = nullptr;
      CVPixelBufferCreate(kCFAllocatorDefault, kWidth, kHeight, kCVPixelFormatType_64RGBALE, nullptr, &buffer);
      CVPixelBufferLockBaseAddress(buffer, 0);

      auto *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
      size_t stride = CVPixelBufferGetBytesPerRow(buffer);

      for (uint32_t y = 0; y < kHeight; y++) {
         auto *row = reinterpret_cast<uint16_t *>(base + y * stride);

         for (uint32_t x = 0; x < kWidth; x++) {
            uint8_t bgra[4];
            color_at(x, y, index, bgra);

            bool has_depth = index != kFrameWithoutDepth;
            row[x * 4 + 0] = depth ? 0 : uint16_t(bgra[2] * 257);
            row[x * 4 + 1] = depth ? 0 : uint16_t(bgra[1] * 257);
            row[x * 4 + 2] = depth ? 0 : uint16_t(bgra[0] * 257);
            row[x * 4 + 3] = depth ? (has_depth ? ps_clip_depth_code(depth_at(y)) : 0) : 65535;
         }
      }

      CVPixelBufferUnlockBaseAddress(buffer, 0);
      tag_colors(buffer);

      while (!input.readyForMoreMediaData) {
         std::this_thread::sleep_for(std::chrono::milliseconds(1));
      }

      CMTime time = CMTimeMake(int64_t(frame_time_ns(index) - kBaseNs), 1000000000);
      bool appended = [adaptor appendPixelBuffer:buffer withPresentationTime:time];
      CVPixelBufferRelease(buffer);

      if (!appended) {
         return false;
      }
   }

   [input markAsFinished];

   dispatch_semaphore_t done = dispatch_semaphore_create(0);
   [writer finishWritingWithCompletionHandler:^{
      dispatch_semaphore_signal(done);
   }];
   dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

   return writer.status == AVAssetWriterStatusCompleted;
}

void write_text(const fs::path &path, const std::string &text) {
   std::ofstream(path, std::ios::binary | std::ios::trunc) << text;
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

// The sound's frame, on its own drifting clock, that was heard at `host_ns`.
double sound_frame_at(uint64_t host_ns) {
   return double(host_ns - kSoundStartNs) * kSampleRate / 1.0e9 / kSoundClockScale;
}

// audio.caf and audio.json as the launcher writes them: silence from a quarter of a
// second after the first frame, with a 1 kHz burst where the white frame was presented,
// and anchors each second of sound on a clock 100 ppm slow.
void write_sound(const fs::path &clip) {
   const uint64_t frames = 96000;
   const double pi = std::acos(-1.0);
   size_t burst_start = size_t(std::llround(sound_frame_at(frame_time_ns(kFlashFrame))));
   std::vector<uint8_t> bytes = {'c', 'a', 'f', 'f', 0, 1, 0, 0};
   uint64_t rate_bits = 0;
   std::memcpy(&rate_bits, &kSampleRate, sizeof(rate_bits));

   bytes.insert(bytes.end(), {'d', 'e', 's', 'c'});
   put_be64(bytes, 32);
   put_be64(bytes, rate_bits);
   bytes.insert(bytes.end(), {'l', 'p', 'c', 'm'});
   put_be32(bytes, 3);
   put_be32(bytes, kChannels * 4);
   put_be32(bytes, 1);
   put_be32(bytes, kChannels);
   put_be32(bytes, 32);
   bytes.insert(bytes.end(), {'d', 'a', 't', 'a'});
   put_be64(bytes, 4 + frames * kChannels * 4);
   put_be32(bytes, 0);

   for (uint64_t frame = 0; frame < frames; frame++) {
      bool in_burst = frame >= burst_start && frame < burst_start + kBurstFrames;
      float value = in_burst ? float(0.5 * std::sin(2.0 * pi * kBurstHz * double(frame - burst_start) / kSampleRate))
                             : 0.0f;

      for (uint32_t channel = 0; channel < kChannels; channel++) {
         uint8_t little[4];
         std::memcpy(little, &value, sizeof(little));
         bytes.insert(bytes.end(), little, little + 4);
      }
   }

   std::ofstream(clip / kPSClipAudioFile, std::ios::binary | std::ios::trunc)
      .write(reinterpret_cast<const char *>(bytes.data()), std::streamsize(bytes.size()));

   std::string anchors;

   for (uint64_t second = 0; second * 48000 < frames; second++) {
      uint64_t host = kSoundStartNs + uint64_t(std::llround(double(second) * 1.0e9 * kSoundClockScale));
      anchors += (anchors.empty() ? "" : ", ") + std::string("{\"frame\": ") + std::to_string(second * 48000) +
         ", \"hostTimeNs\": " + std::to_string(host) + "}";
   }

   std::string info = "{\"state\": \"complete\", \"file\": \"audio.caf\", \"sampleRate\": 48000.0, "
                      "\"channels\": 2, \"sampleFormat\": \"float32\", \"frames\": 96000, "
                      "\"peak\": 0.5, \"anchors\": [" + anchors + "]}\n";
   write_text(clip / kPSClipAudioInfoFile, info);
}

bool write_clip(const fs::path &clip, uint32_t frames) {
   fs::create_directories(clip);

   PSClipInfo info;
   info.state = "complete";
   info.stop_reason = "stopped from the overlay";
   info.created = "2026-09-30T09:00:00-05:00";
   info.width = kWidth;
   info.height = kHeight;
   info.depth_width = kWidth;
   info.depth_height = kHeight;
   info.source_width = kWidth;
   info.source_height = kHeight;
   info.source_pixel_format = 80;
   info.frame_rate_cap = kFps;
   info.start_host_time_ns = kBaseNs;
   info.frames = frames;
   info.duration_ns = uint64_t(frames) * kIntervalNs;
   info.audio = true;
   info.seed = 1234;

   std::vector<uint8_t> records = ps_clip_frames_header();

   for (uint32_t index = 0; index < frames; index++) {
      PSClipFrame frame;
      frame.host_time_ns = frame_time_ns(index);
      frame.index = index;
      frame.near_plane = 0.5f;
      frame.far_plane = 500.0f;
      frame.flags = kPSClipFrameReversedZ | (index != kFrameWithoutDepth ? kPSClipFrameDepthValid : 0u);
      ps_clip_append_frame(records, frame);
   }

   std::ofstream(clip / kPSClipFramesFile, std::ios::binary | std::ios::trunc)
      .write(reinterpret_cast<const char *>(records.data()), std::streamsize(records.size()));

   std::string problem;
   bool written = ps_clip_write_info(clip, info, problem) && write_movie(clip / kPSClipColorFile, frames, false)
      && write_movie(clip / kPSClipDepthFile, frames, true);

   if (written) {
      write_sound(clip);
   }

   return written;
}

struct Run {
   int status = -1;  // the exit code, or 128 plus the signal that ended it
   std::string out;
   std::string err;
};

std::string read_text(const fs::path &path) {
   std::ifstream file(path, std::ios::binary);

   return std::string((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
}

fs::path g_scratch;
fs::path g_tool;

std::vector<std::string> render_environment() {
   std::vector<std::string> variables;

   for (char **entry = environ; *entry != nullptr; entry++) {
      std::string variable = *entry;
      bool replaced = variable.rfind("HOME=", 0) == 0 || variable.rfind("PS_FX_EFFECT_PATHS=", 0) == 0;

      if (!replaced) {
         variables.push_back(variable);
      }
   }

   variables.push_back("HOME=" + (g_scratch / "home").string());
   variables.push_back("PS_FX_EFFECT_PATHS=" + (g_scratch / "effects").string() + "/**");

   return variables;
}

// With `in`, the renderer reads that file as its stdin.
pid_t spawn_render(const std::vector<std::string> &arguments, const fs::path &out, const fs::path &err,
                   const fs::path &in = {}) {
   std::vector<std::string> all = {g_tool.string()};
   all.insert(all.end(), arguments.begin(), arguments.end());

   std::vector<char *> argv;

   for (std::string &argument : all) {
      argv.push_back(argument.data());
   }

   argv.push_back(nullptr);

   std::vector<std::string> variables = render_environment();
   std::vector<char *> envp;

   for (std::string &variable : variables) {
      envp.push_back(variable.data());
   }

   envp.push_back(nullptr);

   posix_spawn_file_actions_t actions;
   posix_spawn_file_actions_init(&actions);
   posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, out.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
   posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, err.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);

   if (!in.empty()) {
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, in.c_str(), O_RDONLY, 0);
   }

   pid_t pid = -1;
   int spawned = posix_spawn(&pid, g_tool.c_str(), &actions, nullptr, argv.data(), envp.data());
   posix_spawn_file_actions_destroy(&actions);

   return spawned == 0 ? pid : -1;
}

int wait_status(pid_t pid) {
   int status = 0;

   if (pid < 0 || waitpid(pid, &status, 0) != pid) {
      return -1;
   }

   return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

Run run_render(const std::vector<std::string> &arguments, const fs::path &in = {}) {
   fs::path out = g_scratch / "render.out";
   fs::path err = g_scratch / "render.err";
   Run run;
   run.status = wait_status(spawn_render(arguments, out, err, in));
   run.out = read_text(out);
   run.err = read_text(err);

   if (run.status != 0) {
      std::printf("prismshade-render exited %d:\n%s%s", run.status, run.out.c_str(), run.err.c_str());
   }

   return run;
}

std::string line_value(const std::string &text, const std::string &prefix) {
   size_t found = text.find("\n" + prefix);
   size_t start = found != std::string::npos ? found + 1 : text.rfind(prefix, 0) == 0 ? 0 : std::string::npos;

   if (start == std::string::npos) {
      return "";
   }

   size_t end = text.find('\n', start);

   size_t length = end == std::string::npos ? std::string::npos : end - start - prefix.size();

   return text.substr(start + prefix.size(), length);
}

struct Video {
   uint32_t width = 0;
   uint32_t height = 0;
   FourCharCode codec = 0;
   std::vector<std::vector<uint8_t>> frames;  // BGRA, tightly packed
   std::vector<double> times;
   std::vector<float> sound;  // interleaved stereo at 48 kHz
   double sound_seconds = 0.0;
};

// Decodes every frame as 8-bit BGRA, as prismshade-render reads color.mov, and the sound
// as float samples.
// The recording itself is read at 16 bits and rounded, as prismshade-render reads it.
Video decode(const fs::path &path, bool rounded_from_16_bits = false) {
   Video video;
   AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(path.c_str())] options:nil];
   AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
   AVAssetTrack *sound_track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
   NSError *error = nil;
   AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];

   if (track == nil || reader == nil) {
      return video;
   }

   CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
   video.codec = format != nullptr ? CMFormatDescriptionGetMediaSubType(format) : 0;

   OSType pixel_format = rounded_from_16_bits ? kCVPixelFormatType_64RGBALE : kCVPixelFormatType_32BGRA;
   NSDictionary *pixels = @{(id)kCVPixelBufferPixelFormatTypeKey: @(pixel_format)};
   AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track
                                                                                  outputSettings:pixels];
   [reader addOutput:output];

   AVAssetReaderTrackOutput *sound_output = nil;

   if (sound_track != nil) {
      NSDictionary *samples = @{
         AVFormatIDKey: @(kAudioFormatLinearPCM),
         AVSampleRateKey: @(kSampleRate),
         AVNumberOfChannelsKey: @(kChannels),
         AVLinearPCMBitDepthKey: @32,
         AVLinearPCMIsFloatKey: @YES,
         AVLinearPCMIsNonInterleaved: @NO,
         AVLinearPCMIsBigEndianKey: @NO,
      };
      sound_output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:sound_track outputSettings:samples];
      [reader addOutput:sound_output];
      video.sound_seconds = CMTimeGetSeconds(sound_track.timeRange.duration);
   }

   if (![reader startReading]) {
      return video;
   }

   while (CMSampleBufferRef sample = [output copyNextSampleBuffer]) {
      CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);

      if (buffer != nullptr) {
         CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
         video.width = uint32_t(CVPixelBufferGetWidth(buffer));
         video.height = uint32_t(CVPixelBufferGetHeight(buffer));

         const auto *base = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
         size_t stride = CVPixelBufferGetBytesPerRow(buffer);
         std::vector<uint8_t> frame(size_t(video.width) * video.height * 4);

         for (uint32_t y = 0; y < video.height && !rounded_from_16_bits; y++) {
            std::memcpy(frame.data() + size_t(y) * video.width * 4, base + y * stride, size_t(video.width) * 4);
         }

         for (uint32_t y = 0; y < video.height && rounded_from_16_bits; y++) {
            const auto *rgba = reinterpret_cast<const uint16_t *>(base + y * stride);
            uint8_t *bgra = frame.data() + size_t(y) * video.width * 4;

            for (uint32_t x = 0; x < video.width; x++) {
               static const int kBgraFromRgba[4] = {2, 1, 0, 3};

               for (int channel = 0; channel < 4; channel++) {
                  uint32_t level = rgba[x * 4 + uint32_t(kBgraFromRgba[channel])];
                  bgra[x * 4 + uint32_t(channel)] = uint8_t((level * 255u + 32767u) / 65535u);
               }
            }
         }

         CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
         video.frames.push_back(std::move(frame));
         video.times.push_back(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)));
      }

      CFRelease(sample);
   }

   while (CMSampleBufferRef sample = sound_output != nil ? [sound_output copyNextSampleBuffer] : nullptr) {
      CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
      size_t length = block != nullptr ? CMBlockBufferGetDataLength(block) : 0;
      std::vector<float> chunk(length / sizeof(float));

      if (length > 0) {
         CMBlockBufferCopyDataBytes(block, 0, chunk.size() * sizeof(float), chunk.data());
      }

      video.sound.insert(video.sound.end(), chunk.begin(), chunk.end());
      CFRelease(sample);
   }

   return video;
}

// FNV-1a over 8-byte words of each row, as prismshade-render's --digest.
uint64_t digest_frames(const std::vector<std::vector<uint8_t>> &frames, const std::vector<size_t> &order) {
   uint64_t hash = 14695981039346656037ull;

   for (size_t index : order) {
      const std::vector<uint8_t> &frame = frames[index];

      for (size_t offset = 0; offset + 8 <= frame.size(); offset += 8) {
         uint64_t word = 0;
         std::memcpy(&word, frame.data() + offset, sizeof(word));
         hash = (hash ^ word) * 1099511628211ull;
      }
   }

   return hash;
}

double mean_difference(const std::vector<uint8_t> &left, const std::vector<uint8_t> &right, double right_scale = 1.0) {
   if (left.size() != right.size() || left.empty()) {
      return 1.0e9;
   }

   double sum = 0.0;
   size_t count = 0;

   for (size_t index = 0; index < left.size(); index++) {
      if (index % 4 == 3) {
         continue;
      }

      sum += std::fabs(double(left[index]) - double(right[index]) * right_scale);
      count++;
   }

   return sum / double(count);
}

double psnr(const std::vector<uint8_t> &left, const std::vector<uint8_t> &right) {
   double squared = 0.0;
   size_t count = 0;

   for (size_t index = 0; index < left.size() && index < right.size(); index++) {
      if (index % 4 == 3) {
         continue;
      }

      double difference = double(left[index]) - double(right[index]);
      squared += difference * difference;
      count++;
   }

   double mean = count > 0 ? squared / double(count) : 0.0;

   return mean > 0.0 ? 10.0 * std::log10(255.0 * 255.0 / mean) : 99.0;
}

// The root mean square difference over the rows above the moving square, where the
// picture is smooth, so it measures colour values rather than edges.
double smooth_rms(const std::vector<uint8_t> &left, const std::vector<uint8_t> &right) {
   if (left.size() != right.size() || left.size() != size_t(kWidth) * kHeight * 4) {
      return 1.0e9;
   }

   double squared = 0.0;
   size_t count = 0;

   for (uint32_t y = 8; y < 60; y++) {
      for (uint32_t x = 8; x < kWidth - 8; x++) {
         for (size_t channel = 0; channel < 3; channel++) {
            size_t index = (size_t(y) * kWidth + x) * 4 + channel;
            double difference = double(left[index]) - double(right[index]);
            squared += difference * difference;
            count++;
         }
      }
   }

   return std::sqrt(squared / double(count));
}

// A recorded frame at half size, each pixel the mean of the four it covers.
std::vector<uint8_t> half_size(const std::vector<uint8_t> &frame) {
   std::vector<uint8_t> half(size_t(kWidth / 2) * (kHeight / 2) * 4);

   for (uint32_t y = 0; y < kHeight / 2; y++) {
      for (uint32_t x = 0; x < kWidth / 2; x++) {
         for (size_t channel = 0; channel < 4; channel++) {
            unsigned sum = 0;

            for (uint32_t corner = 0; corner < 4; corner++) {
               uint32_t source_x = x * 2 + (corner & 1);
               uint32_t source_y = y * 2 + (corner >> 1);
               sum += frame[(size_t(source_y) * kWidth + source_x) * 4 + channel];
            }

            half[(size_t(y) * (kWidth / 2) + x) * 4 + channel] = uint8_t((sum + 2) / 4);
         }
      }
   }

   return half;
}

double channel_mean(const std::vector<uint8_t> &frame, int channel) {
   double sum = 0.0;

   for (size_t index = size_t(channel); index < frame.size(); index += 4) {
      sum += frame[index];
   }

   return sum / double(frame.size() / 4);
}

uint8_t pixel(const Video &video, size_t frame, uint32_t x, uint32_t y, int channel) {
   return video.frames[frame][(size_t(y) * video.width + x) * 4 + size_t(channel)];
}

// Where the 1 kHz burst starts in the left channel, in seconds, by correlation with
// the burst itself around `expected`.
double burst_seconds(const Video &video, double expected) {
   const double pi = std::acos(-1.0);
   long center = long(std::llround(expected * kSampleRate));
   long best_start = -1;
   double best = -1.0;

   for (long start = std::max(0L, center - 4800); start <= center + 4800; start++) {
      double sum = 0.0;

      for (size_t frame = 0; frame < kBurstFrames; frame++) {
         size_t sample = (size_t(start) + frame) * kChannels;

         if (sample < video.sound.size()) {
            sum += video.sound[sample] * std::sin(2.0 * pi * kBurstHz * double(frame) / kSampleRate);
         }
      }

      if (sum > best) {
         best = sum;
         best_start = start;
      }
   }

   return best_start < 0 ? -1.0 : double(best_start) / kSampleRate;
}

float loudest(const Video &video, double from_seconds, double to_seconds) {
   size_t first = size_t(std::max(0.0, from_seconds) * kSampleRate) * kChannels;
   size_t last = std::min(video.sound.size(), size_t(to_seconds * kSampleRate) * kChannels);
   float peak = 0.0f;

   for (size_t index = first; index < last; index++) {
      peak = std::max(peak, std::fabs(video.sound[index]));
   }

   return peak;
}

// Every recorded frame decoded as the export reads it.
Video g_recording;

void check_pass_through(const fs::path &clip) {
   fs::path out = g_scratch / "pass.mp4";
   Run run = run_render({"export", "--clip", clip.string(), "--out", out.string(), "--bitrate", "20", "--digest"});
   Video video = decode(out);

   std::vector<size_t> order;

   for (size_t index = 0; index < kFrames; index++) {
      order.push_back(index);
   }

   char expected_digest[32];
   snprintf(expected_digest, sizeof(expected_digest), "%016llx",
            static_cast<unsigned long long>(digest_frames(g_recording.frames, order)));

   expect(run.status == 0, "a pass-through export succeeds");
   expect(line_value(run.out, "digest ") == expected_digest,
          "before encoding, a pass-through export is the decoded recording exactly (" +
             line_value(run.out, "digest ") + " against " + expected_digest + ")");
   expect(video.frames.size() == kFrames && video.width == kWidth && video.height == kHeight,
          "one output frame per recorded frame at the recording's rate and size (" +
             std::to_string(video.frames.size()) + " frames)");
   expect(video.codec == 'avc1', "H.264 by default");

   bool steady = video.times.size() == kFrames;

   for (size_t index = 0; steady && index < kFrames; index++) {
      steady = std::fabs(video.times[index] - double(index) / kFps) < 1.0e-4;
   }

   expect(steady, "frames at a constant 30 a second");

   double worst_psnr = 99.0;
   double worst_smooth = 0.0;

   for (size_t index = 0; index < std::min<size_t>(kFrames, video.frames.size()); index++) {
      worst_psnr = std::min(worst_psnr, psnr(video.frames[index], g_recording.frames[index]));
      worst_smooth = std::max(worst_smooth, smooth_rms(video.frames[index], g_recording.frames[index]));
   }

   // 4:2:0 chroma blurs the square's sharp colour edges, which holds the worst frame near
   // 39 dB as AVFoundation decodes it; a frame out of place is near 20 dB. A colour range,
   // matrix or channel mix-up moves the smooth rows by several levels.
   std::printf("pass-through: worst frame %.1f dB against the recording, %.2f rms where it is smooth\n", worst_psnr,
               worst_smooth);
   expect(worst_psnr > 36.0, "every frame matches the recording within codec error (" + number(worst_psnr, 1) + " dB)");
   expect(worst_smooth < 2.0, "colours keep their values (" + number(worst_smooth) + " rms)");

   bool flash_in_place = video.frames.size() == kFrames && channel_mean(video.frames[kFlashFrame], 1) > 240.0
      && channel_mean(video.frames[kFlashFrame - 1], 1) < 200.0
      && channel_mean(video.frames[kFlashFrame + 1], 1) < 200.0;
   expect(flash_in_place, "the white frame is output frame 30");

   double burst = burst_seconds(video, 1.0);
   double quiet = loudest(video, 0.0, 0.2);
   std::printf("pass-through: sound burst at %.4f s, the white frame at 1.0000 s; %.2f s of sound\n", burst,
               video.sound_seconds);
   expect(std::fabs(burst - 1.0) < 0.001,
          "the sound heard with the white frame plays with it (" + number(burst, 4) + " s)");
   expect(quiet < 0.01f, "before the sound started, the export is silent");
   expect(std::fabs(video.sound_seconds - 2.0) < 0.03, "the sound lasts as long as the video");
}

void write_effects() {
   fs::path effects = g_scratch / "effects";
   fs::create_directories(effects);

   const std::string fullscreen = R"(
void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD)
{
   texcoord.x = (id == 2) ? 2.0 : 0.0;
   texcoord.y = (id == 1) ? 2.0 : 0.0;
   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}
)";

   write_text(effects / "Trail.fx", R"(
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
texture HistoryTex { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler History { Texture = HistoryTex; };
texture BlendTex { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler Blend { Texture = BlendTex; };
)" + fullscreen + R"(
float4 BlendPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return 0.5 * tex2D(History, texcoord) + 0.5 * tex2D(BackBuffer, texcoord);
}
float4 KeepPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(Blend, texcoord);
}
technique Trail
{
   pass { VertexShader = FullscreenVS; PixelShader = BlendPS; RenderTarget = BlendTex; }
   pass { VertexShader = FullscreenVS; PixelShader = KeepPS; RenderTarget = HistoryTex; }
   pass { VertexShader = FullscreenVS; PixelShader = KeepPS; }
}
)");

   write_text(effects / "ShowDepth.fx", R"(
texture DepthBufferTex : DEPTH;
sampler DepthBuffer { Texture = DepthBufferTex; };
)" + fullscreen + R"(
float4 DepthPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float depth = tex2D(DepthBuffer, texcoord).x;
   return float4(depth, depth, depth, 1.0);
}
technique ShowDepth { pass { VertexShader = FullscreenVS; PixelShader = DepthPS; } }
)");

   write_text(effects / "ShowClock.fx", R"(
uniform uint FrameCount < source = "framecount"; >;
uniform float Timer < source = "timer"; >;
)" + fullscreen + R"(
float4 ClockPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float count = float(FrameCount * 4 % 256) / 255.0;
   float timer = saturate(Timer / 2000.0);
   float value = texcoord.x < 0.5 ? count : timer;
   return float4(value, value, value, 1.0);
}
technique ShowClock { pass { VertexShader = FullscreenVS; PixelShader = ClockPS; } }
)");

   write_text(effects / "Invert.fx", R"(
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)" + fullscreen + R"(
float4 InvertPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(1.0 - tex2D(BackBuffer, texcoord).rgb, 1.0);
}
technique Invert { pass { VertexShader = FullscreenVS; PixelShader = InvertPS; } }
)");

   // Settings of each kind the editor lists, and two it leaves out.
   write_text(effects / "Tint.fx", R"(
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
uniform float Amount < ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_label = "Amount";
   ui_tooltip = "How much darker"; ui_category = "Look"; > = 0.5;
uniform int Mode < ui_type = "combo"; ui_items = "Grey\0Green\0"; > = 0;
uniform bool Hidden < hidden = true; > = false;
uniform float Timer < source = "timer"; >;
)" + fullscreen + R"(
float4 TintPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float keep = Hidden ? 1.0 : 1.0 - Amount;
   float3 color = tex2D(BackBuffer, texcoord).rgb * keep + 0.0 * Timer;
   return float4(Mode == 1 ? float3(0.0, color.g, 0.0) : color, 1.0);
}
technique Tint < ui_label = "Darken"; > { pass { VertexShader = FullscreenVS; PixelShader = TintPS; } }
)");

   write_text(g_scratch / "trail.ini", "Techniques=Trail@Trail.fx\n");
   write_text(g_scratch / "tint.ini", "Techniques=Tint@Tint.fx\n");
   write_text(g_scratch / "depth.ini", "Techniques=ShowDepth@ShowDepth.fx\n");
   write_text(g_scratch / "clock.ini", "Techniques=ShowClock@ShowClock.fx\n");
   write_text(g_scratch / "invert.ini", "Techniques=Invert@Invert.fx\n");
}

void check_history(const fs::path &clip) {
   fs::path first_out = g_scratch / "trail-1.mp4";
   fs::path second_out = g_scratch / "trail-2.mp4";
   std::string preset = (g_scratch / "trail.ini").string();
   Run first = run_render({"export", "--clip", clip.string(), "--out", first_out.string(), "--preset", preset,
                           "--bitrate", "20", "--digest"});
   Run second = run_render({"export", "--clip", clip.string(), "--out", second_out.string(), "--preset", preset,
                            "--bitrate", "20", "--digest"});
   std::string first_digest = line_value(first.out, "digest ");
   std::string second_digest = line_value(second.out, "digest ");

   expect(first.status == 0 && second.status == 0, "exports through an effect that keeps history succeed");
   expect(!first_digest.empty() && first_digest == second_digest,
          "the same export twice gives the same frames (" + first_digest + ", " + second_digest + ")");

   Video video = decode(first_out);

   if (video.frames.empty()) {
      expect(false, "the history export decodes");

      return;
   }

   double from_nothing = mean_difference(video.frames[0], g_recording.frames[0], 0.5);
   double from_primed = mean_difference(video.frames[0], g_recording.frames[0], 1.0);
   std::printf("history: first frame differs from half the recording by %.2f, from the recording by %.2f\n",
               from_nothing, from_primed);
   expect(from_nothing < 1.5, "history starts from nothing: the first frame is half the recorded one (" +
                                 number(from_nothing) + ")");

   fs::path trimmed_out = g_scratch / "trail-trimmed.mp4";
   Run trimmed = run_render({"export", "--clip", clip.string(), "--out", trimmed_out.string(), "--preset", preset,
                             "--bitrate", "20", "--first", "20", "--last", "39"});
   Video trimmed_video = decode(trimmed_out);

   expect(trimmed.status == 0 && trimmed_video.frames.size() == 20, "a trimmed export holds its 20 frames");
   expect(trimmed.out.find("from recorded frames 20 to 39 after 20 of warm-up") != std::string::npos,
          "it warms up on the second before its first frame");

   if (trimmed_video.frames.size() == 20 && video.frames.size() == kFrames) {
      double warmed = mean_difference(trimmed_video.frames[0], video.frames[20]);
      expect(warmed < 1.0, "after the warm-up its first frame is the whole export's frame 20 (" + number(warmed) + ")");
   }

   double burst = burst_seconds(trimmed_video, 1.0 - 20.0 / kFps);
   expect(std::fabs(burst - (1.0 - 20.0 / kFps)) < 0.001,
          "a trimmed export's sound is placed from its own first frame (" + number(burst, 4) + " s)");
}

void check_depth_and_clock(const fs::path &clip) {
   fs::path depth_out = g_scratch / "depth.mp4";
   Run depth_run = run_render({"export", "--clip", clip.string(), "--out", depth_out.string(), "--preset",
                               (g_scratch / "depth.ini").string(), "--bitrate", "20"});
   Video depth = decode(depth_out);

   expect(depth_run.status == 0 && depth.frames.size() == kFrames, "an export through a depth view succeeds");

   if (depth.frames.size() == kFrames) {
      double worst = 0.0;

      for (uint32_t y : {10u, 45u, 90u, 135u, 170u}) {
         double expected = double(depth_at(y)) * 255.0;
         worst = std::max(worst, std::fabs(double(pixel(depth, 10, 160, y, 1)) - expected));
      }

      std::printf("depth: worst row off by %.1f of 255\n", worst);
      expect(worst <= 3.0, "effects read each frame's recorded depth, near at the top (" + number(worst, 1) + ")");
      expect(channel_mean(depth.frames[kFrameWithoutDepth], 1) < 2.0,
             "a frame recorded without depth gives effects none");
   }

   fs::path clock_out = g_scratch / "clock.mp4";
   Run clock_run = run_render({"export", "--clip", clip.string(), "--out", clock_out.string(), "--preset",
                               (g_scratch / "clock.ini").string(), "--bitrate", "20"});
   Video clock = decode(clock_out);

   expect(clock_run.status == 0 && clock.frames.size() == kFrames, "an export through a clock view succeeds");

   // The clock view is grey, frame numbers on the left and the timer on the right, so the
   // values pass through luma alone. A frame is 4 levels of either.
   if (clock.frames.size() == kFrames) {
      double worst_count = 0.0;
      double worst_timer = 0.0;

      for (uint32_t frame = 0; frame < kFrames; frame++) {
         double timer_ms = double(frame_time_ns(frame) - kBaseNs) / 1.0e6;
         double count = pixel(clock, frame, 80, 90, 1);
         double timer = pixel(clock, frame, 240, 90, 1);
         worst_count = std::max(worst_count, std::fabs(count - double(frame * 4)));
         worst_timer = std::max(worst_timer, std::fabs(timer - timer_ms / 2000.0 * 255.0));
      }

      std::printf("clock: frame numbers off by up to %.1f, timer by up to %.1f of 255\n", worst_count, worst_timer);
      expect(worst_count <= kClockTolerance, "effects count frames as they were recorded (" + number(worst_count, 1) + ")");
      expect(worst_timer <= kClockTolerance, "effects' timer is the recording's time (" + number(worst_timer, 1) + ")");
   }
}

void check_rates_sizes_codecs(const fs::path &clip) {
   fs::path doubled_out = g_scratch / "doubled.mov";
   Run doubled_run = run_render({"export", "--clip", clip.string(), "--out", doubled_out.string(), "--fps", "60",
                                 "--bitrate", "20"});
   Video doubled = decode(doubled_out);
   bool flash_twice = doubled.frames.size() == 2 * kFrames && channel_mean(doubled.frames[60], 1) > 240.0
      && channel_mean(doubled.frames[61], 1) > 240.0 && channel_mean(doubled.frames[59], 1) < 200.0
      && channel_mean(doubled.frames[62], 1) < 200.0;

   expect(doubled_run.status == 0 && doubled.frames.size() == 2 * kFrames,
          "at 60 a second a 30 a second recording has twice the frames (" +
             std::to_string(doubled.frames.size()) + ")");
   expect(flash_twice, "each recorded frame shows twice, in place");

   fs::path small_out = g_scratch / "small.mp4";
   Run small_run = run_render({"export", "--clip", clip.string(), "--out", small_out.string(), "--height", "90"});
   Video small = decode(small_out);

   expect(small_run.status == 0 && small.width == 160 && small.height == 90, "scaled down to 90 rows");

   if (small.frames.size() == kFrames && small.width == 160 && small.height == 90) {
      double worst = 99.0;

      for (size_t frame : {size_t(10), size_t(40)}) {
         worst = std::min(worst, psnr(small.frames[frame], half_size(g_recording.frames[frame])));
      }

      // Near 36 dB when the scale lines up; one output pixel off is near 27 dB.
      std::printf("scaled: %.1f dB against the recording at half size\n", worst);
      expect(worst > 32.0, "the scaled frames are the recording's, lined up (" + number(worst, 1) + " dB)");
   }

   fs::path hevc_out = g_scratch / "hevc.mp4";
   Run hevc_run = run_render({"export", "--clip", clip.string(), "--out", hevc_out.string(), "--codec", "hevc"});
   Video hevc = decode(hevc_out);

   expect(hevc_run.status == 0 && hevc.codec == 'hvc1' && hevc.frames.size() == kFrames,
          "HEVC as hvc1, which Apple's players take");

   fs::path muted_out = g_scratch / "muted.mp4";
   Run muted_run = run_render({"export", "--clip", clip.string(), "--out", muted_out.string(), "--no-sound"});
   Video muted = decode(muted_out);

   expect(muted_run.status == 0 && muted.sound.empty() && muted.sound_seconds == 0.0,
          "--no-sound leaves the sound out");
}

void check_interrupted(const fs::path &clip) {
   fs::path interrupted = g_scratch / "Interrupted.prismclip";
   std::error_code error;
   fs::copy(clip, interrupted, fs::copy_options::recursive, error);

   std::string info = read_text(interrupted / kPSClipInfoFile);
   size_t state = info.find("\"complete\"");

   if (state != std::string::npos) {
      info.replace(state, std::strlen("\"complete\""), "\"recording\"");
      write_text(interrupted / kPSClipInfoFile, info);
   }

   std::vector<uint8_t> records;

   for (uint32_t index = kFrames; index < kFrames + 15; index++) {
      PSClipFrame frame;
      frame.host_time_ns = frame_time_ns(index);
      frame.index = index;
      frame.flags = kPSClipFrameDepthValid | kPSClipFrameReversedZ;
      ps_clip_append_frame(records, frame);
   }

   std::ofstream(interrupted / kPSClipFramesFile, std::ios::binary | std::ios::app)
      .write(reinterpret_cast<const char *>(records.data()), std::streamsize(records.size()));

   fs::path out = g_scratch / "interrupted.mp4";
   Run run = run_render({"export", "--clip", interrupted.string(), "--out", out.string()});
   Video video = decode(out);

   expect(run.status == 0 && video.frames.size() == kFrames,
          "an interrupted recording exports the frames its movies hold (" + std::to_string(video.frames.size()) + ")");
   expect(run.out.find("end at frame 60") != std::string::npos, "and says where they end");
}

void check_cancel(const fs::path &long_clip) {
   fs::path out = g_scratch / "cancelled.mp4";
   fs::path stdout_path = g_scratch / "cancel.out";
   fs::path stderr_path = g_scratch / "cancel.err";
   pid_t pid = spawn_render({"export", "--clip", long_clip.string(), "--out", out.string(), "--preset",
                             (g_scratch / "trail.ini").string()},
                            stdout_path, stderr_path);
   Clock::time_point deadline = Clock::now() + std::chrono::seconds(60);
   bool writing = false;

   while (!writing && Clock::now() < deadline) {
      writing = read_text(stdout_path).find("progress ") != std::string::npos;

      if (!writing) {
         std::this_thread::sleep_for(std::chrono::milliseconds(5));
      }
   }

   kill(pid, SIGTERM);

   int status = wait_status(pid);
   bool leftovers = false;

   for (const fs::directory_entry &entry : fs::directory_iterator(g_scratch)) {
      leftovers = leftovers || entry.path().filename().string().find("cancelled.mp4") != std::string::npos;
   }

   expect(writing, "the long export was writing frames when it was stopped");
   expect(status == 130, "a stopped export says it was cancelled (exit " + std::to_string(status) + ")");
   expect(!leftovers, "a cancelled export leaves no file behind");
}

// The export tool checks for a stop between frames; one asked for once the frames are
// in is up to the writer, which must not move the finished file into place.
bool write_small_export(const fs::path &out, const std::function<bool()> &stopped, bool stop_before_finish,
                        std::string &problem) {
   bool finishing = false;
   PSExportSettings settings;
   settings.out = out;
   settings.width = 64;
   settings.height = 64;
   settings.fps = 30;
   settings.frames = 2;
   settings.bit_rate = 500000;
   settings.stopped = [&finishing, &stopped] { return finishing && stopped(); };

   PSExportWriter writer;

   if (!writer.open(settings, problem)) {
      return false;
   }

   for (uint64_t index = 0; index < settings.frames; index++) {
      CVPixelBufferRef frame = writer.make_frame(problem);

      if (frame == nullptr) {
         return false;
      }

      CVPixelBufferLockBaseAddress(frame, 0);
      std::memset(CVPixelBufferGetBaseAddress(frame), 0x40, CVPixelBufferGetDataSize(frame));
      CVPixelBufferUnlockBaseAddress(frame, 0);

      if (!writer.append_frame(frame, index, problem)) {
         return false;
      }
   }

   finishing = stop_before_finish;

   return writer.finish(settings.frames, problem);
}

void check_cancel_while_finishing() {
   fs::path finished_out = g_scratch / "finished.mp4";
   fs::path stopped_out = g_scratch / "stopped while finishing.mp4";
   std::string problem;
   bool finished = write_small_export(finished_out, [] { return false; }, true, problem);

   expect(finished && fs::exists(finished_out), "an export the writer finishes is moved into place: " + problem);

   problem.clear();
   bool stopped = true;

   // AVAssetWriter keeps its samples in a hidden file beside the output until it is
   // released, as the export tool releases it by returning.
   @autoreleasepool {
      stopped = write_small_export(stopped_out, [] { return true; }, true, problem);
   }

   std::string leftovers;

   for (const fs::directory_entry &entry : fs::directory_iterator(g_scratch)) {
      std::string name = entry.path().filename().string();

      if (name.find("stopped while finishing") != std::string::npos) {
         leftovers += (leftovers.empty() ? "" : ", ") + name;
      }
   }

   expect(!stopped, "an export stopped while finishing does not finish");
   expect(leftovers.empty(), "an export stopped while finishing leaves no file behind: " + leftovers);
}

struct Image {
   uint32_t width = 0;
   uint32_t height = 0;
   std::vector<uint8_t> pixels;  // BGRA in sRGB, tightly packed
};

Image read_image(const fs::path &path) {
   Image image;
   CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(path.c_str())],
                                                        nullptr);
   CGImageRef decoded = source != nullptr ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;

   if (decoded != nullptr) {
      image.width = uint32_t(CGImageGetWidth(decoded));
      image.height = uint32_t(CGImageGetHeight(decoded));
      image.pixels.assign(size_t(image.width) * image.height * 4, 0);

      CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      CGContextRef context = CGBitmapContextCreate(image.pixels.data(), image.width, image.height, 8,
                                                   size_t(image.width) * 4, srgb,
                                                   kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
      CGContextDrawImage(context, CGRectMake(0, 0, image.width, image.height), decoded);
      CGContextRelease(context);
      CGColorSpaceRelease(srgb);
      CGImageRelease(decoded);
   }

   if (source != nullptr) {
      CFRelease(source);
   }

   return image;
}

// The moving square's colour at its centre in `image`, a poster at half the recorded
// size, of recorded frame `index`.
bool square_at(const Image &image, uint32_t index) {
   uint32_t x = (40 + index * 4) / 2;
   uint32_t y = 90 / 2;
   size_t at = (size_t(y) * image.width + x) * 4;
   bool inside = image.width == kWidth / 2 && image.height == kHeight / 2;

   return inside && image.pixels[at + 2] > 150 && image.pixels[at + 1] < 110 && image.pixels[at] < 110;
}

void check_poster(const fs::path &clip) {
   fs::path white = g_scratch / "white.jpg";
   Run flash = run_render({"poster", "--clip", clip.string(), "--out", white.string(), "--frame", "30", "--height",
                           "90"});
   Image flash_image = read_image(white);

   expect(flash.status == 0 && flash_image.width == 160 && flash_image.height == 90,
          "a poster is scaled down to the rows asked for (" + std::to_string(flash_image.width) + "x" +
             std::to_string(flash_image.height) + ")");
   expect(!flash_image.pixels.empty() && channel_mean(flash_image.pixels, 1) > 240.0,
          "a poster of the white frame is white");

   fs::path third = g_scratch / "third.jpg";
   Run chosen = run_render({"poster", "--clip", clip.string(), "--out", third.string(), "--height", "90"});
   Image third_image = read_image(third);

   expect(chosen.status == 0 && chosen.out.find("from frame 19") != std::string::npos && square_at(third_image, 19),
          "without --frame the poster is the frame a third of the way through");

   fs::path beyond = g_scratch / "beyond.jpg";
   Run refused = run_render({"poster", "--clip", clip.string(), "--out", beyond.string(), "--frame", "60"});
   bool partial_left = fs::exists(g_scratch / ".beyond.jpg.partial");

   expect(refused.status == 1 && !fs::exists(beyond) && !partial_left,
          "a frame the recording does not have is refused, and nothing is written");
}

std::vector<uint8_t> read_raw(const fs::path &path) {
   std::string text = read_text(path);

   return std::vector<uint8_t>(text.begin(), text.end());
}

// The probe gives a recorded frame as the editor and an export decode it. Effects read an
// 8-bit frame, so the decode rounds the movie's samples to it: the recording comes back
// without the darker red and blue that taking the decoder's own 8-bit output gave.
void check_probe(const fs::path &clip) {
   fs::path plain = g_scratch / "probe-19";
   Run probed = run_render({"probe", "--clip", clip.string(), "--frame", "19", "--out", plain.string()});
   std::vector<uint8_t> pixels = read_raw(fs::path(plain.string() + ".color.rgba8"));
   std::vector<uint8_t> depth_bytes = read_raw(fs::path(plain.string() + ".depth.f32"));
   bool complete = probed.status == 0 && pixels.size() == size_t(kWidth) * kHeight * 4
      && depth_bytes.size() == size_t(kWidth) * kHeight * sizeof(float);

   expect(complete, "a probe writes the decoded frame and its depth at the recording's size");

   if (complete) {
      double signed_sum[3] = {0.0, 0.0, 0.0};
      double absolute_sum = 0.0;
      double worst_depth = 0.0;
      const float *depth = reinterpret_cast<const float *>(depth_bytes.data());

      for (uint32_t y = 0; y < kHeight; y++) {
         for (uint32_t x = 0; x < kWidth; x++) {
            uint8_t bgra[4];
            color_at(x, y, 19, bgra);
            const uint8_t *rgba = &pixels[(size_t(y) * kWidth + x) * 4];
            int expected[3] = {bgra[2], bgra[1], bgra[0]};

            for (int channel = 0; channel < 3; channel++) {
               double difference = double(rgba[channel]) - double(expected[channel]);
               signed_sum[channel] += difference;
               absolute_sum += std::fabs(difference);
            }

            double truth = depth_at(y);
            worst_depth = std::max(worst_depth, std::fabs(double(depth[y * kWidth + x]) - truth) / truth);
         }
      }

      double count = double(kWidth) * kHeight;
      double worst_bias = std::max({std::fabs(signed_sum[0]), std::fabs(signed_sum[1]), std::fabs(signed_sum[2])}) / count;
      double mean_error = absolute_sum / (count * 3.0);

      expect(worst_bias < 0.05 && mean_error < 0.25,
             "a probed frame is the recorded one without a channel leaning darker (largest channel bias " +
                number(worst_bias, 3) + ", mean error " + number(mean_error, 3) + " levels)");
      expect(worst_depth < 2.0e-4, "its depth is the recorded depth within the code's step (worst " +
                                      number(worst_depth * 100.0, 4) + "%)");
   }

   fs::path white = g_scratch / "probe-white";
   Run flashed = run_render({"probe", "--clip", clip.string(), "--frame", std::to_string(kFlashFrame), "--out",
                             white.string(), "--preset", (g_scratch / "invert.ini").string()});
   std::vector<uint8_t> input = read_raw(fs::path(white.string() + ".color.rgba8"));
   std::vector<uint8_t> output = read_raw(fs::path(white.string() + ".effects.rgba8"));
   bool all_white = !input.empty();
   bool all_black = !output.empty() && output.size() == input.size();

   for (size_t index = 0; index < input.size(); index++) {
      bool colour = index % 4 != 3;
      all_white = all_white && (!colour || input[index] == 255);
      all_black = all_black && (!colour || output[index] == 0);
   }

   expect(flashed.status == 0 && all_white, "the white frame decodes to white in every pixel");
   expect(all_black, "the probe draws the preset onto it: inverted, it is black in every pixel");

   fs::path no_depth = g_scratch / "probe-no-depth";
   Run without = run_render({"probe", "--clip", clip.string(), "--frame", std::to_string(kFrameWithoutDepth), "--out",
                             no_depth.string()});

   expect(without.status == 0 && !fs::exists(no_depth.string() + ".depth.f32")
             && read_text(no_depth.string() + ".json").find("\"depthValid\": false") != std::string::npos,
          "a frame recorded without depth gets no depth file and says so");

   Run beyond = run_render({"probe", "--clip", clip.string(), "--frame", std::to_string(kFrames), "--out",
                            (g_scratch / "probe-beyond").string()});

   expect(beyond.status == 1 && !fs::exists(g_scratch / "probe-beyond.color.rgba8"),
          "a frame the recording does not have is refused");
}

// Each line of the preview server's answer, as JSON objects.
NSArray<NSDictionary *> *reply_lines(const std::string &out) {
   NSMutableArray<NSDictionary *> *replies = [NSMutableArray array];
   NSString *text = [[NSString alloc] initWithBytes:out.data() length:out.size() encoding:NSUTF8StringEncoding];

   for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
      NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
      id parsed = line.length > 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;

      if ([parsed isKindOfClass:[NSDictionary class]]) {
         [replies addObject:parsed];
      }
   }

   return replies;
}

Image reply_image(NSDictionary *reply, const std::string &name) {
   NSString *encoded = [reply[@"jpeg"] isKindOfClass:[NSString class]] ? reply[@"jpeg"] : @"";
   NSData *jpeg = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
   fs::path path = g_scratch / name;
   [jpeg writeToFile:@(path.c_str()) atomically:NO];

   return read_image(path);
}

void check_serve(const fs::path &clip) {
   fs::path requests = g_scratch / "serve.in";
   std::ofstream(requests) << "{\"id\": 1, \"frame\": 0}\n"
                           << "{\"id\": 2, \"open\": \"" << clip.string() << "\"}\n"
                           << "{\"id\": 3, \"frame\": " << kFlashFrame << ", \"height\": 90}\n"
                           << "{\"id\": 4, \"frame\": 19, \"height\": 90}\n"
                           << "{\"id\": 5, \"frame\": " << kFrames << "}\n";

   Run served = run_render({"serve"}, requests);
   NSArray<NSDictionary *> *replies = reply_lines(served.out);

   expect(served.status == 0 && replies.count == 5,
          "the preview server answers each request on its own line and ends with its input (" +
             std::to_string(replies.count) + " answers)");

   if (replies.count != 5) {
      return;
   }

   expect([replies[0][@"id"] isEqual:@1] && replies[0][@"error"] != nil,
          "the preview server refuses a frame before a recording is open");

   NSArray *times = replies[1][@"times"];
   bool times_listed = [times isKindOfClass:[NSArray class]] && times.count == kFrames;
   double last_time = times_listed ? [times.lastObject doubleValue] : -1.0;
   double expected_last = double(kFrames - 1) * double(kIntervalNs) / 1.0e6;

   expect([replies[1][@"frames"] isEqual:@(kFrames)] && [replies[1][@"width"] isEqual:@(kWidth)] &&
             [replies[1][@"height"] isEqual:@(kHeight)],
          "the preview server opens the recording with its frame count and size");
   expect(times_listed && [times.firstObject doubleValue] == 0.0 && std::fabs(last_time - expected_last) < 0.01,
          "the preview server lists each frame's time from the first, in milliseconds");

   Image flash = reply_image(replies[2], "serve-white.jpg");

   expect([replies[2][@"frame"] isEqual:@(kFlashFrame)] && flash.width == 160 && flash.height == 90 &&
             channel_mean(flash.pixels, 1) > 240.0,
          "the preview server sends the white frame, scaled down to the rows asked for");
   expect(square_at(reply_image(replies[3], "serve-square.jpg"), 19),
          "the preview server sends a middle frame with the square where the recording has it");
   expect([replies[4][@"id"] isEqual:@5] && replies[4][@"error"] != nil && replies[4][@"jpeg"] == nil,
          "the preview server refuses a frame the recording does not have");
}

// The preview server driven a request at a time, for looks that compile while it runs.
struct Server {
   pid_t pid = -1;
   FILE *requests = nullptr;
   FILE *replies = nullptr;
   int next_id = 1;
};

bool start_server(Server &server) {
   int to_server[2];
   int from_server[2];

   if (pipe(to_server) != 0 || pipe(from_server) != 0) {
      return false;
   }

   std::vector<std::string> variables = render_environment();
   std::vector<char *> envp;

   for (std::string &variable : variables) {
      envp.push_back(variable.data());
   }

   envp.push_back(nullptr);

   std::string tool = g_tool.string();
   std::string command = "serve";
   char *argv[] = {tool.data(), command.data(), nullptr};
   fs::path err = g_scratch / "serve.err";
   posix_spawn_file_actions_t actions;
   posix_spawn_file_actions_init(&actions);
   posix_spawn_file_actions_adddup2(&actions, to_server[0], STDIN_FILENO);
   posix_spawn_file_actions_adddup2(&actions, from_server[1], STDOUT_FILENO);
   posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, err.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
   posix_spawn_file_actions_addclose(&actions, to_server[1]);
   posix_spawn_file_actions_addclose(&actions, from_server[0]);

   int spawned = posix_spawn(&server.pid, g_tool.c_str(), &actions, nullptr, argv, envp.data());
   posix_spawn_file_actions_destroy(&actions);
   close(to_server[0]);
   close(from_server[1]);

   if (spawned != 0) {
      close(to_server[1]);
      close(from_server[0]);

      return false;
   }

   server.requests = fdopen(to_server[1], "w");
   server.replies = fdopen(from_server[0], "r");

   return server.requests != nullptr && server.replies != nullptr;
}

// Sends `request`, a JSON object's members without the id, and reads its answer.
NSDictionary *ask(Server &server, const std::string &request) {
   int request_id = server.next_id++;
   std::fprintf(server.requests, "{\"id\": %d, %s}\n", request_id, request.c_str());
   std::fflush(server.requests);

   char *line = nullptr;
   size_t capacity = 0;
   ssize_t length = getline(&line, &capacity, server.replies);
   NSDictionary *reply = nil;

   if (length > 0) {
      NSData *data = [NSData dataWithBytes:line length:size_t(length)];
      id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      bool matches = [parsed isKindOfClass:[NSDictionary class]] && [parsed[@"id"] isEqual:@(request_id)];
      reply = matches ? parsed : nil;
   }

   free(line);

   return reply;
}

void stop_server(Server &server) {
   if (server.requests != nullptr) {
      std::fclose(server.requests);
   }

   if (server.replies != nullptr) {
      std::fclose(server.replies);
   }

   wait_status(server.pid);
}

std::string json_string(const fs::path &path) {
   return "\"" + path.string() + "\"";
}

// The green channel's mean over a frame the server sent.
double reply_green(NSDictionary *reply, NSString *key, const std::string &name) {
   NSMutableDictionary *picked = [NSMutableDictionary dictionary];
   picked[@"jpeg"] = reply[key];
   Image image = reply_image(picked, name);

   return image.pixels.empty() ? -1.0 : channel_mean(image.pixels, 1);
}

// Frame 30 through `look` until it is ready; the last answer, or nil.
NSDictionary *until_ready(Server &server, const std::string &request) {
   Clock::time_point start = Clock::now();

   while (Clock::now() - start < std::chrono::seconds(30)) {
      NSDictionary *reply = ask(server, request);

      if (reply == nil || reply[@"error"] != nil || [reply[@"look"] isEqual:@"ready"]) {
         return reply;
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(50));
   }

   return nil;
}

void check_serve_look(const fs::path &clip) {
   Server server;

   if (!start_server(server)) {
      expect(false, "the preview server starts");

      return;
   }

   std::string white = "\"frame\": " + std::to_string(kFlashFrame) + ", \"height\": 90, \"effects\": true";
   NSDictionary *opened = ask(server, "\"open\": " + json_string(clip));
   NSDictionary *no_look = ask(server, white);

   expect(opened != nil && opened[@"error"] == nil, "the preview server opens the recording for looks");
   expect(no_look != nil && [no_look[@"error"] isEqual:@"no look is set"], "a frame with effects needs a look first");

   NSDictionary *inverted_set = ask(server, "\"look\": " + json_string(g_scratch / "invert.ini"));
   NSDictionary *inverted = until_ready(server, white + ", \"before\": true");
   double before_green = reply_green(inverted, @"before", "serve-before.jpg");
   double look_green = reply_green(inverted, @"jpeg", "serve-inverted.jpg");

   std::printf("serve look: before %.1f, inverted %.1f\n", before_green, look_green);
   expect([inverted_set[@"look"] isEqual:@"invert.ini"], "a look is set by its preset");
   expect([inverted[@"look"] isEqual:@"ready"], "the look is ready once its effects built");
   expect(before_green > 240.0 && look_green >= 0.0 && look_green < 15.0,
          "the look draws its effects onto the frame, and before is the frame as recorded");

   // Trail keeps half of what it drew last. A jump starts it from nothing, and so does
   // the same frame again: a paused frame looks the same however often it is drawn,
   // rather than creeping towards its own output each time a setting changes.
   // The first ready frame is drawn: frame 10 is mid grey, so half of it.
   ask(server, "\"look\": " + json_string(g_scratch / "trail.ini"));
   NSDictionary *trail = until_ready(server, "\"frame\": 10, \"height\": 90, \"effects\": true, \"before\": true");
   double grey = reply_green(trail, @"before", "serve-grey.jpg");
   double first = reply_green(trail, @"jpeg", "serve-first.jpg");
   ask(server, "\"frame\": 10, \"height\": 90, \"effects\": true");

   double jumped = reply_green(ask(server, white), @"jpeg", "serve-jumped.jpg");
   double again = reply_green(ask(server, white), @"jpeg", "serve-again.jpg");
   double third = reply_green(ask(server, white), @"jpeg", "serve-third.jpg");

   std::printf("serve history: first %.1f of %.1f, after a jump %.1f, the same frame again %.1f, then %.1f\n", first,
               grey, jumped, again, third);
   expect(grey > 100.0 && std::fabs(first - grey / 2.0) < 12.0,
          "the first frame of a ready look is drawn, from no history");
   expect(std::fabs(jumped - 128.0) < 12.0, "a frame out of order starts the effects' history from nothing");
   expect(std::fabs(again - 128.0) < 12.0 && std::fabs(third - 128.0) < 12.0,
          "the same frame again starts the effects' history from nothing, every time");

   NSDictionary *cleared = ask(server, "\"look\": null");
   NSDictionary *without = ask(server, white);

   expect(cleared != nil && cleared[@"look"] == [NSNull null] && [without[@"error"] isEqual:@"no look is set"],
          "a null look turns effects off again");

   stop_server(server);
}

// The look's settings as the editor gets them, and changes to them reaching the frame and
// the saved preset.
void check_serve_settings(const fs::path &clip) {
   Server server;

   if (!start_server(server)) {
      expect(false, "the preview server starts for settings");

      return;
   }

   std::string white = "\"frame\": " + std::to_string(kFlashFrame) + ", \"height\": 90, \"effects\": true";
   ask(server, "\"open\": " + json_string(clip));

   NSDictionary *unset = ask(server, "\"settings\": true");
   expect([unset[@"error"] isEqual:@"no look is set"], "settings need a look");

   ask(server, "\"look\": " + json_string(g_scratch / "tint.ini"));
   double tinted = reply_green(until_ready(server, white), @"jpeg", "serve-tint.jpg");

   NSArray *effects = ask(server, "\"settings\": true")[@"effects"];
   NSDictionary *tint = effects.count == 1 ? effects[0] : nil;
   NSArray *settings = tint[@"settings"];
   NSDictionary *amount = settings.count == 2 ? settings[0] : nil;
   NSDictionary *mode = settings.count == 2 ? settings[1] : nil;
   bool listed = [tint[@"label"] isEqual:@"Darken"] && [tint[@"file"] isEqual:@"Tint.fx"]
      && [tint[@"enabled"] isEqual:@YES] && [tint[@"status"] isEqual:@"ready"];
   bool slider = [amount[@"label"] isEqual:@"Amount"] && [amount[@"control"] isEqual:@"slider"]
      && [amount[@"min"] doubleValue] == 0.0 && [amount[@"max"] doubleValue] == 1.0
      && [amount[@"value"] isEqual:@[@0.5]] && [amount[@"default"] isEqual:@[@0.5]]
      && [amount[@"category"] isEqual:@"Look"] && [amount[@"tooltip"] isEqual:@"How much darker"];
   bool list = [mode[@"control"] isEqual:@"list"] && [mode[@"items"] isEqual:(@[@"Grey", @"Green"])]
      && [mode[@"type"] isEqual:@"int"];

   std::printf("serve settings: %lu effects, %lu settings, tinted %.1f\n", (unsigned long)effects.count,
               (unsigned long)settings.count, tinted);
   expect(std::fabs(tinted - 127.5) < 12.0, "the Tint look darkens the white frame by half");
   expect(listed, "the look's technique is listed with its label, file, switch and state");
   expect(slider, "a slider comes with its label, range, value, default, category and tooltip");
   expect(list, "a combo comes as a list with its items; hidden and runtime-driven settings are left out");

   if (tint == nil || amount == nil) {
      stop_server(server);

      return;
   }

   std::string effect = "\"effect\": " + std::string([[tint[@"effect"] description] UTF8String]);
   NSDictionary *changed = ask(server, "\"setting\": {" + effect + ", \"variable\": "
                                          + [[amount[@"variable"] description] UTF8String] + ", \"value\": [0.25]}");
   double lighter = reply_green(ask(server, white), @"jpeg", "serve-lighter.jpg");

   expect(changed != nil && changed[@"error"] == nil, "a setting changes");
   expect(std::fabs(lighter - 191.0) < 12.0, "the next frame shows the changed setting");

   fs::path saved = g_scratch / "saved.ini";
   NSDictionary *save = ask(server, "\"save\": " + json_string(saved));
   std::string written = read_text(saved);

   expect(save != nil && save[@"error"] == nil && written.find("Amount=0.250000") != std::string::npos,
          "the look saves with the changed setting");
   expect(!fs::exists(g_scratch / ".saved.ini.partial"), "and leaves no partial file");

   std::string technique = std::string([[tint[@"technique"] description] UTF8String]);
   ask(server, "\"technique\": " + technique + ", \"enabled\": false");
   double off = reply_green(ask(server, white), @"jpeg", "serve-off.jpg");
   NSDictionary *still = [ask(server, "\"settings\": true")[@"effects"] firstObject];

   expect(off > 240.0, "a technique switched off leaves the frame as recorded");
   expect([still[@"enabled"] isEqual:@NO], "and stays listed, off, to be switched on again");

   ask(server, "\"setting\": {" + effect + ", \"reset\": true}");
   ask(server, "\"technique\": " + technique + ", \"enabled\": true");
   double back = reply_green(until_ready(server, white), @"jpeg", "serve-back.jpg");

   expect(std::fabs(back - 127.5) < 12.0, "resetting the effect and switching it on brings the default back");

   NSDictionary *nowhere = ask(server, "\"save\": " + json_string(g_scratch / "missing" / "look.ini"));
   NSDictionary *bad = ask(server, "\"setting\": {" + effect + ", \"variable\": 99, \"value\": [1]}");

   expect(nowhere[@"error"] != nil, "a look is not saved into a folder that does not exist");
   expect(bad[@"error"] != nil, "a setting the effect does not have is refused");

   std::string amount_variable = [[amount[@"variable"] description] UTF8String];
   NSDictionary *huge = ask(server, "\"setting\": {" + effect + ", \"variable\": " + amount_variable
                                       + ", \"value\": [1e300]}");
   fs::path huge_saved = g_scratch / "huge.ini";
   ask(server, "\"save\": " + json_string(huge_saved));
   std::string huge_written = read_text(huge_saved);
   bool held_finite = huge_written.find("Amount=3402823") != std::string::npos
      && huge_written.find("inf") == std::string::npos;

   expect(huge != nil && huge[@"error"] == nil && held_finite,
          "a value past what a float holds is held to the float's limit, not made infinite");

   stop_server(server);
}

// One captured frame through a preset. A frame the GPU stops early, here by the
// slowest frame allowed being far below any real one, is not written out.
void check_frame(const fs::path &clip) {
   fs::path captured = g_scratch / "captured.jpg";
   Run poster = run_render({"poster", "--clip", clip.string(), "--out", captured.string(), "--frame",
                            std::to_string(kFlashFrame)});
   fs::path tinted = g_scratch / "tinted.png";
   Run rendered = run_render({"frame", "--color", captured.string(), "--preset", (g_scratch / "tint.ini").string(),
                              "--out", tinted.string()});
   Image tinted_image = read_image(tinted);
   double darkened = tinted_image.pixels.empty() ? 0.0 : channel_mean(tinted_image.pixels, 1);

   expect(poster.status == 0 && rendered.status == 0 && std::fabs(darkened - 127.5) < 12.0,
          "a captured frame renders through the Tint preset to half as bright (" + std::to_string(darkened) + ")");

   fs::path stopped_out = g_scratch / "stopped.png";
   Run stopped = run_render({"frame", "--color", captured.string(), "--preset", (g_scratch / "tint.ini").string(),
                             "--out", stopped_out.string(), "--max-frame-ms", "0.0001"});

   expect(stopped.status == 1 && !fs::exists(stopped_out) && stopped.err.find("stopping:") != std::string::npos
             && stopped.err.find("no usable frame") != std::string::npos,
          "a frame the GPU stopped early exits 1, says so, and writes nothing");
}

// An enabled effect that does not build is left out of the export. The export still
// finishes, and says so in a warning line, which the launcher shows beside the video.
void check_failed_effect_warning(const fs::path &clip) {
   write_text(g_scratch / "effects" / "Broken_Export.fx",
              "technique Broken { pass { VertexShader = Nope; } }\n");
   write_text(g_scratch / "broken.ini", "Techniques=Tint@Tint.fx,Broken@Broken_Export.fx\n");

   fs::path out = g_scratch / "broken.mp4";
   Run run = run_render({"export", "--clip", clip.string(), "--out", out.string(), "--preset",
                         (g_scratch / "broken.ini").string(), "--bitrate", "20"});
   size_t warned = run.out.find("warning: Broken_Export.fx");

   expect(run.out.find("not installed") == std::string::npos,
          "an effect that is installed but does not build is not called missing:\n" + run.out);

   expect(run.status == 0 && fs::exists(out), "an export whose preset has an effect that does not build still finishes");
   expect(warned != std::string::npos,
          "the export warns that an effect that does not build is left out:\n" + run.out);

   if (warned != std::string::npos) {
      std::string line = run.out.substr(warned, run.out.find('\n', warned) - warned);

      expect(line.find("leaves it out") != std::string::npos, "the warning says the effect is left out: " + line);
      expect(line.size() < 400, "the warning is one short line");
   }

   write_text(g_scratch / "ghost.ini", "Techniques=Tint@Tint.fx,Ghost@Ghost_Export.fx\n");

   fs::path ghost_out = g_scratch / "ghost.mp4";
   Run ghost = run_render({"export", "--clip", clip.string(), "--out", ghost_out.string(), "--preset",
                           (g_scratch / "ghost.ini").string(), "--bitrate", "20"});

   expect(ghost.status == 0 && ghost.out.find("the preset uses effects that are not installed") != std::string::npos,
          "an effect that is not installed is still reported as missing:\n" + ghost.out);
   expect(ghost.out.find("did not build") == std::string::npos, "and is not reported as failing to build");

   fs::path clean_out = g_scratch / "clean.mp4";
   Run clean = run_render({"export", "--clip", clip.string(), "--out", clean_out.string(), "--preset",
                           (g_scratch / "tint.ini").string(), "--bitrate", "20"});

   expect(clean.status == 0 && clean.out.find("warning: Broken_Export.fx") == std::string::npos,
          "an effect the preset does not turn on is not warned about");
}

void check_refusals(const fs::path &clip) {
   Run unknown = run_render({"export", "--clip", clip.string(), "--out", (g_scratch / "video.avi").string()});
   expect(unknown.status == 2, "an unknown container is refused");

   Run missing = run_render({"export", "--clip", (g_scratch / "Missing.prismclip").string(), "--out",
                             (g_scratch / "missing.mp4").string()});
   expect(missing.status == 1 && missing.err.find("cannot be exported") != std::string::npos,
          "a missing recording says it cannot be exported");
   expect(!fs::exists(g_scratch / "missing.mp4"), "and writes nothing");
}

}  // namespace

int main() {
   @autoreleasepool {
      g_scratch = fs::temp_directory_path() / ("ps_export_check_" + std::to_string(getpid()));
      g_tool = PS_RENDER_TOOL_PATH;
      std::error_code error;
      fs::create_directories(g_scratch / "home", error);

      fs::path clip = g_scratch / "Recording.prismclip";
      fs::path long_clip = g_scratch / "Long.prismclip";

      if (!write_clip(clip, kFrames) || !write_clip(long_clip, 900)) {
         std::fprintf(stderr, "the synthetic recordings could not be written\n");

         return 1;
      }

      g_recording = decode(clip / kPSClipColorFile, true);

      if (g_recording.frames.size() != kFrames) {
         std::fprintf(stderr, "the synthetic recording does not decode\n");

         return 1;
      }

      write_effects();
      check_pass_through(clip);
      check_history(clip);
      check_depth_and_clock(clip);
      check_rates_sizes_codecs(clip);
      check_interrupted(clip);
      check_cancel(long_clip);
      check_cancel_while_finishing();
      check_poster(clip);
      check_probe(clip);
      check_serve(clip);
      check_serve_look(clip);
      check_serve_settings(clip);
      check_frame(clip);
      check_refusals(clip);
      check_failed_effect_warning(clip);

      if (getenv("PS_KEEP_EXPORTS") == nullptr) {
         fs::remove_all(g_scratch, error);
      } else {
         std::printf("exports kept in %s\n", g_scratch.c_str());
      }

      if (g_failures != 0) {
         std::fprintf(stderr, "%d export check(s) failed\n", g_failures);

         return 1;
      }

      std::printf("Export checks passed\n");

      return 0;
   }
}
