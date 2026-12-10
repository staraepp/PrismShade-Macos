#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <cmath>
#include <csignal>
#include <cstdio>
#include <filesystem>
#include <iostream>
#include <memory>
#include <set>
#include <string>

#include "PSClipFormat.h"
#include "PSClipFrames.h"
#include "PSClipReader.h"
#include "PSFXRender.h"
#include "PSFXRuntime.h"
#include "PSLookSettings.h"
#include "PSRenderHost.h"
#include "PSSimpleEffectList.h"

// prismshade-render serve: the launcher's clip preview. It reads one request per line on
// stdin and answers each with one line of JSON on stdout, in order, until stdin closes.
//
//   {"id": 1, "open": "<recording.prismclip>"}
//      -> {"id": 1, "frames": 1740, "width": 1920, "height": 1018, "times": [0, 16.6, ...]}
//   {"id": 2, "look": "<preset.ini>"}, or null for none
//      -> {"id": 2, "look": "<preset.ini's name>"}
//   {"id": 3, "frame": 120, "height": 360}
//      -> {"id": 3, "frame": 120, "jpeg": "<base64>"}
//   {"id": 4, "frame": 120, "height": 360, "effects": true, "before": true}
//      -> {"id": 4, "frame": 120, "jpeg": "<base64>", "before": "<base64>",
//          "look": "preparing" or "ready", "failed": ["<effect.fx>", ...], "notice": "..."}
//   {"id": 5, "settings": true}
//      -> {"id": 5, "effects": [{"technique", "label", "file", "enabled", "status",
//          "settings": [{"variable", "label", "control", "value", "default", ...}]}]}
//   {"id": 6, "technique": 3, "enabled": false}
//   {"id": 7, "setting": {"effect": 2, "variable": 0, "value": [0.25]}}, or "reset": true
//   {"id": 9, "catalog": true}
//      -> {"id": 9, "effects": [{"effect", "file", "status", "problem"?, "techniques": [
//          {"technique", "label", "enabled", "blocked"}]}]}, every installed effect
//   {"id": 10, "add": 2}
//      -> {"id": 10} once the effect's techniques are on, or will be once it has loaded
//   {"id": 8, "save": "<clip>/look.ini"}
//      -> {"id": ...} once done
//
// "times" holds each recorded frame's time in milliseconds from the first. A frame is
// scaled down to at most "height" rows. Without "effects" it is as recorded. With them it
// goes through the look as an export renders it (PSClipFrames.h), with the frame's depth,
// clip planes and time; "before" adds the same frame as recorded, from the same decode,
// for comparing the two. Frames asked for in order keep the effects' history, as a video
// does; one asked for out of order starts it again from nothing, where an export warms up
// first, so effects that build up over frames settle in the frames after a jump. While
// the look's effects compile, frames come back without them and "look" is "preparing";
// "ready" is the frame with every effect that built drawn, or a "notice" says why not.
// "settings" lists the look's effects and their settings as the overlay's simple view
// does (PSLookSettings.h); "technique" and "setting" change them, and the next frame shows
// the change. "catalog" lists every installed effect, with "status" "ready", "loading",
// "failed" or "skipped" (not loaded, as the renderer loads only the look's effects), and
// "add" turns an effect's techniques on, loading it first when skipped: its techniques
// join "settings" once it has loaded. "save" writes the look, with its changes, as a
// preset.
// A request that fails is answered {"id": ..., "error": "..."}; the server carries on.
//
// The preview keeps its own folder, Render/Preview, and log, /tmp/prismshade_preview.txt,
// so an export can run beside it. SIGTERM or SIGINT ends it at once as a normal stop: the
// launcher ends it that way when the editor closes, and the effects it was starting are
// not turned off next time as they would be after a crash.

namespace fs = std::filesystem;

