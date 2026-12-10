#pragma once

#import <CoreVideo/CoreVideo.h>

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>

// Writes an export: H.264 or HEVC video from 8-bit BGRA frames and, when there is
// sound, AAC from interleaved float samples, into a hidden partial file beside the
// output that is renamed into place once finished, so a failed or cancelled export
// leaves nothing behind. The container follows the output's extension: .mp4 and .m4v
// are MPEG-4, .mov is QuickTime.

struct PSExportSettings {
   std::filesystem::path out;
   bool hevc = false;
   uint32_t width = 0;
   uint32_t height = 0;
   uint32_t fps = 60;
   uint64_t frames = 0;  // the export's length in output frames; no sound is written past it
   uint32_t bit_rate = 0;
   double sample_rate = 0.0;  // 0 writes no sound
   uint32_t channels = 0;
   // Fills `count` interleaved sound frames from sound frame `first`.
   std::function<void(uint64_t first, size_t count, float *out)> sound;
   // True once the export is to stop. Asked while waiting on the encoder and finishing,
   // and last just before the finished file is moved into place.
   std::function<bool()> stopped;
};

// True when `out` names a container the writer makes.
bool ps_export_container_known(const std::filesystem::path &out);

class PSExportWriter {
public:
   PSExportWriter();
   ~PSExportWriter();  // cancels an export that was not finished
   PSExportWriter(const PSExportWriter &) = delete;
   PSExportWriter &operator=(const PSExportWriter &) = delete;

   bool open(const PSExportSettings &settings, std::string &problem);

   // A buffer for the next frame at the encoded size, 32-bit BGRA, for the caller to
   // fill and pass to append_frame. Null with `problem` set when none can be made.
   CVPixelBufferRef make_frame(std::string &problem);

   // Appends output frame `index`, shown at index / fps seconds, and releases it. The
   // sound up to the frame's end is appended with it.
   bool append_frame(CVPixelBufferRef frame, uint64_t index, std::string &problem);

   // Ends the export after `frames` output frames, with the sound cut to the same
   // length, and renames it into place. A stop asked for before the rename cancels the
   // export instead, once the encoder has finished with the partial file.
   bool finish(uint64_t frames, std::string &problem);

   void cancel();

private:
   struct Writer;
   std::unique_ptr<Writer> writer_;
};
