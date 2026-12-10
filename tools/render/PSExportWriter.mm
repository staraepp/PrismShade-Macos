#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

#include "PSExportWriter.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <thread>
#include <vector>

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

// How far the sound runs ahead of the video after each frame. The writer can hold the
// video until it has sound more than a second past it, so while the video waits the
// sound input gets whatever it takes, and it is marked finished once the export's sound
// is all in, so the last frames do not wait for sound that never comes.
constexpr double kSoundLeadSeconds = 0.5;
constexpr size_t kSoundChunkFrames = 4096;
constexpr auto kReadyTimeout = std::chrono::seconds(30);

std::string describe(NSError *error) {
   return error != nil ? std::string(error.localizedDescription.UTF8String) : std::string("unknown error");
}

std::string lowercase_extension(const fs::path &path) {
   std::string extension = path.extension().string();
   std::transform(extension.begin(), extension.end(), extension.begin(),
                  [](unsigned char letter) { return char(std::tolower(letter)); });

   return extension;
}

AVFileType file_type_for(const fs::path &out) {
   std::string extension = lowercase_extension(out);

   if (extension == ".mov") {
      return AVFileTypeQuickTimeMovie;
   }

   return extension == ".mp4" || extension == ".m4v" ? AVFileTypeMPEG4 : nil;
}

// As the recording's frames are tagged: the game's pixels are sRGB-encoded, in
// Rec. 709 primaries.
void tag_colors(CVPixelBufferRef buffer) {
   CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                         kCVAttachmentMode_ShouldPropagate);
   CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
                         kCVAttachmentMode_ShouldPropagate);
   CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                         kCVAttachmentMode_ShouldPropagate);
}

}  // namespace

bool ps_export_container_known(const fs::path &out) {
   return file_type_for(out) != nil;
}

struct PSExportWriter::Writer {
   PSExportSettings settings;
   fs::path partial;
   AVAssetWriter *writer = nil;
   AVAssetWriterInput *video = nil;
   AVAssetWriterInputPixelBufferAdaptor *adaptor = nil;
   AVAssetWriterInput *audio = nil;
   CMAudioFormatDescriptionRef sound_format = nullptr;
   uint64_t sound_written = 0;
   uint64_t sound_end = 0;  // the export's sound frames in all
   bool sound_finished = false;
   std::vector<float> sound_chunk;
   bool finished = false;

   ~Writer() {
      if (sound_format != nullptr) {
         CFRelease(sound_format);
      }
   }

   uint64_t sound_frames_for(double seconds) const {
      return uint64_t(std::llround(seconds * settings.sample_rate));
   }

   void finish_sound() {
      if (audio != nil && !sound_finished) {
         [audio markAsFinished];
         sound_finished = true;
      }
   }

   bool stop_asked() const {
      return settings.stopped && settings.stopped();
   }

   bool failed(std::string &problem) const {
      if (writer.status != AVAssetWriterStatusFailed) {
         return false;
      }

      problem = "the encoder stopped: " + describe(writer.error);

      return true;
   }

   // Appends one chunk of sound, up to `due` frames in all, when the sound input takes
   // it, and finishes the sound once the export's is all in.
   bool append_sound_chunk(uint64_t due, bool &appended, std::string &problem) {
      appended = false;
      due = std::min(due, sound_end);

      if (audio == nil || sound_finished || sound_written >= due || !audio.readyForMoreMediaData) {
         return true;
      }

      size_t frames = size_t(std::min<uint64_t>(kSoundChunkFrames, due - sound_written));
      size_t samples = frames * settings.channels;
      size_t bytes = samples * sizeof(float);

      sound_chunk.assign(samples, 0.0f);
      settings.sound(sound_written, frames, sound_chunk.data());

      CMBlockBufferRef block = nullptr;
      CMSampleBufferRef sample = nullptr;
      int32_t rate = int32_t(settings.sample_rate);
      OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, nullptr, bytes, kCFAllocatorDefault,
                                                           nullptr, 0, bytes, kCMBlockBufferAssureMemoryNowFlag,
                                                           &block);

      if (status == noErr) {
         status = CMBlockBufferReplaceDataBytes(sound_chunk.data(), block, 0, bytes);
      }

