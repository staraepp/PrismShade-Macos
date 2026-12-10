#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

#include <mach/mach_time.h>
#include <notify.h>
#include <sys/mount.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <mutex>
#include <string>

#include "PSBuildInfo.h"
#include "PSClipFormat.h"
#include "PSDiagnostics.h"
#include "PSGpuCaps.h"
#include "PSRecorder.h"

namespace fs = std::filesystem;

namespace {

constexpr const char *kLogPath = "/tmp/prismshade_record.txt";
constexpr const char *kControlRequest = "/tmp/prismshade_record_request";

// Posted when a recording starts and when its files are closed. The launcher then
// reads the current-clip marker to start or stop recording the game's sound.
constexpr const char *kChangedNotification = "io.github.prism-shader.prismshade.recording";
constexpr const char *kCurrentMarker = ".current";

// Frames that may be on the GPU or waiting for the encoders at once. A frame that
// would need another buffer is dropped rather than waited for.
constexpr int kBuffersInFlight = 6;

constexpr uint64_t kBytesToStart = 2ull << 30;
constexpr uint64_t kBytesToContinue = 1ull << 30;
constexpr int32_t kFragmentSeconds = 2;
constexpr uint64_t kStatsWindow = 600;
constexpr uint64_t kCheckEveryFrames = 120;
constexpr uint64_t kAudioReadIntervalNs = 1000000000ull;
constexpr double kFinishWaitSeconds = 3.0;
constexpr double kExitWaitSeconds = 4.0;

// One of the clip's two movies. Owned by the writer queue.
struct Movie {
   AVAssetWriter *writer = nil;
   AVAssetWriterInput *input = nil;
   AVAssetWriterInputPixelBufferAdaptor *adaptor = nil;
};

// Owned by the writer queue.
struct Writer {
   uint64_t generation = 0;
   Movie color;
   Movie depth;
   FILE *frames = nullptr;
   fs::path folder;
   PSClipInfo info;
   uint64_t appended = 0;
   uint64_t dropped = 0;
   uint32_t dropped_since = 0;
   uint64_t first_host_ns = 0;
   uint64_t last_host_ns = 0;
   int64_t last_pts_ns = -1;
   bool finish_started = false;
   bool failed = false;
   std::string failure;
   uint64_t window_frames = 0;
   uint64_t window_start_ns = 0;
   double window_gpu_ms_sum = 0.0;
   double window_gpu_ms_max = 0.0;
   uint64_t window_dropped = 0;
   uint64_t audio_read_ns = 0;  // host time audio.json was last read
};

// What the present path needs to pack frames, made when a clip opens.
struct Capture {
   id<MTLComputePipelineState> color_pipeline = nil;
   id<MTLComputePipelineState> depth_pipeline = nil;
   id<MTLTexture> no_depth = nil;
   CVPixelBufferPoolRef color_pool = nullptr;
   CVPixelBufferPoolRef depth_pool = nullptr;
   CVMetalTextureCacheRef texture_cache = nullptr;
   uint32_t width = 0;
   uint32_t height = 0;
   uint32_t depth_width = 0;
   uint32_t depth_height = 0;
};

// The first presented frame after a start, which sets the clip's sizes.
struct FirstFrame {
   uint32_t width = 0;
   uint32_t height = 0;
   MTLPixelFormat format = MTLPixelFormatInvalid;
   uint32_t depth_width = 0;  // 0 when the frame had no readable depth
   uint32_t depth_height = 0;
};

struct Recorder {
   std::mutex mutex;
   PSRecorderPhase phase = PSRecorderPhase::idle;
   PSRecordOptions options;
   uint64_t generation = 0;
   bool setup_scheduled = false;

   // Set by the writer queue once the clip is open; read by the present path.
   Capture capture;
   uint64_t interval_ns = 0;
   uint64_t next_due_ns = 0;

   uint64_t frames = 0;
   uint64_t dropped = 0;
   uint64_t bytes = 0;
   uint64_t first_host_ns = 0;
   uint64_t last_host_ns = 0;
   uint64_t duration_ns = 0;  // the closed clip's, as clip.json gives it
   std::string clip;
   std::string message;
   bool failed = false;
   PSClipAudio audio;

