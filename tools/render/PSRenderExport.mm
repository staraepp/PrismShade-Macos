#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include "PSClipFormat.h"
#include "PSClipFrames.h"
#include "PSClipReader.h"
#include "PSClipSound.h"
#include "PSExportPlan.h"
#include "PSExportWriter.h"
#include "PSFXRender.h"
#include "PSFXRuntime.h"
#include "PSRenderHost.h"

// prismshade-render export: a recording through a preset into a video.
//
//   prismshade-render export --clip <recording.prismclip> --out <video.mp4|.m4v|.mov>
//                            [--preset <preset.ini>] [--first <frame>] [--last <frame>]
//                            [--fps <rate>] [--codec h264|hevc] [--height <rows>]
//                            [--bitrate <megabits a second>] [--warmup <seconds>]
//                            [--no-sound] [--digest] [--timeout 120] [--max-frame-ms 250]
//
// Without --preset the recording is exported as it was recorded. With one, effects run
// where Effects over UI runs them in the game, on each recorded frame with its depth,
// clip planes and time, from the warm-up's start (PSExportPlan.h). Frames count from 0
// as recorded, and the last is included. The game's sound is placed by host time
// (PSClipSound.h). Progress goes to stdout as "progress <frames written> <frames>", and
// --digest adds a hash of the frames as they went to the encoder. SIGINT or SIGTERM
// stops the export and removes what it wrote.

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

constexpr int kCancelled = 130;
constexpr double kProgressSeconds = 0.25;

volatile std::sig_atomic_t g_stop = 0;

void request_stop(int) {
   g_stop = 1;
}

struct Options {
   fs::path clip;
   fs::path out;
   fs::path preset;
   PSExportRequest request;
   bool hevc = false;
   uint32_t bit_rate = 0;  // 0 picks one for the size and rate
   bool sound = true;
   bool digest = false;
   double timeout_seconds = 120.0;
   double max_frame_ms = 250.0;
};

bool parse_number(const std::string &text, double &value) {
   char *end = nullptr;
   value = std::strtod(text.c_str(), &end);

   return !text.empty() && end != nullptr && *end == '\0' && std::isfinite(value);
}

bool parse(int argc, char **argv, Options &options) {
   for (int index = 2; index < argc; index++) {
      std::string argument = argv[index];

      if (argument == "--no-sound" || argument == "--digest") {
         options.sound = options.sound && argument != "--no-sound";
         options.digest = options.digest || argument == "--digest";
         continue;
      }

      if (index + 1 >= argc) {
         fprintf(stderr, "%s needs a value\n", argument.c_str());

         return false;
      }

      std::string value = argv[++index];
      double number = 0.0;
      bool numeric = parse_number(value, number);
      bool whole = numeric && number >= 0.0 && number <= 4294967295.0 && number == std::floor(number);

      if (argument == "--clip") {
         options.clip = fs::u8path(value);
      } else if (argument == "--out") {
         options.out = fs::u8path(value);
      } else if (argument == "--preset") {
         options.preset = fs::u8path(value);
      } else if (argument == "--first" && whole) {
         options.request.first = uint32_t(number);
      } else if (argument == "--last" && whole) {
         options.request.last = uint32_t(number);
      } else if (argument == "--fps" && whole && number >= 1.0) {
         options.request.fps = uint32_t(number);
      } else if (argument == "--height" && whole) {
         options.request.height = uint32_t(number);
      } else if (argument == "--warmup" && numeric && number >= 0.0) {
         options.request.warmup_seconds = number;
      } else if (argument == "--bitrate" && numeric && number > 0.0 && number < 4000.0) {
         options.bit_rate = uint32_t(std::llround(number * 1.0e6));
      } else if (argument == "--codec" && (value == "h264" || value == "hevc")) {
         options.hevc = value == "hevc";
      } else if (argument == "--timeout" && numeric && number > 0.0) {
         options.timeout_seconds = number;
      } else if (argument == "--max-frame-ms" && numeric && number >= 0.0) {
         options.max_frame_ms = number;
      } else {
         fprintf(stderr, "%s %s is not understood\n", argument.c_str(), value.c_str());

         return false;
      }
   }

   return !options.clip.empty() && !options.out.empty();
}

// FNV-1a over 8-byte words of each row as it went to the encoder.
uint64_t digest_rows(uint64_t hash, const uint8_t *base, size_t row_bytes, size_t stride, size_t rows) {
   constexpr uint64_t kPrime = 1099511628211ull;

   for (size_t row = 0; row < rows; row++) {
      const uint8_t *bytes = base + row * stride;
      size_t offset = 0;

      for (; offset + 8 <= row_bytes; offset += 8) {
         uint64_t word = 0;
         std::memcpy(&word, bytes + offset, sizeof(word));
         hash = (hash ^ word) * kPrime;
      }

      for (; offset < row_bytes; offset++) {
         hash = (hash ^ bytes[offset]) * kPrime;
      }
   }

   return hash;
}

void print_progress(size_t written, size_t total) {
   printf("progress %zu %zu\n", written, total);
   fflush(stdout);
}

}  // namespace

