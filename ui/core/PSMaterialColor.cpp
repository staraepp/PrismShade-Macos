#include "PSMaterialColor.h"

#include <algorithm>
#include <cmath>

namespace {

constexpr double kPi = 3.14159265358979323846;

double radians(double degrees) {
   return degrees * kPi / 180.0;
}

double degrees(double radians_value) {
   return radians_value * 180.0 / kPi;
}

double sanitize_degrees(double value) {
   double wrapped = std::fmod(value, 360.0);

   return wrapped < 0.0 ? wrapped + 360.0 : wrapped;
}

double linearized(int channel) {
   double normalized = channel / 255.0;

   if (normalized <= 0.040449936) {
      return normalized / 12.92 * 100.0;
   }

   return std::pow((normalized + 0.055) / 1.055, 2.4) * 100.0;
}

int delinearized(double component) {
   double normalized = component / 100.0;
   double encoded = normalized <= 0.0031308 ? normalized * 12.92 : 1.055 * std::pow(normalized, 1.0 / 2.4) - 0.055;

   return static_cast<int>(std::clamp(std::round(encoded * 255.0), 0.0, 255.0));
}

// CIE L* from relative luminance Y (0 to 100), and back.
double lstar_from_y(double y) {
   double ratio = y / 100.0;
   double epsilon = 216.0 / 24389.0;
   double kappa = 24389.0 / 27.0;

   if (ratio <= epsilon) {
      return kappa * ratio;
   }

   return 116.0 * std::cbrt(ratio) - 16.0;
}

double y_from_lstar(double lstar) {
   double epsilon = 216.0 / 24389.0;
   double kappa = 24389.0 / 27.0;
   double fy = (lstar + 16.0) / 116.0;
   double cubed = fy * fy * fy;

   if (cubed > epsilon) {
      return cubed * 100.0;
   }

   return lstar / kappa * 100.0;
}

struct Xyz {
   double x;
   double y;
   double z;
};

Xyz xyz_from_argb(uint32_t argb) {
   double r = linearized(static_cast<int>((argb >> 16) & 0xFF));
   double g = linearized(static_cast<int>((argb >> 8) & 0xFF));
   double b = linearized(static_cast<int>(argb & 0xFF));

   return {
      0.41233895 * r + 0.35762064 * g + 0.18051042 * b,
      0.2126 * r + 0.7152 * g + 0.0722 * b,
      0.01932141 * r + 0.11916382 * g + 0.95034478 * b,
   };
}

// An sRGB colour from XYZ, clamped to the gamut.
uint32_t argb_from_xyz(const Xyz &xyz) {
   double r = 3.2413774792388685 * xyz.x - 1.5376652402851851 * xyz.y - 0.49885366846268053 * xyz.z;
   double g = -0.9691452513005321 * xyz.x + 1.8758853451067872 * xyz.y + 0.04156585616912061 * xyz.z;
   double b = 0.05562093689691305 * xyz.x - 0.20395524564742123 * xyz.y + 1.0571799111220335 * xyz.z;

   return 0xFF000000u | (static_cast<uint32_t>(delinearized(r)) << 16) | (static_cast<uint32_t>(delinearized(g)) << 8)
      | static_cast<uint32_t>(delinearized(b));
}

// Whether XYZ is inside the sRGB gamut, with a little room for rounding.
bool in_gamut(const Xyz &xyz) {
   double r = 3.2413774792388685 * xyz.x - 1.5376652402851851 * xyz.y - 0.49885366846268053 * xyz.z;
   double g = -0.9691452513005321 * xyz.x + 1.8758853451067872 * xyz.y + 0.04156585616912061 * xyz.z;
   double b = 0.05562093689691305 * xyz.x - 0.20395524564742123 * xyz.y + 1.0571799111220335 * xyz.z;
   constexpr double kRoom = 0.05;

   return r >= -kRoom && r <= 100.0 + kRoom && g >= -kRoom && g <= 100.0 + kRoom && b >= -kRoom && b <= 100.0 + kRoom;
}

// CAM16 under the viewing conditions Material uses: a D65 white, an adapting luminance of 11.72
// cd/m2 (a mid-grey background), an average surround.
struct Viewing {
   double white_x = 95.047;
   double white_y = 100.0;
   double white_z = 108.883;
   double adapting_luminance;
   double nbb;
   double ncb;
   double c;
   double nc;
   double n;
   double z;
   double fl;
   double aw;
   double rgb_d[3];