   std::atomic<uint32_t> pending_drops{0};
   dispatch_queue_t queue = nullptr;
   dispatch_group_t in_flight = nullptr;
   dispatch_semaphore_t finished = nullptr;
   Writer writer;
};

// Never destroyed, so frames finishing while the process exits still find it.
Recorder &recorder() {
   static Recorder *instance = [] {
      Recorder *made = new Recorder();
      made->queue = dispatch_queue_create("PrismShade recorder", DISPATCH_QUEUE_SERIAL);
      made->in_flight = dispatch_group_create();

      return made;
   }();

   return *instance;
}

void log_line(const std::string &line) {
   ps_diag_write(kLogPath, line.c_str());
}

std::string describe(NSError *error) {
   return error != nil ? std::string(error.localizedDescription.UTF8String) : std::string("no reason given");
}

uint64_t host_time_ns() {
   static const mach_timebase_info_data_t timebase = [] {
      mach_timebase_info_data_t info = {};
      mach_timebase_info(&info);

      return info;
   }();

   return mach_absolute_time() * timebase.numer / timebase.denom;
}

fs::path recordings_directory() {
   const char *chosen = getenv("PS_RECORD_DIR");

   if (chosen != nullptr && chosen[0] != '\0') {
      return fs::path(chosen);
   }

   return fs::path(NSHomeDirectory().fileSystemRepresentation) / "Movies" / "PrismShade" / "Recordings";
}

uint64_t bytes_free_to_start(const fs::path &path) {
   NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
   NSNumber *capacity = nil;
   [url getResourceValue:&capacity forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];

   return capacity != nil ? capacity.unsignedLongLongValue : UINT64_MAX;
}

uint64_t bytes_free_now(const fs::path &path) {
   struct statfs volume = {};

   if (statfs(path.c_str(), &volume) != 0) {
      return UINT64_MAX;
   }

   return uint64_t(volume.f_bavail) * uint64_t(volume.f_bsize);
}

std::string gigabytes(uint64_t bytes) {
   char text[32];
   snprintf(text, sizeof(text), "%.1f GB", double(bytes) / 1.0e9);

   return text;
}

fs::path unique_folder(const fs::path &root) {
   std::time_t now = std::time(nullptr);
   std::tm local = {};
   localtime_r(&now, &local);

   std::string name = ps_clip_folder_name(local);
   std::string stem = name.substr(0, name.size() - strlen(kPSClipExtension));
   fs::path folder = root / name;

   for (int attempt = 2; fs::exists(folder) && attempt < 1000; attempt++) {
      folder = root / (stem + " " + std::to_string(attempt) + kPSClipExtension);
   }

   return folder;
}

std::string local_time_text() {
   NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
   formatter.timeZone = NSTimeZone.localTimeZone;
   formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;

   return [formatter stringFromDate:[NSDate date]].UTF8String;
}

std::string roblox_version() {
   id version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];

   return [version isKindOfClass:[NSString class]] ? std::string([version UTF8String]) : std::string();
}

bool prores_hardware_available() {
   CFArrayRef encoders = nullptr;
   bool hardware = false;

   if (VTCopyVideoEncoderList(nullptr, &encoders) != noErr || encoders == nullptr) {
      return false;
   }

   for (NSDictionary *encoder in (__bridge NSArray *)encoders) {
      NSNumber *codec = encoder[(__bridge NSString *)kVTVideoEncoderList_CodecType];
      NSNumber *accelerated = encoder[(__bridge NSString *)kVTVideoEncoderList_IsHardwareAccelerated];
      bool is_prores_4444 = codec.unsignedIntValue == kCMVideoCodecType_AppleProRes4444;

      hardware = hardware || (is_prores_4444 && accelerated.boolValue);
   }

   CFRelease(encoders);

   return hardware;
}

// A ProRes encoder left idle for a minute took about 0.3 s to encode its first frames,
// holding a clip's first six buffers so that every frame after them dropped. One small
// frame through a session of its own wakes it before the clip takes any. Returns the
// milliseconds that took, or -1 when no session could be made.
double wake_encoder() {
   uint64_t start_ns = host_time_ns();
   NSDictionary *specification = @{
      (__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES,
   };
   VTCompressionSessionRef session = nullptr;
   OSStatus made = VTCompressionSessionCreate(kCFAllocatorDefault, 320, 180, kCMVideoCodecType_AppleProRes4444,
                                              (__bridge CFDictionaryRef)specification, nullptr, nullptr, nullptr,
                                              nullptr, &session);

   if (made != noErr || session == nullptr) {
      return -1.0;
   }

   NSDictionary *attributes = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
   CVPixelBufferRef buffer = nullptr;
   CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_64RGBALE,
                       (__bridge CFDictionaryRef)attributes, &buffer);

   if (buffer != nullptr) {
      VTCompressionSessionEncodeFrameWithOutputHandler(session, buffer, kCMTimeZero, kCMTimeInvalid, nullptr,
                                                       nullptr, ^(OSStatus, VTEncodeInfoFlags, CMSampleBufferRef) {
                                                       });
      VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
      CVPixelBufferRelease(buffer);
   }

   VTCompressionSessionInvalidate(session);
   CFRelease(session);

   return double(host_time_ns() - start_ns) / 1.0e6;
}

bool is_srgb_format(MTLPixelFormat format) {
   return format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB;
}

bool is_readable_depth(id<MTLTexture> depth) {
   return depth != nil && depth.pixelFormat == MTLPixelFormatR32Float && depth.textureType == MTLTextureType2D
      && depth.sampleCount == 1;
}

void post_changed() {
   notify_post(kChangedNotification);
}

void write_marker(const fs::path &folder) {
   fs::path marker = folder.parent_path() / kCurrentMarker;
   fs::path partial = folder.parent_path() / (std::string(kCurrentMarker) + ".partial");

   if (FILE *file = fopen(partial.c_str(), "w")) {
      std::string line = folder.string() + "\n";
      bool written = fwrite(line.data(), 1, line.size(), file) == line.size();
      written = fclose(file) == 0 && written;

      if (written) {
         rename(partial.c_str(), marker.c_str());
      }
   }
}

void remove_marker(const fs::path &folder) {
   unlink((folder.parent_path() / kCurrentMarker).c_str());
}

id<MTLComputePipelineState> make_pipeline(id<MTLDevice> device, id<MTLLibrary> library, NSString *name,
                                          std::string &problem) {
   NSError *error = nil;
   id<MTLFunction> function = [library newFunctionWithName:name];
   id<MTLComputePipelineState> pipeline = function != nil
      ? [device newComputePipelineStateWithFunction:function error:&error] : nil;

   if (pipeline == nil) {
      problem = std::string("the recording pipeline ") + name.UTF8String + " did not build: " + describe(error);
   }

   return pipeline;
}