      if (status == noErr) {
         status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            kCFAllocatorDefault, block, sound_format, CMItemCount(frames), CMTimeMake(int64_t(sound_written), rate),
            nullptr, &sample);
      }

      bool taken = status == noErr && [audio appendSampleBuffer:sample];

      if (sample != nullptr) {
         CFRelease(sample);
      }

      if (block != nullptr) {
         CFRelease(block);
      }

      if (!taken) {
         problem = status != noErr ? "the sound could not be passed to the encoder (" + std::to_string(status) + ")"
                                   : "the sound encoder stopped: " + describe(writer.error);

         return false;
      }

      sound_written += frames;
      appended = true;

      if (sound_written >= sound_end) {
         finish_sound();
      }

      return true;
   }

   // Waits for `input` to take more, appending sound up to `sound_limit` meanwhile.
   bool wait_for(AVAssetWriterInput *input, uint64_t sound_limit, std::string &problem) {
      Clock::time_point deadline = Clock::now() + kReadyTimeout;

      while (!input.readyForMoreMediaData) {
         bool appended = false;

         if (stop_asked()) {
            problem = "the export was stopped";

            return false;
         }

         if (failed(problem) || !append_sound_chunk(sound_limit, appended, problem)) {
            return false;
         }

         if (Clock::now() > deadline) {
            problem = "the encoder stopped taking frames";

            return false;
         }

         if (!appended) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
         }
      }

      return !failed(problem);
   }
};

PSExportWriter::PSExportWriter() = default;

PSExportWriter::~PSExportWriter() {
   cancel();
}

bool PSExportWriter::open(const PSExportSettings &settings, std::string &problem) {
   @autoreleasepool {
      AVFileType file_type = file_type_for(settings.out);

      if (file_type == nil) {
         problem = settings.out.filename().string() + " is not a .mp4, .m4v or .mov file";

         return false;
      }

      if (settings.frames == 0) {
         problem = "the export has no frames";

         return false;
      }

      bool sound = settings.sample_rate > 0.0;
      bool sound_usable = !sound
         || (settings.sound && (settings.channels == 1 || settings.channels == 2)
             && settings.sample_rate == std::floor(settings.sample_rate));

      if (!sound_usable) {
         problem = "the sound's format cannot be encoded";

         return false;
      }

      auto made = std::make_unique<Writer>();
      made->settings = settings;
      made->sound_end = made->sound_frames_for(double(settings.frames) / double(settings.fps));
      made->partial = settings.out.parent_path() / ("." + settings.out.filename().string() + ".partial");

      std::error_code error_code;
      fs::remove(made->partial, error_code);

      NSError *error = nil;
      NSURL *url = [NSURL fileURLWithPath:@(made->partial.c_str())];
      made->writer = [AVAssetWriter assetWriterWithURL:url fileType:file_type error:&error];

      if (made->writer == nil) {
         problem = "the export could not be made: " + describe(error);

         return false;
      }

      made->writer.shouldOptimizeForNetworkUse = YES;

      NSString *profile = settings.hevc ? (__bridge NSString *)kVTProfileLevel_HEVC_Main_AutoLevel
                                        : AVVideoProfileLevelH264HighAutoLevel;
      NSDictionary *compression = @{
         AVVideoAverageBitRateKey: @(settings.bit_rate),
         AVVideoExpectedSourceFrameRateKey: @(settings.fps),
         AVVideoMaxKeyFrameIntervalKey: @(settings.fps * 2),
         AVVideoProfileLevelKey: profile,
      };
      NSDictionary *video_settings = @{
         AVVideoCodecKey: settings.hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
         AVVideoWidthKey: @(settings.width),
         AVVideoHeightKey: @(settings.height),
         AVVideoCompressionPropertiesKey: compression,
      };

      made->video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:video_settings];
      made->video.expectsMediaDataInRealTime = NO;

      NSDictionary *pool = @{
         (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
         (id)kCVPixelBufferWidthKey: @(settings.width),
         (id)kCVPixelBufferHeightKey: @(settings.height),
         (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
      };
      made->adaptor = [AVAssetWriterInputPixelBufferAdaptor
         assetWriterInputPixelBufferAdaptorWithAssetWriterInput:made->video
                                    sourcePixelBufferAttributes:pool];

      if (![made->writer canAddInput:made->video]) {
         problem = std::string("the ") + (settings.hevc ? "HEVC" : "H.264") + " encoder does not take " +
            std::to_string(settings.width) + "x" + std::to_string(settings.height) + " frames";

         return false;
      }

      [made->writer addInput:made->video];

      if (sound) {
         AudioStreamBasicDescription description = {};
         description.mSampleRate = settings.sample_rate;
         description.mFormatID = kAudioFormatLinearPCM;
         description.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
         description.mBytesPerPacket = settings.channels * sizeof(float);
         description.mFramesPerPacket = 1;
         description.mBytesPerFrame = settings.channels * sizeof(float);
         description.mChannelsPerFrame = settings.channels;
         description.mBitsPerChannel = 32;

         AudioChannelLayout layout = {};
         bool mono = settings.channels == 1;
         layout.mChannelLayoutTag = mono ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;

         OSStatus status = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &description, sizeof(layout), &layout, 0,
                                                          nullptr, nullptr, &made->sound_format);

         if (status != noErr) {
            problem = "the sound's format could not be described (" + std::to_string(status) + ")";

            return false;
         }

         NSDictionary *audio_settings = @{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC),
            AVSampleRateKey: @(settings.sample_rate),
            AVNumberOfChannelsKey: @(settings.channels),
            AVEncoderBitRateKey: @(settings.channels * 128000),
            AVChannelLayoutKey: [NSData dataWithBytes:&layout length:sizeof(layout)],
         };

         made->audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                          outputSettings:audio_settings
                                                        sourceFormatHint:made->sound_format];
         made->audio.expectsMediaDataInRealTime = NO;

         if (![made->writer canAddInput:made->audio]) {
            problem = "the AAC encoder does not take the sound's format";

            return false;
         }

         [made->writer addInput:made->audio];
      }

      if (![made->writer startWriting]) {
         problem = "the encoder did not start: " + describe(made->writer.error);
         fs::remove(made->partial, error_code);

         return false;
      }

      [made->writer startSessionAtSourceTime:kCMTimeZero];
      writer_ = std::move(made);

      return true;
   }
}

