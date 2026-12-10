#include "PSColorMath.h"

#include <algorithm>
#include <cmath>

PSColorMatrix3 ps_color_matrix_identity(void) {
   return {{1.0f, 0.0f, 0.0f,
            0.0f, 1.0f, 0.0f,
            0.0f, 0.0f, 1.0f}};
}

PSColorMatrix3 ps_color_matrix_multiply(PSColorMatrix3 left, PSColorMatrix3 right) {
   PSColorMatrix3 result = {};

   for (int row = 0; row < 3; row++) {
      for (int column = 0; column < 3; column++) {
         result.values[row * 3 + column] =
            left.values[row * 3 + 0] * right.values[0 * 3 + column] +
            left.values[row * 3 + 1] * right.values[1 * 3 + column] +
            left.values[row * 3 + 2] * right.values[2 * 3 + column];
      }
   }

   return result;
}

PSColorMatrix3 ps_color_matrix_mix(PSColorMatrix3 from, PSColorMatrix3 to, float amount) {
   PSColorMatrix3 result = {};

   for (int index = 0; index < 9; index++) {
      result.values[index] = from.values[index] +
                             (to.values[index] - from.values[index]) * amount;
   }

   return result;
}

static void ps_color_cct_to_xy(float kelvin, float duv, float *out_x, float *out_y) {
   float temperature = std::clamp(kelvin, 1667.0f, 25000.0f);
   float inverse = 1000.0f / temperature;
   float inverse2 = inverse * inverse;
   float inverse3 = inverse2 * inverse;
   float x = 0.0f;

   if (temperature < 4000.0f) {
      x = -0.2661239f * inverse3 - 0.2343589f * inverse2 +
          0.8776956f * inverse + 0.179910f;
   } else {
      x = -3.0258469f * inverse3 + 2.1070379f * inverse2 +
          0.2226347f * inverse + 0.240390f;
   }

   float x2 = x * x;
   float x3 = x2 * x;
   float y = 0.0f;

   if (temperature < 2222.0f) {
      y = -1.1063814f * x3 - 1.34811020f * x2 + 2.18555832f * x - 0.20219683f;
   } else if (temperature < 4000.0f) {
      y = -0.9549476f * x3 - 1.37418593f * x2 + 2.09137015f * x - 0.16748867f;
   } else {
      y = 3.0817580f * x3 - 5.87338670f * x2 + 3.75112997f * x - 0.37001483f;
   }

   *out_x = x;
   *out_y = y + duv * 0.05f;
}

PSColorMatrix3 ps_color_white_balance_matrix(float kelvin, float duv, float strength) {
   static const PSColorMatrix3 kRgbToXyz = {{
      0.4124564f, 0.3575761f, 0.1804375f,
      0.2126729f, 0.7151522f, 0.0721750f,
      0.0193339f, 0.1191920f, 0.9503041f,
   }};
   static const PSColorMatrix3 kXyzToRgb = {{
      3.2404542f, -1.5371385f, -0.4985314f,
      -0.9692660f, 1.8760108f, 0.0415560f,
      0.0556434f, -0.2040259f, 1.0572252f,
   }};
   static const PSColorMatrix3 kCat02 = {{
      0.7328f, 0.4296f, -0.1624f,
      -0.7036f, 1.6975f, 0.0061f,
      0.0030f, 0.0136f, 0.9834f,
   }};
   static const PSColorMatrix3 kCat02Inverse = {{
      1.096124f, -0.278869f, 0.182745f,
      0.454369f, 0.473533f, 0.072098f,
      -0.009628f, -0.005698f, 1.015326f,
   }};

   float target_x = 0.0f;
   float target_y = 0.0f;
   ps_color_cct_to_xy(kelvin, duv, &target_x, &target_y);

   float source_x = 0.0f;
   float source_y = 0.0f;
   ps_color_cct_to_xy(6500.0f, 0.0f, &source_x, &source_y);

   float target[3] = {
      target_x / std::max(target_y, 1e-4f),
      1.0f,
      (1.0f - target_x - target_y) / std::max(target_y, 1e-4f),
   };
   float source[3] = {
      source_x / std::max(source_y, 1e-4f),
      1.0f,
      (1.0f - source_x - source_y) / std::max(source_y, 1e-4f),
   };
   float target_cone[3] = {};
   float source_cone[3] = {};

   for (int row = 0; row < 3; row++) {
      target_cone[row] = kCat02.values[row * 3 + 0] * target[0] +
                         kCat02.values[row * 3 + 1] * target[1] +
                         kCat02.values[row * 3 + 2] * target[2];
      source_cone[row] = kCat02.values[row * 3 + 0] * source[0] +
                         kCat02.values[row * 3 + 1] * source[1] +
                         kCat02.values[row * 3 + 2] * source[2];
   }

   PSColorMatrix3 ratio = {};
   ratio.values[0] = target_cone[0] / std::max(source_cone[0], 1e-4f);
   ratio.values[4] = target_cone[1] / std::max(source_cone[1], 1e-4f);
   ratio.values[8] = target_cone[2] / std::max(source_cone[2], 1e-4f);

   PSColorMatrix3 adaptation = ps_color_matrix_multiply(
      kCat02Inverse, ps_color_matrix_multiply(ratio, kCat02));
   PSColorMatrix3 combined = ps_color_matrix_multiply(
      kXyzToRgb, ps_color_matrix_multiply(adaptation, kRgbToXyz));
   float green = combined.values[3] + combined.values[4] + combined.values[5];

   if (green > 1e-4f) {
      for (float &value : combined.values) {
         value /= green;
      }
   }

   float clamped_strength = std::clamp(strength, 0.0f, 1.0f);

   return ps_color_matrix_mix(ps_color_matrix_identity(), combined, clamped_strength);
}
