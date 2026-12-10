#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <notify.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <thread>
#include <vector>

#include "PSClipFormat.h"
#include "PSRecorder.h"

// Records synthetic frames through the game's recorder on the GPU and reads the clip
// back as prismshade-render will: opaque color within a step of 8-bit, depth codes as
// the CPU makes them at the depth's own size, frame times, the frame-rate cap, dropped
// frames, the launcher's sound report, and a clip whose process died while recording. Frames arrive at 120 Hz at
// most, the fastest Roblox presents. Needs a Metal device; takes about fifteen seconds.

namespace fs = std::filesystem;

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

uint32_t hash(uint32_t x, uint32_t y, uint32_t f) {
   uint32_t value = x * 73856093u ^ y * 19349663u ^ f * 83492791u;
   value ^= value >> 13;
   value *= 0x5bd1e995u;
   value ^= value >> 15;

   return value;
}

struct Frame {
   std::vector<uint8_t> bgra;
   std::vector<float> depth;
};

Frame make_frame(uint32_t width, uint32_t height, uint32_t index) {
   Frame frame;
   frame.bgra.resize(size_t(width) * height * 4);
   frame.depth.resize(size_t(width) * height);

   for (uint32_t y = 0; y < height; y++) {
      for (uint32_t x = 0; x < width; x++) {
         size_t pixel = size_t(y) * width + x;
         uint32_t noise = hash(x, y, index);

         frame.bgra[pixel * 4 + 0] = uint8_t((x * 255) / std::max(1u, width - 1));
         frame.bgra[pixel * 4 + 1] = uint8_t((y * 255) / std::max(1u, height - 1));
         // The right half carries fine noise, which ProRes quantizes; the left half is
         // smooth, where the stored frame must match the presented one.
         bool textured = x >= width / 2;
         frame.bgra[pixel * 4 + 2] = uint8_t((textured ? (noise & 63) : 0) + index * 3);
         frame.bgra[pixel * 4 + 3] = 255;

         bool sky = x < width / 8;
         double exponent = -18.0 * double(x + y) / double(width + height) - double(noise & 7) * 0.01;
         frame.depth[pixel] = sky ? 0.0f : float(std::exp2(exponent));
      }
   }

   return frame;
}

struct Textures {
   id<MTLTexture> color;
   id<MTLTexture> depth;
};

id<MTLTexture> upload_depth(id<MTLDevice> device, const Frame &frame, uint32_t width, uint32_t height) {
   MTLTextureDescriptor *depth = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                  width:width height:height mipmapped:NO];
   depth.usage = MTLTextureUsageShaderRead;
   depth.storageMode = MTLStorageModeShared;

   id<MTLTexture> texture = [device newTextureWithDescriptor:depth];
   [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:frame.depth.data()
              bytesPerRow:width * 4];

   return texture;
}

Textures upload(id<MTLDevice> device, const Frame &frame, uint32_t width, uint32_t height) {
   MTLTextureDescriptor *color = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:width height:height mipmapped:NO];
   color.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   color.storageMode = MTLStorageModeShared;

   Textures textures;
   textures.color = [device newTextureWithDescriptor:color];
   textures.depth = upload_depth(device, frame, width, height);

   [textures.color replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:frame.bgra.data()
                     bytesPerRow:width * 4];

   return textures;
}

bool wait_until_idle(double seconds) {
   auto deadline = std::chrono::steady_clock::now() + std::chrono::duration<double>(seconds);

   while (std::chrono::steady_clock::now() < deadline) {
      if (ps_recorder_status().phase == PSRecorderPhase::idle) {
         return true;
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(10));
   }

   return false;
}

bool wait_until_recording(id<MTLCommandQueue> queue, const Textures &textures, double seconds) {
   auto deadline = std::chrono::steady_clock::now() + std::chrono::duration<double>(seconds);

   while (std::chrono::steady_clock::now() < deadline) {
      PSRecorderPhase phase = ps_recorder_status().phase;

      if (phase == PSRecorderPhase::recording) {
         return true;
      }

      if (phase == PSRecorderPhase::idle) {
         return false;
      }

      id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
      PSRecorderFrame frame;
      frame.color = textures.color;
      frame.depth = textures.depth;

      if (ps_recorder_encode(command_buffer, frame)) {
         [command_buffer commit];
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(5));
   }

   return false;
}