   Viewing() {
      adapting_luminance = 200.0 / kPi * y_from_lstar(50.0) / 100.0;
      n = y_from_lstar(50.0) / white_y;

      double r_w = white_x * 0.401288 + white_y * 0.650173 + white_z * -0.051461;
      double g_w = white_x * -0.250268 + white_y * 1.204414 + white_z * 0.045854;
      double b_w = white_x * -0.002079 + white_y * 0.048952 + white_z * 0.953127;
      double surround = 2.0;
      double f = 0.8 + surround / 10.0;

      c = f >= 0.9 ? 0.59 + (0.69 - 0.59) * ((f - 0.9) * 10.0) : 0.525 + (0.59 - 0.525) * ((f - 0.8) * 10.0);

      double d = f * (1.0 - (1.0 / 3.6) * std::exp((-adapting_luminance - 42.0) / 92.0));

      d = std::clamp(d, 0.0, 1.0);
      nc = f;
      rgb_d[0] = d * (100.0 / r_w) + 1.0 - d;
      rgb_d[1] = d * (100.0 / g_w) + 1.0 - d;
      rgb_d[2] = d * (100.0 / b_w) + 1.0 - d;

      double k = 1.0 / (5.0 * adapting_luminance + 1.0);
      double k4 = k * k * k * k;
      double k4f = 1.0 - k4;

      fl = k4 * adapting_luminance + 0.1 * k4f * k4f * std::cbrt(5.0 * adapting_luminance);
      z = 1.48 + std::sqrt(n);
      nbb = 0.725 / std::pow(n, 0.2);
      ncb = nbb;

      double factors[3] = {
         std::pow(fl * rgb_d[0] * r_w / 100.0, 0.42),
         std::pow(fl * rgb_d[1] * g_w / 100.0, 0.42),
         std::pow(fl * rgb_d[2] * b_w / 100.0, 0.42),
      };
      double adapted[3];

      for (int index = 0; index < 3; index += 1) {
         adapted[index] = 400.0 * factors[index] / (factors[index] + 27.13);
      }

      aw = (40.0 * adapted[0] + 20.0 * adapted[1] + adapted[2]) / 20.0 * nbb;
   }
};

const Viewing &viewing() {
   static const Viewing conditions;

   return conditions;
}

struct Cam {
   double hue;
   double chroma;
   double j;
};

Cam cam_from_xyz(const Xyz &xyz) {
   const Viewing &v = viewing();
   double r_c = 0.401288 * xyz.x + 0.650173 * xyz.y - 0.051461 * xyz.z;
   double g_c = -0.250268 * xyz.x + 1.204414 * xyz.y + 0.045854 * xyz.z;
   double b_c = -0.002079 * xyz.x + 0.048952 * xyz.y + 0.953127 * xyz.z;
   double r_d = v.rgb_d[0] * r_c;
   double g_d = v.rgb_d[1] * g_c;
   double b_d = v.rgb_d[2] * b_c;
   double r_af = std::pow(v.fl * std::fabs(r_d) / 100.0, 0.42);
   double g_af = std::pow(v.fl * std::fabs(g_d) / 100.0, 0.42);
   double b_af = std::pow(v.fl * std::fabs(b_d) / 100.0, 0.42);
   double r_a = (r_d < 0 ? -1.0 : 1.0) * 400.0 * r_af / (r_af + 27.13);
   double g_a = (g_d < 0 ? -1.0 : 1.0) * 400.0 * g_af / (g_af + 27.13);
   double b_a = (b_d < 0 ? -1.0 : 1.0) * 400.0 * b_af / (b_af + 27.13);
   double a = (11.0 * r_a + -12.0 * g_a + b_a) / 11.0;
   double b = (r_a + g_a - 2.0 * b_a) / 9.0;
   double u = (20.0 * r_a + 20.0 * g_a + 21.0 * b_a) / 20.0;
   double p2 = (40.0 * r_a + 20.0 * g_a + b_a) / 20.0;
   double hue = sanitize_degrees(degrees(std::atan2(b, a)));
   double ac = p2 * v.nbb;
   double j = 100.0 * std::pow(ac / v.aw, v.c * v.z);
   double hue_prime = hue < 20.14 ? hue + 360.0 : hue;
   double e_hue = 0.25 * (std::cos(radians(hue_prime) + 2.0) + 3.8);
   double p1 = 50000.0 / 13.0 * e_hue * v.nc * v.ncb;
   double t = p1 * std::sqrt(a * a + b * b) / (u + 0.305);
   double alpha = std::pow(t, 0.9) * std::pow(1.64 - std::pow(0.29, v.n), 0.73);
   double chroma = alpha * std::sqrt(j / 100.0);

   return {hue, chroma, j};
}

Xyz xyz_from_cam(double hue, double chroma, double j) {
   const Viewing &v = viewing();
   double alpha = (chroma == 0.0 || j == 0.0) ? 0.0 : chroma / std::sqrt(j / 100.0);
   double t = std::pow(alpha / std::pow(1.64 - std::pow(0.29, v.n), 0.73), 1.0 / 0.9);
   double h_rad = radians(hue);
   double e_hue = 0.25 * (std::cos(h_rad + 2.0) + 3.8);
   double ac = v.aw * std::pow(j / 100.0, 1.0 / v.c / v.z);
   double p1 = e_hue * (50000.0 / 13.0) * v.nc * v.ncb;
   double p2 = ac / v.nbb;
   double h_sin = std::sin(h_rad);
   double h_cos = std::cos(h_rad);
   double gamma = 23.0 * (p2 + 0.305) * t / (23.0 * p1 + 11.0 * t * h_cos + 108.0 * t * h_sin);
   double a = gamma * h_cos;
   double b = gamma * h_sin;
   double r_a = (460.0 * p2 + 451.0 * a + 288.0 * b) / 1403.0;
   double g_a = (460.0 * p2 - 891.0 * a - 261.0 * b) / 1403.0;
   double b_a = (460.0 * p2 - 220.0 * a - 6300.0 * b) / 1403.0;

   auto unadapt = [&](double adapted) {
      double base = std::max(0.0, 27.13 * std::fabs(adapted) / (400.0 - std::fabs(adapted)));

      return (adapted < 0 ? -1.0 : 1.0) * (100.0 / v.fl) * std::pow(base, 1.0 / 0.42);
   };
   double r_f = unadapt(r_a) / v.rgb_d[0];
   double g_f = unadapt(g_a) / v.rgb_d[1];
   double b_f = unadapt(b_a) / v.rgb_d[2];

   return {
      1.86206786 * r_f - 1.01125463 * g_f + 0.14918677 * b_f,
      0.38752654 * r_f + 0.62144744 * g_f - 0.00897398 * b_f,
      -0.01584150 * r_f - 0.03412294 * g_f + 1.04996444 * b_f,
   };
}

uint32_t argb_from_lstar(double lstar) {
   int component = delinearized(y_from_lstar(lstar));

   return 0xFF000000u | (static_cast<uint32_t>(component) << 16) | (static_cast<uint32_t>(component) << 8)
      | static_cast<uint32_t>(component);
}

double lstar_from_argb(uint32_t argb) {
   return lstar_from_y(xyz_from_argb(argb).y);
}

// For one chroma, the colour whose tone matches, found by narrowing the CAM16 lightness J. Empty
// when the chroma does not fit the sRGB gamut at that tone.
bool find_by_j(double hue, double chroma, double tone, uint32_t *result) {
   double low = 0.0;
   double high = 100.0;
   double best_distance = 1000.0;
   bool found = false;

   while (high - low > 0.01) {
      double mid = low + (high - low) / 2.0;
      Xyz xyz = xyz_from_cam(hue, chroma, mid);
      uint32_t clipped = argb_from_xyz(xyz);
      double clipped_tone = lstar_from_argb(clipped);
      double tone_error = std::fabs(tone - clipped_tone);

      if (tone_error < 0.2 && in_gamut(xyz)) {
         Cam back = cam_from_xyz(xyz_from_argb(clipped));
         double hue_error = std::fabs(sanitize_degrees(back.hue - hue + 180.0) - 180.0);
         double chroma_error = std::fabs(back.chroma - chroma);
         double distance = tone_error + chroma_error * 0.1 + hue_error * 0.05;

         if (distance < best_distance && chroma_error < 1.0) {
            best_distance = distance;
            *result = clipped;
            found = true;
         }
      }

      if (clipped_tone < tone) {
         low = mid;
      } else {
         high = mid;
      }
   }

   return found;
}

struct Palette {
   double hue;
   double chroma;

