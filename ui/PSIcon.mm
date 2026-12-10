#import "PSIcon.h"

#include <algorithm>
#include <cmath>

namespace {

// The body is darkened against the untouched white notch so the two stay
// legible against each other at Dock size.
const float kRainbowDarken = 0.5f;

float clamp_unit(float value) {
   if (value < 0.0f) {
      return 0.0f;
   }

   if (value > 1.0f) {
      return 1.0f;
   }

   return value;
}

struct HSV {
   float hue;
   float saturation;
   float value;
};

HSV rgb_to_hsv(float red, float green, float blue) {
   float maximum = std::max({red, green, blue});
   float minimum = std::min({red, green, blue});
   float delta = maximum - minimum;

   HSV out;
   out.value = maximum;
   out.saturation = maximum > 0.0f ? delta / maximum : 0.0f;
   out.hue = 0.0f;

   if (delta <= 0.0f) {
      return out;
   }

   if (maximum == red) {
      out.hue = 60.0f * fmodf((green - blue) / delta, 6.0f);
   } else if (maximum == green) {
      out.hue = 60.0f * (((blue - red) / delta) + 2.0f);
   } else {
      out.hue = 60.0f * (((red - green) / delta) + 4.0f);
   }

   if (out.hue < 0.0f) {
      out.hue += 360.0f;
   }

   return out;
}

void hsv_to_rgb(HSV in, float *red, float *green, float *blue) {
   float chroma = in.value * in.saturation;
   float sector = fmodf(in.hue / 60.0f, 6.0f);
   float second = chroma * (1.0f - fabsf(fmodf(sector, 2.0f) - 1.0f));
   float match = in.value - chroma;

   float r = 0.0f;
   float g = 0.0f;
   float b = 0.0f;

   if (sector < 1.0f) {
      r = chroma; g = second; b = 0.0f;
   } else if (sector < 2.0f) {
      r = second; g = chroma; b = 0.0f;
   } else if (sector < 3.0f) {
      r = 0.0f; g = chroma; b = second;
   } else if (sector < 4.0f) {
      r = 0.0f; g = second; b = chroma;
   } else if (sector < 5.0f) {
      r = second; g = 0.0f; b = chroma;
   } else {
      r = chroma; g = 0.0f; b = second;
   }

   *red = r + match;
   *green = g + match;
   *blue = b + match;
}

float smoothstep(float edge0, float edge1, float x) {
   float t = (x - edge0) / (edge1 - edge0);
   t = clamp_unit(t);

   return t * t * (3.0f - 2.0f * t);
}

// The Roblox body sits near hue 232 at high saturation; the notch is pure
// white. Weight by distance from that hue and by saturation so the notch and
// its antialiased border stay untouched.
float blue_weight(HSV color) {
   const float body_hue = 232.0f;
   const float hue_tolerance = 55.0f;

   float hue_distance = fabsf(color.hue - body_hue);
   if (hue_distance > 180.0f) {
      hue_distance = 360.0f - hue_distance;
   }

   float hue_match = 1.0f - smoothstep(0.0f, hue_tolerance, hue_distance);
   float saturation_match = smoothstep(0.06f, 0.35f, color.saturation);

   return hue_match * saturation_match;
}

NSBitmapImageRep *rasterise(NSImage *source, NSInteger size) {
   NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:NULL
                    pixelsWide:size
                    pixelsHigh:size
                 bitsPerSample:8
               samplesPerPixel:4
                      hasAlpha:YES
                      isPlanar:NO
                colorSpaceName:NSDeviceRGBColorSpace
                   bytesPerRow:size * 4
                  bitsPerPixel:32];

   if (rep == nil) {
      return nil;
   }

   NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
   if (context == nil) {
      return nil;
   }

   [NSGraphicsContext saveGraphicsState];
   [NSGraphicsContext setCurrentContext:context];

   CGFloat dimension = (CGFloat)size;

   [source drawInRect:NSMakeRect(0, 0, dimension, dimension)
             fromRect:NSZeroRect
            operation:NSCompositingOperationCopy
             fraction:1.0];

   [NSGraphicsContext restoreGraphicsState];

   return rep;
}

}

NSImage *ps_icon_rainbow_image(NSImage *source, NSInteger size) {
   if (source == nil || size <= 0) {
      return nil;
   }

   NSBitmapImageRep *rep = rasterise(source, size);
   if (rep == nil) {
      return nil;
   }

   unsigned char *pixels = rep.bitmapData;
   if (pixels == NULL) {
      return nil;
   }

   NSInteger min_x = size;
   NSInteger min_y = size;
   NSInteger max_x = 0;
   NSInteger max_y = 0;

   for (NSInteger y = 0; y < size; y++) {
      for (NSInteger x = 0; x < size; x++) {
         if (pixels[(y * size + x) * 4 + 3] == 0) {
            continue;
         }

         min_x = std::min(min_x, x);
         min_y = std::min(min_y, y);
         max_x = std::max(max_x, x);
         max_y = std::max(max_y, y);
      }
   }

   if (max_x < min_x || max_y < min_y) {
      return nil;
   }

   // Sweep across the artwork's own diagonal rather than the full canvas, so
   // the spectrum starts and ends on visible pixels instead of in the
   // transparent corners.
   const float origin = (float)(min_x + min_y);
   const float span = (float)((max_x - min_x) + (max_y - min_y));

   for (NSInteger y = 0; y < size; y++) {
      for (NSInteger x = 0; x < size; x++) {
         NSInteger offset = (y * size + x) * 4;

         float alpha = pixels[offset + 3] / 255.0f;
         if (alpha <= 0.0f) {
            continue;
         }

         float red = pixels[offset + 0] / 255.0f;
         float green = pixels[offset + 1] / 255.0f;
         float blue = pixels[offset + 2] / 255.0f;

         HSV color = rgb_to_hsv(red, green, blue);
         float weight = blue_weight(color);

         if (weight <= 0.0f) {
            continue;
         }

         HSV swept = color;
         swept.value = color.value * kRainbowDarken;
         float sweep = span > 0.0f ? ((float)(x + y) - origin) / span : 0.0f;
         swept.hue = fmodf(clamp_unit(sweep) * 360.0f, 360.0f);

         float swept_red = 0.0f;
         float swept_green = 0.0f;
         float swept_blue = 0.0f;
         hsv_to_rgb(swept, &swept_red, &swept_green, &swept_blue);

         pixels[offset + 0] = (unsigned char)lroundf(clamp_unit(red + (swept_red - red) * weight) * 255.0f);
         pixels[offset + 1] = (unsigned char)lroundf(clamp_unit(green + (swept_green - green) * weight) * 255.0f);
         pixels[offset + 2] = (unsigned char)lroundf(clamp_unit(blue + (swept_blue - blue) * weight) * 255.0f);
      }
   }

   CGFloat dimension = (CGFloat)size;
   NSImage *out = [[NSImage alloc] initWithSize:NSMakeSize(dimension, dimension)];
   [out addRepresentation:rep];

   return out;
}

void ps_icon_apply_rainbow(void) {
   NSImage *current = [NSApplication sharedApplication].applicationIconImage;

   if (current == nil) {
      current = [[NSWorkspace sharedWorkspace] iconForFile:[NSBundle mainBundle].bundlePath];
   }

   NSImage *rainbow = ps_icon_rainbow_image(current, 512);

   if (rainbow == nil) {
      return;
   }

   [NSApplication sharedApplication].applicationIconImage = rainbow;
}
