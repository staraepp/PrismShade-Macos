#pragma once

#import <CoreVideo/CoreVideo.h>

#include <cstdint>
#include <filesystem>
#include <memory>
#include <string>

#include "PSClipFormat.h"

// Reads a clip's two movies in step (ADR 0015), one recorded frame at a time from any
// frame on, and checks each frame's time against frames.bin: color as 16-bit RGBA, the
// stored presented frame rounded to 8 bits on upload, and depth as 16-bit RGBA with its code in alpha.
class PSClipReader {
public:
   PSClipReader();
   ~PSClipReader();
   PSClipReader(const PSClipReader &) = delete;
   PSClipReader &operator=(const PSClipReader &) = delete;

   bool open(const std::filesystem::path &folder, const PSClip &clip, uint32_t first, std::string &problem);

   // The next recorded frame, retained for the caller to release. False at the end of
   // either movie, which an interrupted recording can reach before frames.bin's last
   // frame, or with `problem` set when the movies and frames.bin disagree.
   bool next(CVPixelBufferRef &color, CVPixelBufferRef &depth, std::string &problem);

   // The recorded frame next() returns next.
   uint32_t next_index() const;

private:
   struct Movies;
   std::unique_ptr<Movies> movies_;
};