   uint32_t tone(double value) const {
      return ps_hct_to_argb(hue, chroma, value);
   }
};

}  // namespace

PSHct ps_hct_from_argb(uint32_t argb) {
   Xyz xyz = xyz_from_argb(argb);
   Cam cam = cam_from_xyz(xyz);

   return {cam.hue, cam.chroma, lstar_from_y(xyz.y)};
}

uint32_t ps_hct_to_argb(double hue, double chroma, double tone) {
   tone = std::clamp(tone, 0.0, 100.0);

   if (chroma < 0.0001 || tone < 0.0001 || tone > 99.9999) {
      return argb_from_lstar(tone);
   }

   hue = sanitize_degrees(hue);

   // The largest chroma that fits is the one asked for, or the highest below it that does.
   double low = 0.0;
   double high = chroma;
   double mid = chroma;
   uint32_t answer = 0;
   bool has_answer = false;

   while (high - low >= 0.4) {
      uint32_t candidate = 0;
      bool fits = find_by_j(hue, mid, tone, &candidate);

      if (fits) {
         answer = candidate;
         has_answer = true;
         low = mid;
      } else {
         high = mid;
      }

      mid = low + (high - low) / 2.0;
   }

   return has_answer ? answer : argb_from_lstar(tone);
}

uint32_t ps_material_blend(uint32_t under, uint32_t over, float amount) {
   auto channel = [&](int shift) {
      double from = static_cast<double>((under >> shift) & 0xFF);
      double to = static_cast<double>((over >> shift) & 0xFF);

      return static_cast<uint32_t>(std::clamp(std::round(from + (to - from) * amount), 0.0, 255.0));
   };

   return 0xFF000000u | (channel(16) << 16) | (channel(8) << 8) | channel(0);
}

