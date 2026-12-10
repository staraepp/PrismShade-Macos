#pragma once

#import <Metal/Metal.h>

#include <cstddef>
#include <cstdint>

// How the grade and deband probes read single texels of the scene back on the
// CPU. Only the scene formats Roblox has been seen to use are decoded; the
// probes skip any other format rather than copy with the wrong texel size.

// Bytes one texel takes in a buffer copy, or 0 for a format the probes don't read.
NSUInteger ps_probe_texel_bytes(MTLPixelFormat format);

// The red channel in 10-bit levels (0 to 1023 for the range 0 to 1), from the
// stored 8 or 10 bit code or the half float.
double ps_probe_red_level(MTLPixelFormat format, const uint8_t *texel);

// The texel's bytes as hex, last byte first, as a little-endian word reads.
void ps_probe_texel_hex(const uint8_t *texel, NSUInteger bytes, char *text, size_t text_size);