bool present(id<MTLCommandQueue> queue, const Textures &textures, bool with_depth, bool wait) {
   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
   PSRecorderFrame frame;
   frame.color = textures.color;
   frame.depth = with_depth ? textures.depth : nil;
   frame.near_plane = 0.1f;
   frame.far_plane = 3000.0f;

   bool encoded = ps_recorder_encode(command_buffer, frame);

   [command_buffer commit];

   if (wait) {
      [command_buffer waitUntilCompleted];
   }

   return encoded;
}

struct Decoded {
   uint32_t width = 0;
   uint32_t height = 0;
   std::vector<std::vector<uint16_t>> pixels;  // RGBA, 16 bits a channel
   std::vector<double> times;
};

Decoded decode(const fs::path &movie) {
   Decoded decoded;
   AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(movie.c_str())] options:nil];
   AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;

   if (track == nil) {
      return decoded;
   }

   NSError *error = nil;
   AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
   NSDictionary *settings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_64RGBALE)};
   AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track
                                                                                  outputSettings:settings];
   output.alwaysCopiesSampleData = NO;
   [reader addOutput:output];

   if (![reader startReading]) {
      return decoded;
   }

   while (CMSampleBufferRef sample = [output copyNextSampleBuffer]) {
      CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);

      if (buffer != nullptr) {
         CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);

         uint32_t width = uint32_t(CVPixelBufferGetWidth(buffer));
         uint32_t height = uint32_t(CVPixelBufferGetHeight(buffer));
         size_t row_bytes = CVPixelBufferGetBytesPerRow(buffer);
         const uint8_t *base = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
         std::vector<uint16_t> pixels(size_t(width) * height * 4);

         for (uint32_t y = 0; y < height; y++) {
            std::memcpy(pixels.data() + size_t(y) * width * 4, base + y * row_bytes, size_t(width) * 8);
         }

         CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);

         decoded.width = width;
         decoded.height = height;
         decoded.pixels.push_back(std::move(pixels));
         decoded.times.push_back(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)));
      }

      CFRelease(sample);
   }

   return decoded;
}

double linear(double encoded) {
   return encoded <= 0.04045 ? encoded / 12.92 : std::pow((encoded + 0.055) / 1.055, 2.4);
}

double encoded_from_linear(double value) {
   return value <= 0.0031308 ? value * 12.92 : 1.055 * std::pow(value, 1.0 / 2.4) - 0.055;
}

struct ColorComparison {
   int smooth_worst = 0;  // left half, where ProRes keeps every step
   int textured_worst = 0;  // right half, fine noise ProRes quantizes
   double textured_mean = 0.0;
   bool opaque = true;
};

// The stored frame against the source frame: a straight copy at the same size, or a
// 2x2 box in linear light at half size.
ColorComparison compare_color(const std::vector<uint16_t> &stored, uint32_t width, uint32_t height,
                              const Frame &source, uint32_t source_width) {
   ColorComparison result;
   uint32_t scale = source_width / width;
   double textured_sum = 0.0;
   size_t textured_count = 0;

   for (uint32_t y = 0; y < height; y++) {
      for (uint32_t x = 0; x < width; x++) {
         const uint16_t *pixel = stored.data() + (size_t(y) * width + x) * 4;

         for (int channel = 0; channel < 3; channel++) {
            int source_channel = 2 - channel;
            double expected = 0.0;

            for (uint32_t dy = 0; dy < scale; dy++) {
               for (uint32_t dx = 0; dx < scale; dx++) {
                  size_t texel = size_t(y * scale + dy) * source_width + (x * scale + dx);
                  double value = source.bgra[texel * 4 + size_t(source_channel)] / 255.0;
                  expected += scale > 1 ? linear(value) : value;
               }
            }

            expected /= double(scale * scale);
            expected = scale > 1 ? encoded_from_linear(expected) : expected;

            int stored_8 = int(std::lround(pixel[channel] / 257.0));
            int error = std::abs(stored_8 - int(std::lround(expected * 255.0)));
            bool textured = x * scale + scale >= source_width / 2;

            if (textured) {
               result.textured_worst = std::max(result.textured_worst, error);
               textured_sum += error;
               textured_count++;
            } else {
               result.smooth_worst = std::max(result.smooth_worst, error);
            }
         }

         result.opaque = result.opaque && pixel[3] == 65535;
      }
   }

   result.textured_mean = textured_count > 0 ? textured_sum / double(textured_count) : 0.0;

   return result;
}