CVPixelBufferPoolRef make_pool(uint32_t width, uint32_t height, OSType pixel_format) {
   NSDictionary *pool_attributes = @{(id)kCVPixelBufferPoolMinimumBufferCountKey: @3};
   NSDictionary *buffer_attributes = @{
      (id)kCVPixelBufferPixelFormatTypeKey: @(pixel_format),
      (id)kCVPixelBufferWidthKey: @(width),
      (id)kCVPixelBufferHeightKey: @(height),
      (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
      (id)kCVPixelBufferMetalCompatibilityKey: @YES,
   };
   CVPixelBufferPoolRef pool = nullptr;

   CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)pool_attributes,
                           (__bridge CFDictionaryRef)buffer_attributes, &pool);

   return pool;
}

void release_capture(Capture &capture) {
   if (capture.color_pool != nullptr) {
      CVPixelBufferPoolRelease(capture.color_pool);
   }

   if (capture.depth_pool != nullptr) {
      CVPixelBufferPoolRelease(capture.depth_pool);
   }

   if (capture.texture_cache != nullptr) {
      CFRelease(capture.texture_cache);
   }

   capture = Capture();
}

// Color is stored at `width` x `height` in 16 bits a channel, so frames averaged down
// keep the precision later grading needs; depth at its own size when it fits in that.
bool make_capture(id<MTLDevice> device, uint32_t width, uint32_t height, const FirstFrame &first,
                  Capture &capture, std::string &problem) {
   NSError *error = nil;
   id<MTLLibrary> library = [device newLibraryWithSource:@(kPSClipShaderSource) options:nil error:&error];

   if (library == nil) {
      problem = "the recording shaders did not build: " + describe(error);

      return false;
   }

   capture.width = width;
   capture.height = height;
   ps_clip_depth_size(first.depth_width, first.depth_height, width, height, capture.depth_width,
                      capture.depth_height);

   capture.color_pipeline = make_pipeline(device, library, @"ps_clip_pack_color", problem);
   capture.depth_pipeline = make_pipeline(device, library, @"ps_clip_pack_depth", problem);
   capture.color_pool = make_pool(width, height, kCVPixelFormatType_64RGBALE);
   capture.depth_pool = make_pool(capture.depth_width, capture.depth_height, kCVPixelFormatType_64RGBALE);
   CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, device, nullptr, &capture.texture_cache);

   MTLTextureDescriptor *no_depth = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                      width:1
                                                                                     height:1
                                                                                  mipmapped:NO];
   no_depth.usage = MTLTextureUsageShaderRead;
   no_depth.storageMode = MTLStorageModePrivate;
   capture.no_depth = [device newTextureWithDescriptor:no_depth];

   bool pipelines_made = capture.color_pipeline != nil && capture.depth_pipeline != nil;
   bool buffers_made = capture.color_pool != nullptr && capture.depth_pool != nullptr
      && capture.texture_cache != nullptr && capture.no_depth != nil;

   if (pipelines_made && !buffers_made) {
      problem = "the capture buffers could not be made";
   }

   return pipelines_made && buffers_made;
}

bool open_movie(Movie &movie, const fs::path &path, uint32_t width, uint32_t height, std::string &problem) {
   NSError *error = nil;
   NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
   AVAssetWriter *made = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&error];
   std::string name = path.filename().string();

   if (made == nil) {
      problem = name + " could not be made: " + describe(error);

      return false;
   }

   // A recording cut off by a crash still plays up to its last fragment.
   made.movieFragmentInterval = CMTimeMake(kFragmentSeconds, 1);

   NSDictionary *settings = @{
      AVVideoCodecKey: AVVideoCodecTypeAppleProRes4444,
      AVVideoWidthKey: @(width),
      AVVideoHeightKey: @(height),
   };
   AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                  outputSettings:settings];
   input.expectsMediaDataInRealTime = YES;
   input.mediaTimeScale = 60000;

   AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
      assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                 sourcePixelBufferAttributes:nil];

   if (![made canAddInput:input]) {
      problem = name + " does not take ProRes 4444";

      return false;
   }

   [made addInput:input];

   if (![made startWriting]) {
      problem = name + " could not start: " + describe(made.error);

      return false;
   }

   [made startSessionAtSourceTime:kCMTimeZero];

   movie.writer = made;
   movie.input = input;
   movie.adaptor = adaptor;

   return true;
}

void cancel_movies(Writer &writer) {
   for (Movie *movie : {&writer.color, &writer.depth}) {
      if (movie->writer != nil) {
         [movie->writer cancelWriting];
      }
   }
}

NSError *movie_error(const Writer &writer) {
   return writer.color.writer.error != nil ? writer.color.writer.error : writer.depth.writer.error;
}

void close_writer_files(Writer &writer) {
   if (writer.frames != nullptr) {
      fclose(writer.frames);
      writer.frames = nullptr;
   }

   writer.color = Movie();
   writer.depth = Movie();
}

void end_start(Recorder &state, uint64_t generation, const fs::path &folder, const std::string &problem) {
   std::error_code error;

   if (!folder.empty()) {
      fs::remove_all(folder, error);
   }

   log_line("START failed " + problem);

   std::lock_guard<std::mutex> lock(state.mutex);

   if (state.generation == generation && state.phase == PSRecorderPhase::starting) {
      state.phase = PSRecorderPhase::idle;
      state.setup_scheduled = false;
      state.message = "Recording could not start: " + problem;
      state.failed = true;
   }
}