namespace {

constexpr double kJpegQuality = 0.8;
constexpr uint32_t kDefaultHeight = 360;
constexpr uint32_t kMaxHeight = 2160;
constexpr const char *kPreviewLog = "/tmp/prismshade_preview.txt";

// As the export's default: a slower frame stops rendering rather than keep the GPU busy.
constexpr double kMaxFrameMs = 250.0;

// As in PSRenderPoster.mm: just after the frame's own time, so the movie's rounding
// never lands on the frame before.
constexpr double kInsideFrameSeconds = 0.0005;

struct Look {
   bool started = false;  // the FX runtime runs
   bool active = false;  // frames asked for with effects go through it
   unsigned copies = 0;  // presets copied after the first
   std::string name;
   PSSimpleEffectList listed;  // the techniques the look uses, kept per preset copy
   std::set<size_t> adding;  // effects asked for that are still loading
};

// What rendering with effects keeps for the open recording.
struct Rendering {
   PSClipGpu gpu;
   bool gpu_ready = false;
   std::unique_ptr<PSClipReader> reader;
   PSClipDecoded decoded;
   int64_t last_rendered = -1;
};

struct Preview {
   fs::path folder;
   PSClip clip;
   AVAssetImageGenerator *generator = nil;
   Look look;
   std::unique_ptr<Rendering> rendering;
};

void answer(NSDictionary *reply) {
   NSError *error = nil;
   NSData *json = [NSJSONSerialization dataWithJSONObject:reply options:0 error:&error];

   if (json == nil) {
      json = [@"{\"error\":\"the reply could not be written\"}" dataUsingEncoding:NSUTF8StringEncoding];
   }

   fwrite(json.bytes, 1, json.length, stdout);
   fputc('\n', stdout);
   fflush(stdout);
}

// A request without an id is answered with a null one.
id reply_id(id request_id) {
   return request_id != nil ? request_id : [NSNull null];
}

void answer_error(id request_id, const std::string &problem) {
   answer(@{@"id": reply_id(request_id), @"error": @(problem.c_str())});
}

std::string describe(NSError *error) {
   return error != nil ? std::string(error.localizedDescription.UTF8String) : std::string("unknown error");
}

bool open_clip(Preview &preview, NSString *folder, NSMutableDictionary *reply, std::string &problem) {
   fs::path path = fs::u8path(folder.UTF8String);
   PSClip clip = ps_clip_open(path);

   if (!clip.valid) {
      problem = path.filename().string() + " can't be opened: " + clip.problem;

      return false;
   }

   if (clip.frames.empty()) {
      problem = path.filename().string() + " holds no frames";

      return false;
   }

   NSURL *url = [NSURL fileURLWithPath:@((path / kPSClipColorFile).c_str())];
   AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
   AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
   generator.requestedTimeToleranceBefore = kCMTimeZero;
   generator.requestedTimeToleranceAfter = kCMTimeZero;

   uint64_t first = clip.frames.front().host_time_ns;
   NSMutableArray *times = [NSMutableArray arrayWithCapacity:clip.frames.size()];

   for (const PSClipFrame &frame : clip.frames) {
      double milliseconds = double(frame.host_time_ns - first) / 1.0e6;
      [times addObject:@(std::round(milliseconds * 100.0) / 100.0)];
   }

   preview.folder = path;
   preview.clip = std::move(clip);
   preview.generator = generator;
   preview.rendering.reset();
   reply[@"frames"] = @(preview.clip.frames.size());
   reply[@"width"] = @(preview.clip.info.width);
   reply[@"height"] = @(preview.clip.info.height);
   reply[@"times"] = times;

   return true;
}

// Copies left in the preview's folder by an earlier server.
void remove_look_copies(const fs::path &support) {
   std::error_code error;

   for (const fs::directory_entry &entry : fs::directory_iterator(support, error)) {
      if (entry.path().filename().string().rfind("Look-", 0) == 0) {
         fs::remove(entry.path(), error);
      }
   }
}

// The first look starts the runtime on a copy of its preset; later ones load copies of
// their own, so a save the runtime still owes the last copy never lands on the next.
bool set_look(Preview &preview, id value, NSMutableDictionary *reply, std::string &problem) {
   if (value == [NSNull null]) {
      preview.look.active = false;
      preview.look.adding.clear();
      reply[@"look"] = [NSNull null];

      return true;
   }

   fs::path preset = fs::u8path([value UTF8String]);
   std::string name = preset.filename().string();
   fs::path support = ps_render_support_directory() / "Preview";
   std::error_code error;

   if (!fs::is_regular_file(preset, error)) {
      problem = name + " is not a preset file";

      return false;
   }

   if (!preview.look.started) {
      fs::create_directories(support, error);
      remove_look_copies(support);

      if (!ps_render_start_runtime(preset, support, kPreviewLog)) {
         problem = "the effects could not start with " + name;

         return false;
      }

      preview.look.started = true;
   } else {
      fs::path copy = support / ("Look-" + std::to_string(++preview.look.copies) + ".ini");
      fs::copy_file(preset, copy, fs::copy_options::overwrite_existing, error);

      if (error || !ps_fx_load_preset(copy)) {
         problem = name + " could not be loaded";

         return false;
      }
   }

   preview.look.active = true;
   preview.look.name = name;
   preview.look.adding.clear();

   if (preview.rendering != nullptr) {
      preview.rendering->last_rendered = -1;
   }

   reply[@"look"] = @(name.c_str());

   return true;
}

NSData *jpeg_data(CGImageRef image, double max_pixel_size) {
   NSMutableData *data = [NSMutableData data];
   CGImageDestinationRef destination = CGImageDestinationCreateWithData(
      (__bridge CFMutableDataRef)data, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, nullptr);

   if (destination == nullptr) {
      return nil;
   }

   NSMutableDictionary *properties = [NSMutableDictionary dictionary];
   properties[(id)kCGImageDestinationLossyCompressionQuality] = @(kJpegQuality);

   if (max_pixel_size > 0.0) {
      properties[(id)kCGImageDestinationImageMaxPixelSize] = @(max_pixel_size);
   }

   CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);