// The depth texel a stored depth pixel takes on one axis, when depth covers a stored
// color frame of frame_size whose content fills it. A centre on a texel edge takes the
// texel after it.
uint32_t depth_texel(uint32_t stored, uint32_t stored_size, uint32_t frame_size, uint32_t source_size) {
   double local = (double(stored) + 0.5) * double(frame_size) / double(stored_size);
   double uv = local / double(frame_size);

   return std::min(source_size - 1, uint32_t(uv * double(source_size) + 1.0 / 64.0));
}

struct DepthComparison {
   int code_worst = 0;
   bool black = true;  // depth.mov's color channels carry nothing
};

DepthComparison compare_depth(const std::vector<uint16_t> &stored, uint32_t width, uint32_t height,
                              uint32_t frame_width, uint32_t frame_height, const Frame &source,
                              uint32_t source_width, uint32_t source_height, bool with_depth) {
   DepthComparison result;

   for (uint32_t y = 0; y < height; y++) {
      for (uint32_t x = 0; x < width; x++) {
         const uint16_t *pixel = stored.data() + (size_t(y) * width + x) * 4;
         uint32_t texel_x = depth_texel(x, width, frame_width, source_width);
         uint32_t texel_y = depth_texel(y, height, frame_height, source_height);
         float depth = source.depth[size_t(texel_y) * source_width + texel_x];
         int expected_code = with_depth ? ps_clip_depth_code(depth) : 0;

         result.code_worst = std::max(result.code_worst, std::abs(int(pixel[3]) - expected_code));
         result.black = result.black && pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 0;
      }
   }

   return result;
}

