#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

#include "PSClipReader.h"

#include <cmath>
#include <vector>

namespace fs = std::filesystem;

namespace {

// A frame's time in the movies is its host time after the first frame's, which the
// movies' time scale keeps to a sixty-thousandth of a second.
constexpr double kToleranceSeconds = 0.001;

struct Movie {
   std::string name;
   AVAssetReader *reader = nil;
   AVAssetReaderTrackOutput *output = nil;
};

std::string describe(NSError *error) {
   return error != nil ? std::string(error.localizedDescription.UTF8String) : std::string("unknown error");
}

bool open_movie(const fs::path &path, OSType pixel_format, double start_seconds, Movie &movie, std::string &problem) {
   movie.name = path.filename().string();

   NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
   AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
   AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;

   if (track == nil) {
      problem = movie.name + " has no video to read";

      return false;
   }

   NSError *error = nil;
   movie.reader = [AVAssetReader assetReaderWithAsset:asset error:&error];

   if (movie.reader == nil) {
      problem = movie.name + " could not be read: " + describe(error);

      return false;
   }

   NSDictionary *settings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(pixel_format)};
   movie.output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:settings];
   movie.output.alwaysCopiesSampleData = NO;
   [movie.reader addOutput:movie.output];

   // Read from just before the first frame wanted; frames before it are passed over.
   double from = std::max(0.0, start_seconds - kToleranceSeconds);
   movie.reader.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(from, 600000), kCMTimePositiveInfinity);

   if (![movie.reader startReading]) {
      problem = movie.name + " could not be read: " + describe(movie.reader.error);

      return false;
   }

   return true;
}

// The movie's frame at `seconds`, or null at its end or, with `problem` set, when its
// next frame is another.
CMSampleBufferRef sample_at(Movie &movie, double seconds, uint32_t index, std::string &problem) {
   while (CMSampleBufferRef sample = [movie.output copyNextSampleBuffer]) {
      double time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
      bool before = time < seconds - kToleranceSeconds;
      bool matches = std::fabs(time - seconds) <= kToleranceSeconds && CMSampleBufferGetImageBuffer(sample) != nullptr;

      if (before) {
         CFRelease(sample);
         continue;
      }

      if (!matches) {
         char text[160];
         snprintf(text, sizeof(text), "%s has a frame at %.4f s where frames.bin puts frame %u at %.4f s",
                  movie.name.c_str(), time, index, seconds);
         problem = text;
         CFRelease(sample);

         return nullptr;
      }

      return sample;
   }

   if (movie.reader.status == AVAssetReaderStatusFailed) {
      problem = movie.name + " stopped reading: " + describe(movie.reader.error);
   }

   return nullptr;
}

CVPixelBufferRef take_image(CMSampleBufferRef sample) {
   CVPixelBufferRef image = CVPixelBufferRetain(CMSampleBufferGetImageBuffer(sample));
   CFRelease(sample);

   return image;
}

}  // namespace

struct PSClipReader::Movies {
   Movie color;
   Movie depth;
   std::vector<double> seconds;  // each recorded frame's time in the movies
   uint32_t next = 0;
};

PSClipReader::PSClipReader() = default;

PSClipReader::~PSClipReader() {
   if (movies_ != nullptr) {
      [movies_->color.reader cancelReading];
      [movies_->depth.reader cancelReading];
   }
}

bool PSClipReader::open(const fs::path &folder, const PSClip &clip, uint32_t first, std::string &problem) {
   @autoreleasepool {
      if (clip.frames.empty() || first >= clip.frames.size()) {
         problem = "the recording has no frame " + std::to_string(first);

         return false;
      }

      auto movies = std::make_unique<Movies>();
      uint64_t start_ns = clip.frames.front().host_time_ns;

      for (const PSClipFrame &frame : clip.frames) {
         movies->seconds.push_back(double(frame.host_time_ns - start_ns) / 1.0e9);
      }

      double first_seconds = movies->seconds[first];
      fs::path color = folder / kPSClipColorFile;
      fs::path depth = folder / kPSClipDepthFile;
      bool opened = open_movie(color, kCVPixelFormatType_64RGBALE, first_seconds, movies->color, problem)
         && open_movie(depth, kCVPixelFormatType_64RGBALE, first_seconds, movies->depth, problem);

      if (!opened) {
         return false;
      }

      movies->next = first;
      movies_ = std::move(movies);

      return true;
   }
}

bool PSClipReader::next(CVPixelBufferRef &color, CVPixelBufferRef &depth, std::string &problem) {
   @autoreleasepool {
      color = nullptr;
      depth = nullptr;

      if (movies_ == nullptr || movies_->next >= movies_->seconds.size()) {
         return false;
      }

      uint32_t index = movies_->next;
      double seconds = movies_->seconds[index];
      CMSampleBufferRef color_sample = sample_at(movies_->color, seconds, index, problem);
      CMSampleBufferRef depth_sample = color_sample != nullptr ? sample_at(movies_->depth, seconds, index, problem)
                                                               : nullptr;

      if (color_sample == nullptr || depth_sample == nullptr) {
         if (color_sample != nullptr) {
            CFRelease(color_sample);
         }

         return false;
      }

      color = take_image(color_sample);
      depth = take_image(depth_sample);
      movies_->next++;

      return true;
   }
}

uint32_t PSClipReader::next_index() const {
   return movies_ != nullptr ? movies_->next : 0;
}
