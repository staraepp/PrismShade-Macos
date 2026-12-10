#include "PSProbeTexel.h"

#include <cmath>
#include <cstdio>

namespace {

uint16_t read_u16(const uint8_t *bytes) {
   return (uint16_t)(bytes[0] | (bytes[1] << 8));
}

uint32_t read_u32(const uint8_t *bytes) {
   return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) | ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

double half_value(uint16_t bits) {
   int exponent = (bits >> 10) & 0x1F;
   int mantissa = bits & 0x3FF;
   double magnitude = 0.0;

   if (exponent == 0) {
      magnitude = std::ldexp((double)mantissa, -24);
   } else if (exponent == 31) {
      magnitude = mantissa != 0 ? NAN : INFINITY;
   } else {
      magnitude = std::ldexp((double)(mantissa + 1024), exponent - 25);
   }

   return (bits & 0x8000) != 0 ? -magnitude : magnitude;
}

}  // namespace

NSUInteger ps_probe_texel_bytes(MTLPixelFormat format) {
   switch (format) {
      case MTLPixelFormatRGBA8Unorm:
      case MTLPixelFormatBGRA8Unorm:
      case MTLPixelFormatRGB10A2Unorm:
         return 4;
      case MTLPixelFormatRGBA16Float:
         return 8;
      default:
         return 0;
   }
}

double ps_probe_red_level(MTLPixelFormat format, const uint8_t *texel) {
   const double levels = 1023.0;

   switch (format) {
      case MTLPixelFormatRGBA8Unorm:
         return texel[0] * levels / 255.0;
      case MTLPixelFormatBGRA8Unorm:
         return texel[2] * levels / 255.0;
      case MTLPixelFormatRGB10A2Unorm:
         return (double)(read_u32(texel) & 0x3FFu);
      case MTLPixelFormatRGBA16Float:
         return half_value(read_u16(texel)) * levels;
      default:
         return 0.0;
   }
}

void ps_probe_texel_hex(const uint8_t *texel, NSUInteger bytes, char *text, size_t text_size) {
   size_t written = 0;

   if (text_size > 0) {
      text[0] = '\0';
   }

   for (NSUInteger index = bytes; index-- > 0 && written + 3 <= text_size;) {
      written += (size_t)snprintf(text + written, text_size - written, "%02x", texel[index]);
   }
}