void check_same_size(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   const uint32_t width = 641;
   const uint32_t height = 361;
   const uint32_t frame_count = 30;
   std::vector<Frame> frames;

   for (uint32_t index = 0; index < frame_count; index++) {
      frames.push_back(make_frame(width, height, index));
   }

   PSRecordOptions options;
   options.max_height = 0;
   options.frame_rate_cap = 0;

   expect(ps_recorder_start(options), "a recording starts");
   expect(!ps_recorder_start(options), "a second recording does not start while one runs");
   expect(ps_recorder_capturing(), "the recorder captures from the start, so effects pause");

   Textures first = upload(device, frames[0], width, height);
   expect(wait_until_recording(queue, first, 5.0), "the clip opens at the first frame: " + ps_recorder_status().message);
   expect(ps_recorder_phase() == PSRecorderPhase::recording, "the phase alone agrees with the status");

   // A clip's encoder sessions hold its first frames for up to about 90 ms while they
   // start, longer than six buffers last at 120 a second, so the first frames come at
   // 30 a second and the rest at 120.
   const uint32_t starting_frames = 8;

   for (uint32_t index = 0; index < frame_count; index++) {
      Textures textures = upload(device, frames[index], width, height);
      bool with_depth = index != 7;
      bool encoders_starting = index < starting_frames;

      expect(present(queue, textures, with_depth, true), "frame " + std::to_string(index) + " is captured");
      std::this_thread::sleep_for(std::chrono::microseconds(encoders_starting ? 33333 : 8333));
   }

   ps_recorder_stop("the check ended");
   expect(!ps_recorder_capturing(), "capture ends at stop");
   expect(wait_until_idle(10.0), "the clip closes");

   PSRecorderStatus status = ps_recorder_status();
   expect(!status.failed, "the recording ends without an error: " + status.message);
   expect(status.frames == frame_count && status.dropped == 0, "every frame was kept");

   PSClip clip = ps_clip_open(status.clip);
   expect(clip.valid, "the clip opens: " + clip.problem);
   expect(!clip.interrupted && clip.info.state == "complete", "the clip is complete");
   expect(clip.info.frames == frame_count && clip.frames.size() == frame_count, "frames.bin holds every frame");
   expect(clip.info.width == width && clip.info.height == height, "the clip keeps the odd presented size");
   expect(clip.info.depth_width == width && clip.info.depth_height == height, "depth keeps the same size");
   expect(clip.info.stop_reason == "the check ended", "the stop reason is kept");

   std::error_code size_error;
   uintmax_t movie_bytes = fs::file_size(fs::path(status.clip) / kPSClipColorFile, size_error) +
                           fs::file_size(fs::path(status.clip) / kPSClipDepthFile, size_error);
   double clip_seconds = double(clip.info.duration_ns) / 1.0e9;
   expect(!size_error && status.bytes == movie_bytes, "the status gives the size of both movies");
   expect(std::fabs(status.seconds - clip_seconds) < 1.0e-6,
          "the status gives the closed clip's duration: " + std::to_string(status.seconds) + " s against " +
             std::to_string(clip_seconds) + " s");

   Decoded decoded = decode(fs::path(status.clip) / kPSClipColorFile);
   Decoded depth = decode(fs::path(status.clip) / kPSClipDepthFile);
   expect(decoded.pixels.size() == frame_count, "color.mov holds " + std::to_string(decoded.pixels.size())
                                                   + " frames of " + std::to_string(frame_count));
   expect(depth.pixels.size() == frame_count, "depth.mov holds " + std::to_string(depth.pixels.size())
                                                 + " frames of " + std::to_string(frame_count));
   expect(depth.width == width && depth.height == height, "depth.mov is the depth's own size");

   ColorComparison worst;
   DepthComparison worst_depth;
   bool flags_right = true;
   bool times_right = true;
   size_t compared = std::min({decoded.pixels.size(), depth.pixels.size(), size_t(frame_count)});

   for (size_t index = 0; index < compared; index++) {
      bool with_depth = index != 7;
      ColorComparison comparison = compare_color(decoded.pixels[index], decoded.width, decoded.height,
                                                 frames[index], width);
      DepthComparison depth_comparison = compare_depth(depth.pixels[index], depth.width, depth.height, width,
                                                       height, frames[index], width, height, with_depth);
      worst.smooth_worst = std::max(worst.smooth_worst, comparison.smooth_worst);
      worst.textured_worst = std::max(worst.textured_worst, comparison.textured_worst);
      worst.textured_mean = std::max(worst.textured_mean, comparison.textured_mean);
      worst.opaque = worst.opaque && comparison.opaque;
      worst_depth.code_worst = std::max(worst_depth.code_worst, depth_comparison.code_worst);
      worst_depth.black = worst_depth.black && depth_comparison.black;

      const PSClipFrame &record = clip.frames[index];
      bool depth_flag = (record.flags & kPSClipFrameDepthValid) != 0;
      flags_right = flags_right && depth_flag == with_depth && record.near_plane == 0.1f
         && record.far_plane == 3000.0f && (record.flags & kPSClipFrameReversedZ) != 0;

      double recorded = double(record.host_time_ns - clip.frames[0].host_time_ns) / 1.0e9;
      times_right = times_right && std::fabs(recorded - decoded.times[index]) < 1.0 / 30000.0
         && decoded.times[index] == depth.times[index];
   }

   std::printf("same size: smooth color worst %d, textured worst %d mean %.3f of 255, depth code worst %d\n",
               worst.smooth_worst, worst.textured_worst, worst.textured_mean, worst_depth.code_worst);
   expect(worst.smooth_worst <= 1, "smooth color is within one 8-bit step");
   expect(worst.textured_worst <= 8 && worst.textured_mean <= 1.0, "noise keeps ProRes 4444's small error");
   expect(worst.opaque, "color.mov is opaque, so players show the frame itself");
   expect(worst_depth.code_worst <= 1, "depth codes match the CPU's within one");
   expect(worst_depth.black, "depth.mov carries depth in alpha alone");
   expect(flags_right, "each record keeps its clip planes and depth validity");
   expect(times_right, "movie times follow the recorded host times");
}