// Runs on the writer queue at the first presented frame after a start.
void open_clip(uint64_t generation, id<MTLDevice> device, FirstFrame first, PSRecordOptions options) {
   Recorder &state = recorder();
   std::string problem;
   uint32_t width = 0;
   uint32_t height = 0;

   if (!ps_gpu_is_apple_family(device)) {
      end_start(state, generation, {}, std::string("recording needs an Apple silicon GPU; this Mac's GPU is ")
                   + device.name.UTF8String);

      return;
   }

   ps_clip_output_size(first.width, first.height, options.max_height, width, height);

   fs::path root = recordings_directory();
   std::error_code error;
   fs::create_directories(root, error);

   if (error) {
      end_start(state, generation, {}, "the folder " + root.string() + " could not be made: " + error.message());

      return;
   }

   uint64_t free_bytes = bytes_free_to_start(root);

   if (free_bytes < kBytesToStart) {
      end_start(state, generation, {}, "only " + gigabytes(free_bytes) + " is free on the disk; recording needs "
                   + gigabytes(kBytesToStart));

      return;
   }

   fs::path folder = unique_folder(root);
   fs::create_directory(folder, error);

   if (error) {
      end_start(state, generation, {}, "the folder " + folder.string() + " could not be made: " + error.message());

      return;
   }

   Capture capture;

   if (!make_capture(device, width, height, first, capture, problem)) {
      release_capture(capture);
      end_start(state, generation, folder, problem);

      return;
   }

   Writer &writer = state.writer;
   writer = Writer();
   writer.generation = generation;
   writer.folder = folder;

   bool movies_open = open_movie(writer.color, folder / kPSClipColorFile, width, height, problem)
      && open_movie(writer.depth, folder / kPSClipDepthFile, capture.depth_width, capture.depth_height, problem);
   writer.frames = movies_open ? fopen((folder / kPSClipFramesFile).c_str(), "wb") : nullptr;

   std::vector<uint8_t> header = ps_clip_frames_header();
   bool frames_open = writer.frames != nullptr
      && fwrite(header.data(), 1, header.size(), writer.frames) == header.size() && fflush(writer.frames) == 0;

   PSClipInfo &info = writer.info;
   info.state = "recording";
   info.created = local_time_text();
   info.prismshade_version = std::string(PS_BUILD_VERSION) + " revision=" + PS_BUILD_REVISION;
   info.roblox_version = roblox_version();
   info.pid = getpid();
   info.width = width;
   info.height = height;
   info.depth_width = capture.depth_width;
   info.depth_height = capture.depth_height;
   info.source_width = first.width;
   info.source_height = first.height;
   info.source_pixel_format = uint32_t(first.format);
   info.frame_rate_cap = options.frame_rate_cap;
   info.roblox_ui = true;
   info.audio = options.audio;
   info.seed = arc4random();
   info.clip_planes = "settings";

   bool info_written = movies_open && frames_open && ps_clip_write_info(folder, info, problem);

   if (!info_written) {
      cancel_movies(writer);
      close_writer_files(writer);
      release_capture(capture);
      end_start(state, generation, folder, problem.empty() ? "frames.bin could not be written" : problem);

      return;
   }

   // While still starting, so the frames the wake holds up are not the clip's.
   double wake_ms = wake_encoder();
   bool abandoned = false;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      abandoned = state.generation != generation || state.phase != PSRecorderPhase::starting;

      if (!abandoned) {
         state.phase = PSRecorderPhase::recording;
         state.capture = capture;
         state.interval_ns = options.frame_rate_cap > 0 ? 1000000000ull / options.frame_rate_cap : 0;
         state.next_due_ns = 0;
         state.clip = folder.string();
      }
   }

   if (abandoned) {
      cancel_movies(writer);
      close_writer_files(writer);
      release_capture(capture);
      fs::remove_all(folder, error);
      log_line("START abandoned: stopped before the first frame");

      return;
   }

   write_marker(folder);
   post_changed();

   char line[512];
   snprintf(line, sizeof(line),
            "START clip=\"%s\" size=%ux%u depth=%ux%u source=%ux%u sourceDepth=%ux%u format=%lu cap=%u "
            "audio=%d prores-hardware=%d encoderWakeMs=%.1f free=%s",
            folder.c_str(), width, height, capture.depth_width, capture.depth_height, first.width,
            first.height, first.depth_width, first.depth_height, (unsigned long)first.format,
            options.frame_rate_cap, options.audio ? 1 : 0, prores_hardware_available() ? 1 : 0, wake_ms,
            gigabytes(free_bytes).c_str());
   log_line(line);
}

uint64_t movie_bytes(const fs::path &folder) {
   std::error_code error;
   uintmax_t color = fs::file_size(folder / kPSClipColorFile, error);
   color = error ? 0 : color;
   uintmax_t depth = fs::file_size(folder / kPSClipDepthFile, error);
   depth = error ? 0 : depth;

   return uint64_t(color) + uint64_t(depth);
}

// What the launcher last wrote about the clip's sound. A report that does not read
// yet, or not at all, leaves the one before in place.
void read_audio_state(Recorder &state, const Writer &writer) {
   std::ifstream file(writer.folder / kPSClipAudioInfoFile, std::ios::binary);
   std::string json((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
   PSClipAudio report = ps_clip_parse_audio(json);

   if (report.state == PSClipAudioState::unknown) {
      return;
   }

   std::lock_guard<std::mutex> lock(state.mutex);

   if (state.generation == writer.generation) {
      state.audio = report;
   }
}

void finish_clip(uint64_t generation, std::string reason);

// On the writer queue: an error ends the recording and says why.
void fail_recording(Writer &writer, const std::string &problem) {
   if (writer.failed) {
      return;
   }

   writer.failed = true;
   writer.failure = problem;
   log_line("ERROR " + problem);

   Recorder &state = recorder();
   uint64_t generation = writer.generation;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.generation != generation || state.phase != PSRecorderPhase::recording) {
         return;
      }

      state.phase = PSRecorderPhase::finishing;
   }

   dispatch_group_notify(state.in_flight, state.queue, ^{
      finish_clip(generation, problem);
   });
}