   bool written = CGImageDestinationFinalize(destination);
   CFRelease(destination);

   return written ? data : nil;
}

// The texture, 8-bit BGRA in sRGB and in shared memory, as a JPEG of at most `height`
// rows.
NSData *texture_jpeg(id<MTLTexture> texture, uint32_t height) {
   size_t width = texture.width;
   size_t rows = texture.height;
   size_t stride = width * 4;
   NSMutableData *pixels = [NSMutableData dataWithLength:stride * rows];

   [texture getBytes:pixels.mutableBytes bytesPerRow:stride fromRegion:MTLRegionMake2D(0, 0, width, rows) mipmapLevel:0];

   CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
   CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
   CGImageRef image = CGImageCreate(width, rows, 8, 32, stride, srgb,
                                    kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, nullptr, false,
                                    kCGRenderingIntentDefault);
   bool scales = rows > height;
   double longest = scales ? std::ceil(double(std::max(width, rows)) * double(height) / double(rows)) : 0.0;
   NSData *jpeg = image != nullptr ? jpeg_data(image, longest) : nil;

   CGImageRelease(image);
   CGDataProviderRelease(provider);
   CGColorSpaceRelease(srgb);

   return jpeg;
}

bool recorded_frame(Preview &preview, int64_t index, uint32_t height, NSMutableDictionary *reply,
                    std::string &problem) {
   const std::vector<PSClipFrame> &frames = preview.clip.frames;
   preview.generator.maximumSize = CGSizeMake(CGFloat(height) * 4.0, CGFloat(height));

   double seconds = double(frames[size_t(index)].host_time_ns - frames.front().host_time_ns) / 1.0e9;
   CMTime time = CMTimeMakeWithSeconds(seconds + kInsideFrameSeconds, 600000);
   __block CGImageRef image = nullptr;
   __block NSError *failure = nil;
   dispatch_semaphore_t done = dispatch_semaphore_create(0);

   [preview.generator generateCGImageAsynchronouslyForTime:time
                                         completionHandler:^(CGImageRef made, CMTime, NSError *error) {
                                            image = made != nullptr ? CGImageRetain(made) : nullptr;
                                            failure = error;
                                            dispatch_semaphore_signal(done);
                                         }];
   dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

   if (image == nullptr) {
      problem = "frame " + std::to_string(index) + " can't be shown: " + describe(failure);

      return false;
   }

   NSData *jpeg = jpeg_data(image, 0.0);
   CGImageRelease(image);

   if (jpeg == nil) {
      problem = "frame " + std::to_string(index) + " could not be compressed";

      return false;
   }

   reply[@"jpeg"] = [jpeg base64EncodedStringWithOptions:0];

   return true;
}

