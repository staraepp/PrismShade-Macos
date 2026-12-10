#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

// The files one effects-input dump writes, laid out the way the ReShade reference tools read a
// scene: the color as RGBA8, the depth as float32 exactly as the game wrote it, and a small text
// description. Pure file work with no GPU, so a test can run it on the CPU.
struct PSFXInputDumpFrame {
   size_t width = 0;
   size_t height = 0;

   // width * height * 4 bytes, tightly packed, blue first as the drawable stores it.
   const uint8_t *bgra = nullptr;

   // width * height floats, or null when no usable depth reached the effects for this present.
   const float *depth = nullptr;

   float depth_near = 0.0f;
   float depth_far = 0.0f;
   uint64_t present_index = 0;
};

// Keeps letters, digits, dash and underscore, at most 48 of them, so a request file can never
// name a path outside the dump folder. Everything else is dropped.
std::string ps_fx_input_dump_clean_name(const std::string &requested);

// Writes <name>.color.rgba8, <name>.depth.f32 (only with depth) and <name>.json into the
// directory, creating it when needed. Each file appears under its final name only once complete,
// and the json is written last, so its presence means the dump is whole.
bool ps_fx_input_dump_write(const std::string &directory, const std::string &name, const PSFXInputDumpFrame &frame);