void note_drop(Writer &writer) {
   writer.dropped++;
   writer.dropped_since++;
   writer.window_dropped++;
}

void log_window(Writer &writer, uint64_t now_ns) {
   double seconds = double(now_ns - writer.window_start_ns) / 1.0e9;
   char line[256];
   snprintf(line, sizeof(line), "FRAMES %llu in %.1fs fps=%.1f dropped=%llu gpuMsMean=%.2f gpuMsMax=%.2f total=%llu",
            (unsigned long long)writer.window_frames, seconds,
            seconds > 0.0 ? double(writer.window_frames) / seconds : 0.0,
            (unsigned long long)writer.window_dropped,
            writer.window_gpu_ms_sum / double(std::max<uint64_t>(1, writer.window_frames)),
            writer.window_gpu_ms_max, (unsigned long long)writer.appended);
   log_line(line);

   writer.window_frames = 0;
   writer.window_start_ns = now_ns;
   writer.window_gpu_ms_sum = 0.0;
   writer.window_gpu_ms_max = 0.0;
   writer.window_dropped = 0;
}

void tag_colors(CVPixelBufferRef buffer) {
   CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                         kCVAttachmentMode_ShouldPropagate);
   CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
                         kCVAttachmentMode_ShouldPropagate);
   CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                         kCVAttachmentMode_ShouldPropagate);
}

// On the writer queue, once the GPU has packed a frame into both buffers. Both movies
// take every frame or neither does, so frames.bin indexes them together.
void append_frame(uint64_t generation, CVPixelBufferRef color, CVPixelBufferRef depth, PSClipFrame record,
                  bool drawn, double gpu_ms) {
   Recorder &state = recorder();
   Writer &writer = state.writer;
   bool current = writer.generation == generation && !writer.finish_started && writer.color.writer != nil;

   if (!current || writer.failed) {
      return;
   }

   uint32_t render_drops = state.pending_drops.exchange(0);
   writer.dropped += render_drops;
   writer.dropped_since += render_drops;
   writer.window_dropped += render_drops;

   // A failed writer is never ready again; without this its frames would all drop.
   bool movie_failed = writer.color.writer.status == AVAssetWriterStatusFailed
      || writer.depth.writer.status == AVAssetWriterStatusFailed;

   if (movie_failed) {
      fail_recording(writer, "the video encoder stopped: " + describe(movie_error(writer)));

      return;
   }

   int64_t pts_ns = writer.first_host_ns == 0 ? 0 : int64_t(record.host_time_ns - writer.first_host_ns);
   bool in_order = pts_ns > writer.last_pts_ns;
   bool ready = writer.color.input.readyForMoreMediaData && writer.depth.input.readyForMoreMediaData;

   if (!drawn || !in_order || !ready) {
      note_drop(writer);

      return;
   }

   tag_colors(color);
   tag_colors(depth);

   CMTime time = CMTimeMake(pts_ns, 1000000000);
   uint64_t append_start_ns = writer.appended == 0 ? host_time_ns() : 0;
   bool appended = [writer.color.adaptor appendPixelBuffer:color withPresentationTime:time]
      && [writer.depth.adaptor appendPixelBuffer:depth withPresentationTime:time];

   // The encoders start on their first frame, which holds the writer queue.
   if (append_start_ns != 0) {
      char line[64];
      snprintf(line, sizeof(line), "FIRST append took %.1f ms", double(host_time_ns() - append_start_ns) / 1.0e6);
      log_line(line);
   }

   if (!appended) {
      fail_recording(writer, "the video encoder stopped: " + describe(movie_error(writer)));

      return;
   }

   if (writer.first_host_ns == 0) {
      writer.first_host_ns = record.host_time_ns;
      writer.window_start_ns = record.host_time_ns;
   }

   record.index = uint32_t(writer.appended);
   record.dropped_before = writer.dropped_since;

   std::vector<uint8_t> bytes;
   ps_clip_append_frame(bytes, record);

   bool recorded = fwrite(bytes.data(), 1, bytes.size(), writer.frames) == bytes.size() && fflush(writer.frames) == 0;

   if (!recorded) {
      fail_recording(writer, std::string("frames.bin could not be written: ") + strerror(errno));

      return;
   }

   writer.appended++;
   writer.dropped_since = 0;
   writer.last_pts_ns = pts_ns;
   writer.last_host_ns = record.host_time_ns;
   writer.window_frames++;
   writer.window_gpu_ms_sum += gpu_ms;
   writer.window_gpu_ms_max = std::max(writer.window_gpu_ms_max, gpu_ms);

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.generation == generation) {
         state.frames = writer.appended;
         state.dropped = writer.dropped;
         state.first_host_ns = writer.first_host_ns;
         state.last_host_ns = writer.last_host_ns;
      }
   }

   if (writer.window_frames >= kStatsWindow) {
      log_window(writer, record.host_time_ns);
   }

   uint64_t since_audio_read_ns = record.host_time_ns - writer.audio_read_ns;
   bool audio_report_due = writer.info.audio && since_audio_read_ns >= kAudioReadIntervalNs;

   if (audio_report_due) {
      writer.audio_read_ns = record.host_time_ns;
      read_audio_state(state, writer);
   }

   if (writer.appended % kCheckEveryFrames != 0) {
      return;
   }

   uint64_t written = movie_bytes(writer.folder);

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.generation == generation) {
         state.bytes = written;
      }
   }

   uint64_t free_bytes = bytes_free_now(writer.folder);

   if (free_bytes < kBytesToContinue) {
      fail_recording(writer, "the disk is almost full (" + gigabytes(free_bytes) + " free)");
   }
}