void check_half_size(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   const uint32_t width = 1280;
   const uint32_t height = 720;
   Frame source = make_frame(width, height, 3);
   Textures textures = upload(device, source, width, height);

   PSRecordOptions options;
   options.max_height = 360;
   options.frame_rate_cap = 0;

   expect(ps_recorder_start(options), "a scaled recording starts");
   expect(wait_until_recording(queue, textures, 5.0), "the scaled clip opens");

   for (int index = 0; index < 5; index++) {
      present(queue, textures, true, true);
   }

   ps_recorder_stop("the check ended");
   expect(wait_until_idle(10.0), "the scaled clip closes");

   PSRecorderStatus status = ps_recorder_status();
   Decoded decoded = decode(fs::path(status.clip) / kPSClipColorFile);
   Decoded depth = decode(fs::path(status.clip) / kPSClipDepthFile);
   bool sized = decoded.width == 640 && decoded.height == 360 && !decoded.pixels.empty();
   bool depth_sized = depth.width == 640 && depth.height == 360 && !depth.pixels.empty();

   expect(sized, "a 1280x720 frame capped at 360 rows stores at 640x360");
   expect(depth_sized, "depth larger than the stored frame shrinks to it");

   if (sized && depth_sized) {
      ColorComparison comparison = compare_color(decoded.pixels[0], 640, 360, source, width);
      DepthComparison depth_comparison = compare_depth(depth.pixels[0], 640, 360, 640, 360, source, width, height,
                                                       true);
      std::printf("half size: smooth color worst %d, textured worst %d mean %.3f of 255, depth code worst %d\n",
                  comparison.smooth_worst, comparison.textured_worst, comparison.textured_mean,
                  depth_comparison.code_worst);
      expect(comparison.smooth_worst <= 1, "each stored pixel is the 2x2 average in linear light");
      expect(comparison.textured_worst <= 8 && comparison.textured_mean <= 1.0, "averaged noise stays close");
      expect(depth_comparison.code_worst <= 1, "depth is the texel under each stored pixel's centre");
   }
}

// Roblox may draw depth at a lower size than the presented frame; the clip keeps it at
// that size rather than enlarging it.
void check_own_depth_size(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   Frame color_source = make_frame(640, 360, 4);
   Frame depth_source = make_frame(320, 180, 6);
   Textures textures = upload(device, color_source, 640, 360);
   textures.depth = upload_depth(device, depth_source, 320, 180);

   PSRecordOptions options;
   options.max_height = 0;
   options.frame_rate_cap = 0;

   expect(ps_recorder_start(options), "a recording with smaller depth starts");
   expect(wait_until_recording(queue, textures, 5.0), "the clip with smaller depth opens");

   for (int index = 0; index < 3; index++) {
      present(queue, textures, true, true);
   }

   ps_recorder_stop("the check ended");
   expect(wait_until_idle(10.0), "the clip with smaller depth closes");

   PSRecorderStatus status = ps_recorder_status();
   PSClip clip = ps_clip_open(status.clip);
   Decoded depth = decode(fs::path(status.clip) / kPSClipDepthFile);
   bool sized = depth.width == 320 && depth.height == 180 && !depth.pixels.empty();

   expect(clip.info.depth_width == 320 && clip.info.depth_height == 180, "clip.json gives the depth's own size");
   expect(sized, "depth.mov keeps the depth's own 320x180");

   if (sized) {
      DepthComparison comparison = compare_depth(depth.pixels[0], 320, 180, 640, 360, depth_source, 320, 180,
                                                 true);
      std::printf("own depth size: depth code worst %d\n", comparison.code_worst);
      expect(comparison.code_worst <= 1, "each stored depth pixel is its own depth texel");
   }
}

void check_frame_rate_cap(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   Frame source = make_frame(320, 180, 1);
   Textures textures = upload(device, source, 320, 180);

   PSRecordOptions options;
   options.max_height = 0;
   options.frame_rate_cap = 60;

   expect(ps_recorder_start(options), "a capped recording starts");
   expect(wait_until_recording(queue, textures, 5.0), "the capped clip opens");

   auto start = std::chrono::steady_clock::now();
   int presents = 0;

   while (std::chrono::steady_clock::now() - start < std::chrono::seconds(2)) {
      present(queue, textures, true, false);
      presents++;
      std::this_thread::sleep_until(start + std::chrono::microseconds(8333 * presents));
   }

   ps_recorder_stop("the check ended");
   expect(wait_until_idle(10.0), "the capped clip closes");

   PSRecorderStatus status = ps_recorder_status();
   uint64_t kept = status.frames + status.dropped;

   std::printf("cap: %d presents at 120 Hz over 2 s kept %llu frames (%llu dropped)\n", presents,
               (unsigned long long)status.frames, (unsigned long long)status.dropped);
   expect(kept >= 110 && kept <= 124, "a 60 fps cap takes every other 120 Hz present");
}