CVPixelBufferRef PSExportWriter::make_frame(std::string &problem) {
   CVPixelBufferRef frame = nullptr;
   CVPixelBufferPoolRef pool = writer_ != nullptr ? writer_->adaptor.pixelBufferPool : nullptr;

   if (pool == nullptr || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &frame) != kCVReturnSuccess) {
      if (writer_ == nullptr || !writer_->failed(problem)) {
         problem = "no frame buffer for the encoder";
      }

      return nullptr;
   }

   return frame;
}

bool PSExportWriter::append_frame(CVPixelBufferRef frame, uint64_t index, std::string &problem) {
   @autoreleasepool {
      Writer &state = *writer_;
      double frame_end = double(index + 1) / double(state.settings.fps);
      uint64_t sound_due = state.sound_frames_for(frame_end + kSoundLeadSeconds);

      tag_colors(frame);

      CMTime time = CMTimeMake(int64_t(index), int32_t(state.settings.fps));
      bool taken = state.wait_for(state.video, state.sound_end, problem)
         && [state.adaptor appendPixelBuffer:frame withPresentationTime:time];

      CVPixelBufferRelease(frame);

      if (!taken) {
         if (problem.empty() && !state.failed(problem)) {
            problem = "the encoder did not take frame " + std::to_string(index);
         }

         return false;
      }

      bool appended = true;

      while (appended) {
         if (!state.append_sound_chunk(sound_due, appended, problem)) {
            return false;
         }
      }

      return true;
   }
}

bool PSExportWriter::finish(uint64_t frames, std::string &problem) {
   @autoreleasepool {
      Writer &state = *writer_;
      double seconds = double(frames) / double(state.settings.fps);

      [state.video markAsFinished];

      // An export cut short ends its sound early; the session's end trims what is past it.
      uint64_t sound_due = state.sound_frames_for(seconds);

      while (!state.sound_finished && state.audio != nil && state.sound_written < sound_due) {
         bool appended = false;

         if (state.stop_asked()) {
            problem = "the export was stopped";
            cancel();

            return false;
         }

         if (!state.wait_for(state.audio, 0, problem) || !state.append_sound_chunk(sound_due, appended, problem)) {
            return false;
         }
      }

      state.finish_sound();

      [state.writer endSessionAtSourceTime:CMTimeMake(int64_t(frames), int32_t(state.settings.fps))];

      dispatch_semaphore_t done = dispatch_semaphore_create(0);
      [state.writer finishWritingWithCompletionHandler:^{
         dispatch_semaphore_signal(done);
      }];
      dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

      // The rename publishes the export; a stop asked for after it is too late.
      if (state.stop_asked()) {
         problem = "the export was stopped";
         cancel();

         return false;
      }

      if (state.writer.status != AVAssetWriterStatusCompleted) {
         problem = "the export did not finish: " + describe(state.writer.error);

         return false;
      }

      std::error_code error;
      fs::rename(state.partial, state.settings.out, error);

      if (error) {
         problem = "the export could not be moved into place: " + error.message();

         return false;
      }

      state.finished = true;

      return true;
   }
}

void PSExportWriter::cancel() {
   if (writer_ == nullptr || writer_->finished) {
      return;
   }

   @autoreleasepool {
      if (writer_->writer.status == AVAssetWriterStatusWriting) {
         [writer_->writer cancelWriting];
      }

      std::error_code error;
      fs::remove(writer_->partial, error);
      writer_->finished = true;
   }
}