void finish_clip(uint64_t generation, std::string reason) {
   Recorder &state = recorder();
   Writer &writer = state.writer;

   if (writer.generation != generation || writer.finish_started) {
      return;
   }

   writer.finish_started = true;

   uint32_t render_drops = state.pending_drops.exchange(0);
   writer.dropped += render_drops;
   writer.window_dropped += render_drops;

   if (writer.window_frames > 0) {
      log_window(writer, writer.last_host_ns);
   }

   void (^close_clip)(void) = ^{
      Recorder &current = recorder();
      Writer &closing = current.writer;
      bool nothing_recorded = closing.appended == 0;
      bool completed = !nothing_recorded && closing.color.writer.status == AVAssetWriterStatusCompleted
         && closing.depth.writer.status == AVAssetWriterStatusCompleted;
      std::string problem;

      if (!completed && !closing.failed && !nothing_recorded) {
         closing.failed = true;
         closing.failure = "the movies did not finish: " + describe(movie_error(closing));
      }

      close_writer_files(closing);

      uint64_t span_ns = closing.last_host_ns - closing.first_host_ns;
      PSClipInfo &info = closing.info;
      info.state = closing.failed ? "failed" : "complete";
      info.stop_reason = closing.failed ? closing.failure : reason;
      info.start_host_time_ns = closing.first_host_ns;
      info.frames = closing.appended;
      info.dropped_frames = closing.dropped;
      info.duration_ns = closing.appended > 1 ? span_ns + span_ns / (closing.appended - 1) : 0;

      std::error_code error;

      if (nothing_recorded) {
         fs::remove_all(closing.folder, error);
      } else if (!ps_clip_write_info(closing.folder, info, problem)) {
         log_line("ERROR " + problem);
      }

      // The launcher's last report before the marker goes, which tells the overlay
      // whether the clip kept its sound.
      if (closing.info.audio) {
         read_audio_state(current, closing);
      }

      remove_marker(closing.folder);
      post_changed();

      uintmax_t color_bytes = fs::file_size(closing.folder / kPSClipColorFile, error);
      color_bytes = error ? 0 : color_bytes;
      uintmax_t depth_bytes = fs::file_size(closing.folder / kPSClipDepthFile, error);
      depth_bytes = error ? 0 : depth_bytes;

      char line[512];
      snprintf(line, sizeof(line),
               "STOP %s reason=\"%s\" frames=%llu dropped=%llu seconds=%.2f colorBytes=%llu depthBytes=%llu",
               nothing_recorded ? "empty" : info.state.c_str(), info.stop_reason.c_str(),
               (unsigned long long)closing.appended, (unsigned long long)closing.dropped,
               double(info.duration_ns) / 1.0e9, (unsigned long long)color_bytes,
               (unsigned long long)depth_bytes);
      log_line(line);

      std::string saved_name = closing.folder.stem().string();

      dispatch_semaphore_t finished = nil;

      {
         std::lock_guard<std::mutex> lock(current.mutex);

         if (current.generation == closing.generation) {
            current.phase = PSRecorderPhase::idle;
            current.setup_scheduled = false;
            current.failed = closing.failed;
            current.clip = nothing_recorded ? std::string() : closing.folder.string();
            current.bytes = nothing_recorded ? 0 : uint64_t(color_bytes) + uint64_t(depth_bytes);
            current.duration_ns = nothing_recorded ? 0 : info.duration_ns;
            current.message = nothing_recorded ? "Nothing was recorded"
               : closing.failed ? "Recording stopped: " + closing.failure
                                : "Saved " + saved_name;
            release_capture(current.capture);
            finished = current.finished;
         }
      }

      if (finished != nil) {
         dispatch_semaphore_signal(finished);
      }
   };

   if (writer.appended == 0) {
      cancel_movies(writer);
      close_clip();

      return;
   }

   dispatch_group_t finishing = dispatch_group_create();

   for (Movie *movie : {&writer.color, &writer.depth}) {
      [movie->input markAsFinished];
      dispatch_group_enter(finishing);
      [movie->writer finishWritingWithCompletionHandler:^{
         dispatch_group_leave(finishing);
      }];
   }

   dispatch_group_notify(finishing, state.queue, close_clip);
}

void finish_at_exit() {
   Recorder &state = recorder();
   dispatch_semaphore_t finished = nil;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      bool active = state.phase == PSRecorderPhase::recording || state.phase == PSRecorderPhase::finishing;
      finished = active ? state.finished : nil;
   }

   if (finished == nil) {
      return;
   }

   ps_recorder_stop("Roblox quit");
   dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, int64_t(kExitWaitSeconds * NSEC_PER_SEC)));
}

// A pool buffer and its Metal view, or nothing when the pool is at its limit.
struct PackTarget {
   CVPixelBufferRef buffer = nullptr;
   CVMetalTextureRef texture = nullptr;
   id<MTLTexture> view = nil;
};