// Puts recorded frame `index` in the scene texture, decoding in order when it can and
// starting the movies again from the frame when it can't.
bool load_frame(Preview &preview, Rendering &rendering, uint32_t index, std::string &problem) {
   bool held = rendering.decoded.index == index;
   bool next = rendering.reader != nullptr && rendering.reader->next_index() == index;

   if (!held && !next) {
      rendering.decoded.release();
      rendering.reader = std::make_unique<PSClipReader>();

      if (!rendering.reader->open(preview.folder, preview.clip, index, problem)) {
         rendering.reader.reset();

         return false;
      }
   }

   if (!held && !ps_clip_decode(*rendering.reader, index, rendering.decoded, problem)) {
      if (problem.empty()) {
         problem = "frame " + std::to_string(index) + " is past the end of the recorded movies";
      }

      return false;
   }

   return ps_clip_upload(rendering.decoded.color, rendering.gpu.scene, "color.mov", problem)
      && ps_clip_upload(rendering.decoded.depth, rendering.gpu.depth_codes, "depth.mov", problem);
}

// How far the look has come on the frame just rendered.
struct LookProgress {
   PSFXRuntimeSummary summary;
   std::set<std::string> failed;  // effects the look turns on that did not build
   size_t built = 0;  // techniques the look turns on that built
   bool preparing = false;  // effects are compiling, or waiting to draw their first frame
   bool drew_all = false;  // the frame drew every technique that built
};

LookProgress look_progress(bool encoded, bool frame_has_depth, id<MTLDevice> device) {
   LookProgress progress;
   progress.summary = ps_fx_summary();
   bool pending = progress.summary.compiling_count > 0;

   for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
      if (!technique.enabled) {
         continue;
      }

      bool ready = technique.status == PSFXEffectStatus::ready;
      bool broken = technique.status == PSFXEffectStatus::failed;

      progress.built += ready ? 1 : 0;
      pending = pending || (!ready && !broken);

      if (broken) {
         progress.failed.insert(technique.effect_name);
      }
   }

   bool depth_waiting = frame_has_depth && progress.built > 0 && !ps_fx_depth_ready(device);
   bool guard_waiting = progress.summary.techniques_awaiting_guard > 0;
   bool drew_every_built = encoded && progress.summary.techniques_last_frame == progress.built;

   progress.preparing = pending || depth_waiting || guard_waiting;
   progress.drew_all = progress.built == 0 || drew_every_built;

   return progress;
}

