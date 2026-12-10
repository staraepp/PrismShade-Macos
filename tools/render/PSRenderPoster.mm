#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>

#include "PSClipFormat.h"
#include "PSRenderHost.h"

// prismshade-render poster: one recorded frame as a JPEG, for the launcher's list of
// recordings.
//
//   prismshade-render poster --clip <recording.prismclip> --out <poster.jpg>
//                            [--frame <index>] [--height 360]
//
// Without --frame it takes the frame a third of the way through, past a recording's
// first moments. The frame is as recorded, without effects, scaled down to at most
// --height rows. It is written beside --out and renamed into place.

namespace fs = std::filesystem;

namespace {

constexpr double kPosterFraction = 1.0 / 3.0;
constexpr double kJpegQuality = 0.85;
constexpr uint32_t kMaxHeight = 2160;

// A frame is asked for just after its own time, well inside its duration at any
// recorded rate, so the movie's rounding of times never lands on the frame before.
constexpr double kInsideFrameSeconds = 0.0005;

struct Options {
   fs::path clip;
   fs::path out;
   int64_t frame = -1;  // -1 takes the frame a third of the way through
   uint32_t height = 360;
};

bool parse(int argc, char **argv, Options &options) {
   for (int index = 2; index < argc; index++) {
      std::string argument = argv[index];

      if (index + 1 >= argc) {
         fprintf(stderr, "%s needs a value\n", argument.c_str());

         return false;
      }

      std::string value = argv[++index];
      char *end = nullptr;
      double number = std::strtod(value.c_str(), &end);
      bool whole = !value.empty() && *end == '\0' && number >= 0.0 && number == std::floor(number);

      if (argument == "--clip") {
         options.clip = fs::u8path(value);
      } else if (argument == "--out") {
         options.out = fs::u8path(value);
      } else if (argument == "--frame" && whole && number <= 4294967295.0) {
         options.frame = int64_t(number);
      } else if (argument == "--height" && whole && number >= 2.0 && number <= kMaxHeight) {
         options.height = uint32_t(number);
      } else {
         fprintf(stderr, "%s %s is not understood\n", argument.c_str(), value.c_str());

         return false;
      }
   }

   return !options.clip.empty() && !options.out.empty();
}

std::string describe(NSError *error) {
   return error != nil ? std::string(error.localizedDescription.UTF8String) : std::string("unknown error");
}

// The movie's frame at `seconds`, scaled down to fit `height` rows. Retained for the
// caller to release.
CGImageRef frame_image(const fs::path &movie, double seconds, uint32_t height, std::string &problem) {
   NSURL *url = [NSURL fileURLWithPath:@(movie.c_str())];
   AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
   AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
   generator.requestedTimeToleranceBefore = kCMTimeZero;
   generator.requestedTimeToleranceAfter = kCMTimeZero;
   generator.maximumSize = CGSizeMake(CGFloat(height) * 4.0, CGFloat(height));

   __block CGImageRef image = nullptr;
   __block NSError *failure = nil;
   dispatch_semaphore_t done = dispatch_semaphore_create(0);
   CMTime time = CMTimeMakeWithSeconds(seconds, 600000);

   [generator generateCGImageAsynchronouslyForTime:time
                                 completionHandler:^(CGImageRef made, CMTime, NSError *error) {
                                    image = made != nullptr ? CGImageRetain(made) : nullptr;
                                    failure = error;
                                    dispatch_semaphore_signal(done);
                                 }];
   dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

   if (image == nullptr) {
      problem = movie.filename().string() + " has no frame to show: " + describe(failure);
   }

   return image;
}

bool write_jpeg(CGImageRef image, const fs::path &out, std::string &problem) {
   fs::path partial = out.parent_path() / ("." + out.filename().string() + ".partial");
   NSURL *url = [NSURL fileURLWithPath:@(partial.c_str())];
   CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, nullptr);

   if (destination == nullptr) {
      problem = "could not write " + partial.string();

      return false;
   }

   NSDictionary *properties = @{(id)kCGImageDestinationLossyCompressionQuality: @(kJpegQuality)};
   CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);

   bool written = CGImageDestinationFinalize(destination);
   CFRelease(destination);
   std::error_code error;

   if (written) {
      fs::rename(partial, out, error);
   }

   if (!written || error) {
      fs::remove(partial, error);
      problem = "could not write " + out.string();

      return false;
   }

   return true;
}

}  // namespace

int ps_render_poster_command(int argc, char **argv) {
   Options options;

   if (!parse(argc, argv, options)) {
      fprintf(stderr, "usage: prismshade-render poster --clip <recording.prismclip> --out <poster.jpg> "
                      "[--frame <index>] [--height 360]\n");

      return 2;
   }

   PSClip clip = ps_clip_open(options.clip);

   if (!clip.valid) {
      fprintf(stderr, "%s has no poster: %s\n", options.clip.c_str(), clip.problem.c_str());

      return 1;
   }

   if (clip.frames.empty()) {
      fprintf(stderr, "%s has no poster: it holds no frames\n", options.clip.c_str());

      return 1;
   }

   size_t last = clip.frames.size() - 1;
   size_t third = size_t(std::floor(double(last) * kPosterFraction));
   size_t index = options.frame >= 0 ? size_t(options.frame) : third;

   if (index > last) {
      fprintf(stderr, "%s has no frame %zu; its last is %zu\n", options.clip.c_str(), index, last);

      return 1;
   }

   double seconds = double(clip.frames[index].host_time_ns - clip.frames.front().host_time_ns) / 1.0e9;
   std::string problem;
   CGImageRef image = frame_image(options.clip / kPSClipColorFile, seconds + kInsideFrameSeconds, options.height,
                                  problem);
   bool written = image != nullptr && write_jpeg(image, options.out, problem);

   if (image != nullptr) {
      CGImageRelease(image);
   }

   if (!written) {
      fprintf(stderr, "%s\n", problem.c_str());

      return 1;
   }

   printf("poster %s from frame %zu\n", options.out.c_str(), index);

   return 0;
}