void check_drops(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   const uint32_t width = 3840;
   const uint32_t height = 2160;
   Frame source = make_frame(width, height, 2);
   Textures textures = upload(device, source, width, height);

   PSRecordOptions options;
   options.max_height = 0;
   options.frame_rate_cap = 0;

   expect(ps_recorder_start(options), "a 4K recording starts");
   expect(wait_until_recording(queue, textures, 5.0), "the 4K clip opens");

   int presents = 40;

   for (int index = 0; index < presents; index++) {
      present(queue, textures, true, false);
   }

   ps_recorder_stop("the check ended");
   expect(wait_until_idle(20.0), "the 4K clip closes");

   PSRecorderStatus status = ps_recorder_status();
   PSClip clip = ps_clip_open(status.clip);
   uint64_t recorded_drops = 0;

   for (const PSClipFrame &frame : clip.frames) {
      recorded_drops += frame.dropped_before;
   }

   std::printf("drops: %d presents at once kept %llu and dropped %llu (%llu before kept frames)\n", presents,
               (unsigned long long)status.frames, (unsigned long long)status.dropped,
               (unsigned long long)recorded_drops);
   expect(status.dropped > 0, "presents with no free buffer are dropped rather than waited for");
   expect(status.frames + status.dropped == uint64_t(presents), "every present is kept or counted as dropped");
   expect(clip.info.dropped_frames == status.dropped, "clip.json counts the dropped frames");
   expect(recorded_drops <= status.dropped, "records count the drops before each kept frame");
}