// The look is ready once the frame drew all it built. Effects that built but did not
// draw are held back, by a GPU fault or the runtime's limits, and the notice says why.
void describe_look(const LookProgress &progress, NSMutableDictionary *reply) {
   NSMutableArray *failed_names = [NSMutableArray array];

   for (const std::string &name : progress.failed) {
      [failed_names addObject:@(name.c_str())];
   }

   reply[@"look"] = progress.preparing ? @"preparing" : @"ready";
   reply[@"failed"] = failed_names;

   bool held_back = !progress.preparing && !progress.drew_all;
   const PSFXRuntimeSummary &summary = progress.summary;
   std::string notice = !summary.fault_notice.empty() ? summary.fault_notice
      : held_back && !summary.bypass_reason.empty()   ? summary.bypass_reason
      : held_back                                     ? std::string("some effects did not draw")
                                                      : std::string();

   if (!notice.empty()) {
      reply[@"notice"] = @(notice.c_str());
   }
}

void reset_history(id<MTLCommandQueue> queue) {
   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
   ps_fx_reset_history(command_buffer);
   [command_buffer commit];
   [command_buffer waitUntilCompleted];
}

bool frame_with_look(Preview &preview, int64_t index, uint32_t height, bool before, NSMutableDictionary *reply,
                     std::string &problem) {
   if (!preview.look.active) {
      problem = "no look is set";

      return false;
   }

   if (preview.rendering == nullptr) {
      preview.rendering = std::make_unique<Rendering>();
   }

   Rendering &rendering = *preview.rendering;
   const PSClipInfo &info = preview.clip.info;
   uint32_t at = uint32_t(index);

   if (!rendering.gpu_ready) {
      if (!ps_clip_gpu_make(rendering.gpu, info, info.width, info.height, info.width, info.height, problem)) {
         return false;
      }

      rendering.gpu_ready = true;
   }

   if (!load_frame(preview, rendering, at, problem)) {
      return false;
   }

   if (before) {
      NSData *recorded = texture_jpeg(rendering.gpu.scene, height);

      if (recorded == nil) {
         problem = "frame " + std::to_string(index) + " could not be compressed";

         return false;
      }

      reply[@"before"] = [recorded base64EncodedStringWithOptions:0];
   }

   // Only the next recorded frame continues the history. The same frame again, as when
   // a setting changes on a paused frame, starts from nothing as a jump does: its own
   // result is not history to draw it from again, and the picture stays the same.
   bool continues = rendering.last_rendered == index - 1;
   bool frame_has_depth = (preview.clip.frames[at].flags & kPSClipFrameDepthValid) != 0;
   bool encoded = false;

   if (!continues) {
      reset_history(rendering.gpu.queue);
   }

   if (!ps_clip_render(rendering.gpu, preview.clip, at, true, false, kMaxFrameMs, encoded, problem)) {
      rendering.last_rendered = -1;

      return false;
   }

   // History carries on only from a frame that drew the whole look, so the first frame
   // that does starts it from nothing.
   LookProgress progress = look_progress(encoded, frame_has_depth, rendering.gpu.device);
   rendering.last_rendered = progress.drew_all ? index : -1;

   NSData *jpeg = texture_jpeg(rendering.gpu.scene, height);

   if (jpeg == nil) {
      problem = "frame " + std::to_string(index) + " could not be compressed";

      return false;
   }

   reply[@"jpeg"] = [jpeg base64EncodedStringWithOptions:0];
   describe_look(progress, reply);

   return true;
}

bool frame(Preview &preview, NSDictionary *request, int64_t index, uint32_t height, NSMutableDictionary *reply,
           std::string &problem) {
   if (preview.generator == nil) {
      problem = "no recording is open";

      return false;
   }

   bool known = index >= 0 && size_t(index) < preview.clip.frames.size();

   if (!known) {
      problem = "the recording has no frame " + std::to_string(index);

      return false;
   }

   bool effects = [request[@"effects"] isEqual:@YES];
   bool before = [request[@"before"] isEqual:@YES];
   bool made = effects ? frame_with_look(preview, index, height, before, reply, problem)
                       : recorded_frame(preview, index, height, reply, problem);

   if (made) {
      reply[@"frame"] = @(index);
   }

   return made;
}