PackTarget take_target(CVPixelBufferPoolRef pool, CVMetalTextureCacheRef texture_cache, MTLPixelFormat format,
                       uint32_t width, uint32_t height) {
   PackTarget target;
   NSDictionary *limit = @{(id)kCVPixelBufferPoolAllocationThresholdKey: @(kBuffersInFlight)};
   CVReturn made = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool,
                                                                     (__bridge CFDictionaryRef)limit, &target.buffer);

   if (made == kCVReturnSuccess) {
      CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texture_cache, target.buffer, nullptr, format,
                                                width, height, 0, &target.texture);
   }

   target.view = target.texture != nullptr ? CVMetalTextureGetTexture(target.texture) : nil;

   return target;
}

void release_target(PackTarget &target) {
   if (target.texture != nullptr) {
      CFRelease(target.texture);
   }

   CVPixelBufferRelease(target.buffer);
   target = PackTarget();
}

}  // namespace

std::string ps_recorder_directory() {
   return recordings_directory().string();
}

bool ps_recorder_start(const PSRecordOptions &options) {
   Recorder &state = recorder();
   static std::once_flag exit_hook;

   std::call_once(exit_hook, [] {
      atexit(finish_at_exit);
   });

   std::lock_guard<std::mutex> lock(state.mutex);

   if (state.phase != PSRecorderPhase::idle) {
      return false;
   }

   state.phase = PSRecorderPhase::starting;
   state.options = options;
   state.generation++;
   state.setup_scheduled = false;
   state.frames = 0;
   state.dropped = 0;
   state.bytes = 0;
   state.first_host_ns = 0;
   state.last_host_ns = 0;
   state.duration_ns = 0;
   state.clip.clear();
   state.message.clear();
   state.failed = false;
   state.audio = PSClipAudio();
   state.pending_drops = 0;
   state.finished = dispatch_semaphore_create(0);

   return true;
}

void ps_recorder_stop(const char *reason) {
   Recorder &state = recorder();
   std::string why = reason != nullptr ? reason : "stopped";
   uint64_t generation = 0;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.phase == PSRecorderPhase::starting) {
         state.phase = PSRecorderPhase::idle;
         state.generation++;
         state.setup_scheduled = false;
         state.message = "Recording stopped before it began";

         return;
      }

      if (state.phase != PSRecorderPhase::recording) {
         return;
      }

      state.phase = PSRecorderPhase::finishing;
      generation = state.generation;
   }

   log_line("STOPPING " + why);

   dispatch_group_notify(state.in_flight, state.queue, ^{
      finish_clip(generation, why);
   });

   // Frames the GPU never finishes must not hold the clip open.
   dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(kFinishWaitSeconds * NSEC_PER_SEC)), state.queue, ^{
      finish_clip(generation, why);
   });
}

PSRecorderStatus ps_recorder_status() {
   Recorder &state = recorder();
   PSRecorderStatus status;
   std::lock_guard<std::mutex> lock(state.mutex);

   status.phase = state.phase;
   status.frames = state.frames;
   status.dropped = state.dropped + state.pending_drops.load();
   status.width = state.capture.width;
   status.height = state.capture.height;
   status.bytes = state.bytes;
   status.clip = state.clip;
   status.message = state.message;
   status.failed = state.failed;
   status.audio = state.options.audio;
   status.audio_report = state.audio;

   bool running = state.phase == PSRecorderPhase::recording && state.first_host_ns != 0;
   bool closed = state.phase == PSRecorderPhase::idle && state.duration_ns != 0;
   uint64_t end_ns = running ? host_time_ns() : state.last_host_ns;
   double elapsed = state.first_host_ns != 0 && end_ns > state.first_host_ns
      ? double(end_ns - state.first_host_ns) / 1.0e9 : 0.0;

   status.seconds = closed ? double(state.duration_ns) / 1.0e9 : elapsed;

   return status;
}

PSRecorderPhase ps_recorder_phase() {
   Recorder &state = recorder();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.phase;
}

bool ps_recorder_capturing() {
   Recorder &state = recorder();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.phase == PSRecorderPhase::starting || state.phase == PSRecorderPhase::recording;
}