std::string read_text(const fs::path &path) {
   std::ifstream file(path, std::ios::binary);

   return std::string((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
}

void write_text(const fs::path &path, const std::string &text) {
   std::ofstream file(path, std::ios::binary | std::ios::trunc);
   file << text;
}

bool present_until(id<MTLCommandQueue> queue, const Textures &textures, double seconds, bool (*done)(void)) {
   auto deadline = std::chrono::steady_clock::now() + std::chrono::duration<double>(seconds);

   while (std::chrono::steady_clock::now() < deadline) {
      if (done()) {
         return true;
      }

      present(queue, textures, true, false);
      std::this_thread::sleep_for(std::chrono::milliseconds(16));
   }

   return done();
}

bool notified(int token) {
   int changed = 0;

   return notify_check(token, &changed) == NOTIFY_STATUS_OK && changed != 0;
}

// The launcher's side of game sound, played by the check: the recorder names the clip
// in the marker and posts the notification, and what the launcher writes to audio.json
// reaches the status while recording and when the clip closes.
void check_sound_report(id<MTLDevice> device, id<MTLCommandQueue> queue) {
   Frame source = make_frame(320, 180, 3);
   Textures textures = upload(device, source, 320, 180);
   fs::path marker = fs::path(ps_recorder_directory()) / ".current";
   int token = 0;

   notify_register_check("io.github.prism-shader.prismshade.recording", &token);
   notified(token);

   PSRecordOptions options;
   options.max_height = 0;
   options.frame_rate_cap = 60;
   options.audio = true;

   expect(ps_recorder_start(options), "a recording with sound starts");
   expect(wait_until_recording(queue, textures, 5.0), "the clip with sound opens");

   PSRecorderStatus opened = ps_recorder_status();
   fs::path clip = opened.clip;
   expect(notified(token), "opening the clip is posted for the launcher");
   expect(read_text(marker) == clip.string() + "\n", "the marker names the clip for the launcher");
   expect(opened.audio && opened.audio_report.state == PSClipAudioState::unknown,
          "the status has no report before the launcher answers");

   write_text(clip / kPSClipAudioInfoFile, R"({"state": "failed", "problem": "the tap stopped"})");
   bool reported = present_until(queue, textures, 3.0, [] {
      PSClipAudio report = ps_recorder_status().audio_report;

      return report.state == PSClipAudioState::failed && report.problem == "the tap stopped";
   });
   expect(reported, "the launcher's report reaches the status within about a second");

   // Stopped at once, so only the read as the clip closes can see this report.
   write_text(clip / kPSClipAudioInfoFile, R"({"state": "recording"})");
   ps_recorder_stop("the check ended");
   expect(wait_until_idle(10.0), "the clip with sound closes");

   PSRecorderStatus closed = ps_recorder_status();
   expect(closed.audio_report.state == PSClipAudioState::recording && closed.audio_report.problem.empty(),
          "the report read as the clip closes is kept");
   expect(notified(token), "closing the clip is posted for the launcher");
   expect(!fs::exists(marker), "the marker goes when the clip closes");

   notify_cancel(token);
}

// Runs in a child process: records for three seconds and exits without stopping.
int record_then_die(const fs::path &directory) {
   setenv("PS_RECORD_DIR", directory.c_str(), 1);

   id<MTLDevice> device = MTLCreateSystemDefaultDevice();
   id<MTLCommandQueue> queue = [device newCommandQueue];
   Frame source = make_frame(640, 360, 5);
   Textures textures = upload(device, source, 640, 360);

   PSRecordOptions options;
   options.max_height = 0;
   options.frame_rate_cap = 30;

   if (!ps_recorder_start(options) || !wait_until_recording(queue, textures, 5.0)) {
      return 2;
   }

   auto start = std::chrono::steady_clock::now();
   int presents = 0;

   while (std::chrono::steady_clock::now() - start < std::chrono::milliseconds(4500)) {
      present(queue, textures, true, false);
      presents++;
      std::this_thread::sleep_until(start + std::chrono::microseconds(16667 * presents));
   }

   _exit(0);
}

void check_interrupted(const char *self, const fs::path &directory) {
   fs::path died = directory / "interrupted";
   std::error_code error;
   fs::create_directories(died, error);

   std::string mode = "--record-then-die";
   std::string folder = died.string();
   char *arguments[] = {const_cast<char *>(self), mode.data(), folder.data(), nullptr};
   pid_t child = 0;
   int status = 0;

   expect(posix_spawn(&child, self, nullptr, nullptr, arguments, environ) == 0, "the recording child starts");
   waitpid(child, &status, 0);
   expect(WIFEXITED(status) && WEXITSTATUS(status) == 0, "the recording child ran until it exited");

   fs::path clip_folder;

   for (const fs::directory_entry &entry : fs::directory_iterator(died, error)) {
      if (entry.path().extension() == kPSClipExtension) {
         clip_folder = entry.path();
      }
   }

   PSClip clip = ps_clip_open(clip_folder);
   Decoded decoded = decode(clip_folder / kPSClipColorFile);
   Decoded depth = decode(clip_folder / kPSClipDepthFile);

   std::printf("interrupted: frames.bin kept %zu frames, color.mov plays %zu, depth.mov %zu\n",
               clip.frames.size(), decoded.pixels.size(), depth.pixels.size());
   expect(clip.valid && clip.interrupted, "a clip whose process died opens as interrupted: " + clip.problem);
   expect(clip.frames.size() >= 120, "frames.bin keeps the frames written before the process died");
   expect(decoded.pixels.size() >= 60, "color.mov plays up to its last whole fragment");
   expect(depth.pixels.size() >= 60, "depth.mov plays up to its last whole fragment");
   expect(decoded.pixels.size() <= clip.frames.size() && depth.pixels.size() <= clip.frames.size(),
          "the movies never have frames frames.bin lacks");
   expect(fs::exists(died / ".current"), "the current-clip marker stays for the launcher to find");
}

}  // namespace

int main(int argc, char **argv) {
   @autoreleasepool {
      if (argc == 3 && std::string(argv[1]) == "--record-then-die") {
         return record_then_die(argv[2]);
      }

      fs::path directory = fs::temp_directory_path() / ("ps_recorder_check_" + std::to_string(getpid()));
      std::error_code error;
      fs::create_directories(directory, error);
      setenv("PS_RECORD_DIR", directory.c_str(), 1);

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::fprintf(stderr, "no Metal device\n");

         return 1;
      }

      id<MTLCommandQueue> queue = [device newCommandQueue];

      check_same_size(device, queue);
      check_half_size(device, queue);
      check_own_depth_size(device, queue);
      check_frame_rate_cap(device, queue);
      check_drops(device, queue);
      check_sound_report(device, queue);
      check_interrupted(argv[0], directory);

      bool keep = getenv("PS_KEEP_CLIPS") != nullptr;

      if (!keep) {
         fs::remove_all(directory, error);
      } else {
         std::printf("clips kept in %s\n", directory.c_str());
      }

      if (g_failures != 0) {
         std::fprintf(stderr, "%d recorder check(s) failed\n", g_failures);

         return 1;
      }

      std::printf("Recorder checks passed\n");

      return 0;
   }
}