// The look's effects and settings, a change to them, or the look written as a preset.
bool edit_look(Preview &preview, NSDictionary *request, NSMutableDictionary *reply, std::string &problem) {
   if (!preview.look.active) {
      problem = "no look is set";

      return false;
   }

   // An effect added while it loaded turns on as soon as it is asked about again.
   ps_look_finish_adds(preview.look.adding);

   if ([request[@"settings"] isEqual:@YES]) {
      reply[@"effects"] = ps_look_effects(preview.look.listed);

      return true;
   }

   if ([request[@"catalog"] isEqual:@YES]) {
      reply[@"effects"] = ps_look_catalog();

      return true;
   }

   if (request[@"add"] != nil) {
      return ps_look_add_effect(request, preview.look.adding, problem);
   }

   if (request[@"technique"] != nil) {
      return ps_look_set_technique(request, problem);
   }

   if (request[@"setting"] != nil) {
      return ps_look_change_setting(request[@"setting"], problem);
   }

   fs::path destination = fs::u8path([request[@"save"] UTF8String]);
   bool folder_exists = fs::is_directory(destination.parent_path());

   if (destination.filename().empty() || !folder_exists) {
      problem = "a look is saved into a folder that exists";

      return false;
   }

   return ps_look_save(destination, problem);
}

bool whole_number(id value, double low, double high) {
   if (![value isKindOfClass:[NSNumber class]]) {
      return false;
   }

   double number = [value doubleValue];

   return number >= low && number <= high && number == std::floor(number);
}

void handle(Preview &preview, const std::string &line) {
   NSData *data = [NSData dataWithBytes:line.data() length:line.size()];
   id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];

   if (![parsed isKindOfClass:[NSDictionary class]]) {
      answer_error(nil, "a request is one JSON object per line");

      return;
   }

   NSDictionary *request = parsed;
   id request_id = request[@"id"];
   NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObject:reply_id(request_id) forKey:@"id"];
   id look = request[@"look"];
   bool look_valid = [look isKindOfClass:[NSString class]] || look == [NSNull null];
   bool edits_look = [request[@"settings"] isEqual:@YES] || [request[@"catalog"] isEqual:@YES]
      || request[@"add"] != nil || request[@"technique"] != nil || request[@"setting"] != nil
      || [request[@"save"] isKindOfClass:[NSString class]];
   std::string problem;
   bool done = false;

   if ([request[@"open"] isKindOfClass:[NSString class]]) {
      done = open_clip(preview, request[@"open"], reply, problem);
   } else if (look_valid) {
      done = set_look(preview, look, reply, problem);
   } else if (edits_look) {
      done = edit_look(preview, request, reply, problem);
   } else if (whole_number(request[@"frame"], 0.0, 4294967295.0)) {
      id asked_height = request[@"height"];
      bool height_given = asked_height != nil;
      bool height_valid = whole_number(asked_height, 2.0, kMaxHeight);

      if (height_given && !height_valid) {
         problem = "height is a whole number from 2 to " + std::to_string(kMaxHeight);
      } else {
         uint32_t height = height_given ? [asked_height unsignedIntValue] : kDefaultHeight;
         done = frame(preview, request, [request[@"frame"] longLongValue], height, reply, problem);
      }
   } else {
      problem = "a request asks to open a recording, set or change a look, or for a frame";
   }

   if (!done) {
      answer_error(request_id, problem);

      return;
   }

   answer(reply);
}

void stop_now(int) {
   ps_fx_exit_cleanly_from_signal();
}

}  // namespace

int ps_render_serve_command(int argc, char **) {
   if (argc != 2) {
      fprintf(stderr, "usage: prismshade-render serve, with requests on stdin\n");

      return 2;
   }

   std::signal(SIGINT, stop_now);
   std::signal(SIGTERM, stop_now);

   Preview preview;
   std::string line;

   while (std::getline(std::cin, line)) {
      @autoreleasepool {
         if (!line.empty()) {
            handle(preview, line);
         }
      }
   }

   return 0;
}