PSMaterialScheme ps_material_scheme(uint32_t seed_argb, bool dark) {
   PSHct seed = ps_hct_from_argb(seed_argb);
   Palette primary{seed.hue, std::max(48.0, seed.chroma)};
   Palette secondary{seed.hue, 16.0};
   Palette tertiary{sanitize_degrees(seed.hue + 60.0), 24.0};
   Palette neutral{seed.hue, 6.0};
   Palette neutral_variant{seed.hue, 8.0};
   Palette error{25.0, 84.0};
   PSMaterialScheme scheme{};

   if (dark) {
      scheme.primary = primary.tone(80);
      scheme.on_primary = primary.tone(20);
      scheme.primary_container = primary.tone(30);
      scheme.on_primary_container = primary.tone(90);
      scheme.secondary = secondary.tone(80);
      scheme.on_secondary = secondary.tone(20);
      scheme.secondary_container = secondary.tone(30);
      scheme.on_secondary_container = secondary.tone(90);
      scheme.tertiary = tertiary.tone(80);
      scheme.on_tertiary = tertiary.tone(20);
      scheme.tertiary_container = tertiary.tone(30);
      scheme.on_tertiary_container = tertiary.tone(90);
      scheme.error = error.tone(80);
      scheme.on_error = error.tone(20);
      scheme.error_container = error.tone(30);
      scheme.on_error_container = error.tone(90);
      scheme.background = neutral.tone(6);
      scheme.on_background = neutral.tone(90);
      scheme.surface = neutral.tone(6);
      scheme.on_surface = neutral.tone(90);
      scheme.surface_variant = neutral_variant.tone(30);
      scheme.on_surface_variant = neutral_variant.tone(80);
      scheme.outline = neutral_variant.tone(60);
      scheme.outline_variant = neutral_variant.tone(30);
      scheme.surface_dim = neutral.tone(6);
      scheme.surface_bright = neutral.tone(24);
      scheme.surface_container_lowest = neutral.tone(4);
      scheme.surface_container_low = neutral.tone(10);
      scheme.surface_container = neutral.tone(12);
      scheme.surface_container_high = neutral.tone(17);
      scheme.surface_container_highest = neutral.tone(22);
      scheme.inverse_surface = neutral.tone(90);
      scheme.inverse_on_surface = neutral.tone(20);
      scheme.inverse_primary = primary.tone(40);
   } else {
      scheme.primary = primary.tone(40);
      scheme.on_primary = primary.tone(100);
      scheme.primary_container = primary.tone(90);
      scheme.on_primary_container = primary.tone(10);
      scheme.secondary = secondary.tone(40);
      scheme.on_secondary = secondary.tone(100);
      scheme.secondary_container = secondary.tone(90);
      scheme.on_secondary_container = secondary.tone(10);
      scheme.tertiary = tertiary.tone(40);
      scheme.on_tertiary = tertiary.tone(100);
      scheme.tertiary_container = tertiary.tone(90);
      scheme.on_tertiary_container = tertiary.tone(10);
      scheme.error = error.tone(40);
      scheme.on_error = error.tone(100);
      scheme.error_container = error.tone(90);
      scheme.on_error_container = error.tone(10);
      scheme.background = neutral.tone(98);
      scheme.on_background = neutral.tone(10);
      scheme.surface = neutral.tone(98);
      scheme.on_surface = neutral.tone(10);
      scheme.surface_variant = neutral_variant.tone(90);
      scheme.on_surface_variant = neutral_variant.tone(30);
      scheme.outline = neutral_variant.tone(50);
      scheme.outline_variant = neutral_variant.tone(80);
      scheme.surface_dim = neutral.tone(87);
      scheme.surface_bright = neutral.tone(98);
      scheme.surface_container_lowest = neutral.tone(100);
      scheme.surface_container_low = neutral.tone(96);
      scheme.surface_container = neutral.tone(94);
      scheme.surface_container_high = neutral.tone(92);
      scheme.surface_container_highest = neutral.tone(90);
      scheme.inverse_surface = neutral.tone(20);
      scheme.inverse_on_surface = neutral.tone(95);
      scheme.inverse_primary = primary.tone(80);
   }

   scheme.scrim = 0xFF000000u;
   scheme.shadow = 0xFF000000u;

   return scheme;
}