bool ps_recorder_encode(id<MTLCommandBuffer> command_buffer, const PSRecorderFrame &frame) {
   Recorder &state = recorder();

   if (command_buffer == nil || frame.color == nil) {
      return false;
   }

   uint64_t now_ns = host_time_ns();
   bool depth_readable = is_readable_depth(frame.depth);
   Capture capture;
   uint64_t generation = 0;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.phase == PSRecorderPhase::starting && !state.setup_scheduled) {
         state.setup_scheduled = true;

         uint64_t opening = state.generation;
         id<MTLDevice> device = frame.color.device;
         PSRecordOptions options = state.options;
         FirstFrame first;
         first.width = uint32_t(frame.color.width);
         first.height = uint32_t(frame.color.height);
         first.format = frame.color.pixelFormat;
         first.depth_width = depth_readable ? uint32_t(frame.depth.width) : 0u;
         first.depth_height = depth_readable ? uint32_t(frame.depth.height) : 0u;

         dispatch_async(state.queue, ^{
            open_clip(opening, device, first, options);
         });

         return false;
      }

      if (state.phase != PSRecorderPhase::recording) {
         return false;
      }

      bool early = state.interval_ns > 0 && state.next_due_ns != 0
         && now_ns + state.interval_ns / 4 < state.next_due_ns;

      if (early) {
         return false;
      }

      bool behind = state.next_due_ns == 0 || now_ns > state.next_due_ns + state.interval_ns;
      state.next_due_ns = behind ? now_ns + state.interval_ns : state.next_due_ns + state.interval_ns;

      capture = state.capture;
      generation = state.generation;

      CVPixelBufferPoolRetain(capture.color_pool);
      CVPixelBufferPoolRetain(capture.depth_pool);
      CFRetain(capture.texture_cache);
      dispatch_group_enter(state.in_flight);
   }

   dispatch_group_t in_flight = state.in_flight;
   PackTarget color = take_target(capture.color_pool, capture.texture_cache, MTLPixelFormatRGBA16Unorm,
                                  capture.width, capture.height);
   PackTarget depth = color.view != nil
      ? take_target(capture.depth_pool, capture.texture_cache, MTLPixelFormatRGBA16Unorm, capture.depth_width,
                    capture.depth_height)
      : PackTarget();

   CVPixelBufferPoolRelease(capture.color_pool);
   CVPixelBufferPoolRelease(capture.depth_pool);
   CFRelease(capture.texture_cache);

   if (color.view == nil || depth.view == nil) {
      release_target(color);
      release_target(depth);
      state.pending_drops++;
      dispatch_group_leave(in_flight);

      return false;
   }

   uint32_t source_width = uint32_t(frame.color.width);
   uint32_t source_height = uint32_t(frame.color.height);
   PSClipPlacement placement = ps_clip_place(source_width, source_height, capture.width, capture.height);

   PSClipColorConstants color_constants;
   color_constants.output_width = capture.width;
   color_constants.output_height = capture.height;
   color_constants.content_x = placement.x;
   color_constants.content_y = placement.y;
   color_constants.content_width = placement.width;
   color_constants.content_height = placement.height;
   color_constants.step_x = placement.step_x;
   color_constants.step_y = placement.step_y;
   color_constants.taps = placement.taps;
   color_constants.source_is_srgb = is_srgb_format(frame.color.pixelFormat) ? 1u : 0u;

   PSClipDepthConstants depth_constants;
   depth_constants.output_width = capture.depth_width;
   depth_constants.output_height = capture.depth_height;
   depth_constants.frame_width = capture.width;
   depth_constants.frame_height = capture.height;
   depth_constants.content_x = placement.x;
   depth_constants.content_y = placement.y;
   depth_constants.content_width = placement.width;
   depth_constants.content_height = placement.height;
   depth_constants.depth_valid = depth_readable ? 1u : 0u;

   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];
   [encoder setLabel:@"PrismShade recording"];
   [encoder setComputePipelineState:capture.color_pipeline];
   [encoder setTexture:frame.color atIndex:0];
   [encoder setTexture:color.view atIndex:1];
   [encoder setBytes:&color_constants length:sizeof(color_constants) atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(capture.width, capture.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
   [encoder setComputePipelineState:capture.depth_pipeline];
   [encoder setTexture:depth_readable ? frame.depth : capture.no_depth atIndex:0];
   [encoder setTexture:depth.view atIndex:1];
   [encoder setBytes:&depth_constants length:sizeof(depth_constants) atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(capture.depth_width, capture.depth_height, 1)
      threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
   [encoder endEncoding];

   PSClipFrame record;
   record.host_time_ns = now_ns;
   record.near_plane = frame.near_plane;
   record.far_plane = frame.far_plane;
   record.flags = kPSClipFrameReversedZ | (depth_readable ? kPSClipFrameDepthValid : 0u);

   dispatch_queue_t queue = state.queue;

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      bool drawn = finished.status == MTLCommandBufferStatusCompleted;
      double gpu_ms = (finished.GPUEndTime - finished.GPUStartTime) * 1000.0;

      dispatch_async(queue, ^{
         PackTarget packed_color = color;
         PackTarget packed_depth = depth;

         append_frame(generation, packed_color.buffer, packed_depth.buffer, record, drawn, gpu_ms);
         release_target(packed_color);
         release_target(packed_depth);
         dispatch_group_leave(in_flight);
      });
   }];

   return true;
}

void ps_recorder_poll_control() {
   static int enabled = -1;
   static uint64_t polls = 0;

   if (enabled < 0) {
      const char *flag = getenv("PS_RECORD_CONTROL");
      enabled = flag != nullptr && flag[0] == '1' ? 1 : 0;
   }

   if (enabled == 0 || (polls++ % 30) != 0 || access(kControlRequest, F_OK) != 0) {
      return;
   }

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      char text[256] = {};

      if (FILE *file = fopen(kControlRequest, "r")) {
         if (fgets(text, sizeof(text), file) == nullptr) {
            text[0] = '\0';
         }

         fclose(file);
      }

      unlink(kControlRequest);

      std::string request(text);

      while (!request.empty() && (request.back() == '\n' || request.back() == ' ')) {
         request.pop_back();
      }

      bool applied = false;

      if (request == "stop") {
         ps_recorder_stop("stopped by a control request");
         applied = true;
      } else if (request.compare(0, 5, "start") == 0) {
         PSRecordOptions options;
         unsigned height = 0;
         unsigned rate = 0;
         int fields = sscanf(request.c_str(), "start %u %u", &height, &rate);

         if (fields >= 1) {
            options.max_height = height;
         }

         if (fields >= 2) {
            options.frame_rate_cap = rate;
         }

         const std::string sound_word = " audio";
         bool asks_for_sound = request.size() >= sound_word.size()
            && request.compare(request.size() - sound_word.size(), sound_word.size(), sound_word) == 0;
         options.audio = asks_for_sound;

         applied = ps_recorder_start(options);
      }

      log_line(std::string("CONTROL ") + (applied ? "applied " : "ignored ") + request);
   });
}