int ps_render_export_command(int argc, char **argv) {
   Options options;

   if (!parse(argc, argv, options)) {
      fprintf(stderr, "usage: prismshade-render export --clip <recording.prismclip> --out <video.mp4|.m4v|.mov> "
                      "[--preset <preset.ini>] [--first <frame>] [--last <frame>] [--fps <rate>] "
                      "[--codec h264|hevc] [--height <rows>] [--bitrate <megabits a second>] "
                      "[--warmup <seconds>] [--no-sound] [--digest] [--timeout 120] [--max-frame-ms 250]\n");

      return 2;
   }

   if (!ps_export_container_known(options.out)) {
      fprintf(stderr, "%s is not a .mp4, .m4v or .mov file\n", options.out.c_str());

      return 2;
   }

   std::signal(SIGINT, request_stop);
   std::signal(SIGTERM, request_stop);

   Clock::time_point started = Clock::now();
   PSClip clip = ps_clip_open(options.clip);

   if (!clip.valid) {
      fprintf(stderr, "%s cannot be exported: %s\n", options.clip.c_str(), clip.problem.c_str());

      return 1;
   }

   bool effects = !options.preset.empty();

   // Without effects nothing keeps history, so nothing warms up.
   if (!effects) {
      options.request.warmup_seconds = 0.0;
   }

   PSExportPlan plan = ps_export_plan(clip, options.request);

   if (!plan.valid) {
      fprintf(stderr, "%s cannot be exported: %s\n", options.clip.c_str(), plan.problem.c_str());

      return 1;
   }

   std::string problem;
   PSClipGpu gpu;
   PSClipReader reader;

   if (!ps_clip_gpu_make(gpu, clip.info, plan.width, plan.height, plan.crop_width, plan.crop_height, problem) || !reader.open(options.clip, clip, plan.warmup_first, problem)) {
      fprintf(stderr, "%s cannot be exported: %s\n", options.clip.c_str(), problem.c_str());

      return 1;
   }

   printf("export %zu frames at %u fps, %ux%u %s, from recorded frames %u to %u after %u of warm-up\n",
          plan.shown.size(), plan.fps, plan.width, plan.height, options.hevc ? "HEVC" : "H.264", plan.first, plan.last,
          plan.first - plan.warmup_first);

   PSClipSoundReader sound;
   PSExportSettings settings;
   settings.out = options.out;
   settings.hevc = options.hevc;
   settings.width = plan.width;
   settings.height = plan.height;
   settings.fps = plan.fps;
   settings.frames = plan.shown.size();
   settings.bit_rate = options.bit_rate != 0 ? options.bit_rate
                                             : ps_export_bit_rate(plan.width, plan.height, plan.fps, options.hevc);
   settings.stopped = [] { return g_stop != 0; };

   std::string sound_problem;
   bool has_sound = options.sound && sound.open(options.clip, plan.origin_ns, sound_problem);
   bool sound_encodable = has_sound && (sound.channels() == 1 || sound.channels() == 2)
      && sound.sample_rate() == std::floor(sound.sample_rate());

   if (sound_encodable) {
      settings.sample_rate = sound.sample_rate();
      settings.channels = sound.channels();
      settings.sound = [&sound](uint64_t first, size_t count, float *out) { sound.read(first, count, out); };
      printf("sound: %.0f Hz, %u channel%s\n", sound.sample_rate(), sound.channels(), sound.channels() == 1 ? "" : "s");
   } else if (has_sound) {
      printf("sound: none, %.0f Hz with %u channels cannot be encoded\n", sound.sample_rate(), sound.channels());
   } else if (!options.sound) {
      printf("sound: none, left out\n");
   } else if (clip.info.audio) {
      printf("sound: none, %s\n", sound_problem.c_str());
   } else {
      printf("sound: none recorded\n");
   }

   fflush(stdout);

   PSClipDecoded decoded;
   size_t expected_drawn = 0;

   if (effects) {
      if (!ps_render_start_runtime(options.preset)) {
         return 1;
      }

      auto rendered_begin = clip.frames.begin() + plan.warmup_first;
      auto rendered_end = clip.frames.begin() + plan.last + 1;
      bool needs_depth = std::any_of(rendered_begin, rendered_end, [](const PSClipFrame &frame) {
         return (frame.flags & kPSClipFrameDepthValid) != 0;
      });
      bool settled = false;
      auto time_left = [&started, &options]() {
         return std::chrono::duration<double>(Clock::now() - started).count() < options.timeout_seconds;
      };

      if (!ps_clip_decode(reader, plan.warmup_first, decoded, problem)) {
         fprintf(stderr, "%s cannot be exported: %s\n", options.clip.c_str(),
                 problem.empty() ? "its first frame could not be read" : problem.c_str());

         return 1;
      }

      while (!settled && !g_stop && time_left()) {
         bool encoded = false;
         bool primed = ps_clip_upload(decoded.color, gpu.scene, "color.mov", problem)
            && ps_clip_upload(decoded.depth, gpu.depth_codes, "depth.mov", problem)
            && ps_clip_render(gpu, clip, plan.warmup_first, true, true, options.max_frame_ms, encoded, problem);

         if (!primed) {
            fprintf(stderr, "%s\n", problem.c_str());

            return 1;
         }

         settled = ps_clip_effects_settled(encoded, needs_depth, gpu.device, expected_drawn);

         if (!settled) {
            std::this_thread::sleep_for(std::chrono::milliseconds(16));
         }
      }

      ps_render_print_effects();

      PSFXRuntimeSummary summary = ps_fx_summary();

      if (g_stop) {
         printf("cancelled\n");

         return kCancelled;
      }

      if (!settled) {
         fprintf(stderr, "the effects were not ready within %.0f s: %s\n", options.timeout_seconds,
                 summary.bypass_reason.empty() ? "they did not all draw" : summary.bypass_reason.c_str());

         return 1;
      }

      if (!summary.fault_notice.empty()) {
         fprintf(stderr, "%s\n", summary.fault_notice.c_str());

         return 1;
      }

      if (summary.preset_missing_effects) {
         printf("warning: the preset uses effects that are not installed; the export leaves them out\n");
      }

      ps_render_print_failed_effect_warnings();

      if (!summary.blocked_notice.empty()) {
         printf("warning: %s\n", summary.blocked_notice.c_str());
      }

      id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
      ps_fx_reset_history(command_buffer);
      [command_buffer commit];
      [command_buffer waitUntilCompleted];
   }

   PSExportWriter writer;

   if (!writer.open(settings, problem)) {
      fprintf(stderr, "%s\n", problem.c_str());

      return 1;
   }

   id<MTLTexture> encoded_source = gpu.scaled != nil ? gpu.scaled : gpu.scene;
   uint64_t digest = 14695981039346656037ull;
   uint32_t next_render = plan.warmup_first;
   size_t written = 0;
   bool ended_early = false;
   Clock::time_point reported = Clock::now();

   for (size_t output = 0; output < plan.shown.size() && !g_stop && !ended_early; output++) {
      while (next_render <= plan.shown[output] && !g_stop) {
         bool encoded = false;

         if (!ps_clip_decode(reader, next_render, decoded, problem)) {
            ended_early = problem.empty();

            if (!ended_early) {
               fprintf(stderr, "%s\n", problem.c_str());

               return 1;
            }

            break;
         }

         bool rendered = ps_clip_upload(decoded.color, gpu.scene, "color.mov", problem)
            && (!effects || ps_clip_upload(decoded.depth, gpu.depth_codes, "depth.mov", problem))
            && ps_clip_render(gpu, clip, next_render, effects, false, options.max_frame_ms, encoded, problem);

         if (!rendered) {
            fprintf(stderr, "%s\n", problem.c_str());

            return 1;
         }

         bool all_drawn = !effects || expected_drawn == 0
            || (encoded && ps_fx_summary().techniques_last_frame == expected_drawn);

         if (!all_drawn) {
            std::string notice = ps_fx_summary().fault_notice;
            fprintf(stderr, "stopped at frame %u: not every effect drew%s%s\n", next_render, notice.empty() ? "" : ": ",
                    notice.c_str());

            return 1;
         }

         next_render++;
      }

      if (ended_early || g_stop) {
         break;
      }

      CVPixelBufferRef frame = writer.make_frame(problem);

      if (frame == nullptr) {
         fprintf(stderr, "%s\n", problem.c_str());

         return 1;
      }

      CVPixelBufferLockBaseAddress(frame, 0);

      uint8_t *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(frame));
      size_t stride = CVPixelBufferGetBytesPerRow(frame);

      [encoded_source getBytes:base bytesPerRow:stride fromRegion:MTLRegionMake2D(0, 0, plan.width, plan.height)
                   mipmapLevel:0];

      if (options.digest) {
         digest = digest_rows(digest, base, size_t(plan.width) * 4, stride, plan.height);
      }

      CVPixelBufferUnlockBaseAddress(frame, 0);

      if (!writer.append_frame(frame, output, problem)) {
         if (g_stop) {
            break;
         }

         fprintf(stderr, "%s\n", problem.c_str());

         return 1;
      }

      written++;

      bool report = std::chrono::duration<double>(Clock::now() - reported).count() >= kProgressSeconds;

      if (report) {
         print_progress(written, plan.shown.size());
         reported = Clock::now();
      }
   }

   if (g_stop) {
      writer.cancel();
      printf("cancelled\n");

      return kCancelled;
   }

   if (written == 0) {
      fprintf(stderr, "no frame could be read from the recording\n");

      return 1;
   }

   if (ended_early) {
      printf("the recording's movies end at frame %u; the export stops there\n", next_render);
   }

   if (!writer.finish(written, problem)) {
      if (g_stop) {
         writer.cancel();
         printf("cancelled\n");

         return kCancelled;
      }

      fprintf(stderr, "%s\n", problem.c_str());

      return 1;
   }

   print_progress(written, written);

   if (options.digest) {
      printf("digest %016llx\n", static_cast<unsigned long long>(digest));
   }

   double seconds = std::chrono::duration<double>(Clock::now() - started).count();
   printf("exported %s in %.2f s\n", options.out.c_str(), seconds);

   return 0;
}
