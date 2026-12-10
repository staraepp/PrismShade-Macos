#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "PSConfigValue.h"
#include "PSColorMath.h"
#include "PSGeometryMath.h"
#include "PSGradeResolver.h"
#include "PSEngine.h"
#include "PSParamConvert.h"
#include "PSParamTable.h"
#include "PSParams.h"
#include "PSCleanScene.h"
#include "PSProbeTexel.h"
#include "PSSceneSignature.h"
#include "PSInputCapture.h"
#include "PSLut.h"
#include "PSLutCube.h"
#include "PSLutGrid.h"
#include "PSLutImage.h"
#include "PSSchedulerSignature.h"
#include "PSNeuralPolicy.h"

typedef struct {
   const char *name;
   int slot;
   int flags;
} PSParamTestRow;

#define PS_TEST_ROW(name, slot, flags) {name, slot, flags},

static const PSParamTestRow kRows[] = {PS_PARAM_TABLE(PS_TEST_ROW)};

static int g_failures = 0;

static uint64_t hash_bytes(const void *data, size_t size) {
   const uint8_t *bytes = static_cast<const uint8_t *>(data);
   uint64_t hash = 1469598103934665603ULL;

   for (size_t index = 0; index < size; index += 1) {
      hash ^= bytes[index];
      hash *= 1099511628211ULL;
   }

   return hash;
}

static void expect(bool condition, const char *message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message);
   g_failures++;
}

static void test_parameter_contract(void) {
   constexpr int kExpectedSlots = 504;
   constexpr size_t kExpectedBytes = 2016;

   expect((int)(sizeof(kRows) / sizeof(kRows[0])) == kExpectedSlots,
          "parameter table count changed");
   expect(sizeof(PSParams) == kExpectedBytes, "parameter ABI size changed");

   bool seen[kExpectedSlots] = {false};

   for (const PSParamTestRow &row : kRows) {
      bool slot_is_valid = row.slot >= 0 && row.slot < kExpectedSlots;
      expect(slot_is_valid, "parameter slot is out of range");

      if (!slot_is_valid) {
         continue;
      }

      expect(!seen[row.slot], "parameter slot appears more than once");
      expect(row.name != nullptr && row.name[0] != '\0', "parameter name is empty");

      seen[row.slot] = true;
   }

   PSParams defaults;
   ps_params_defaults(&defaults);

   constexpr uint64_t kExpectedDefaultsHash = 15829549004481283454ULL;
   uint64_t defaults_hash = hash_bytes(&defaults, sizeof(defaults));

   if (defaults_hash != kExpectedDefaultsHash) {
      std::fprintf(stderr, "defaults hash: %llu\n", defaults_hash);
   }

   expect(defaults_hash == kExpectedDefaultsHash, "parameter defaults changed");
   expect(PS_PARAM_SLOT(neuralEnabled) == 488, "neural parameters only append to the prior ABI");
   expect(defaults.neuralEnabled == 0.0f && defaults.neuralStrength == 0.35f
          && defaults.neuralRenderScale == 0.5f && defaults.neuralStrictRange == 1.0f,
          "neural lighting defaults are opt-in and range-gated");

   const float *values = reinterpret_cast<const float *>(&defaults);

   for (int slot = 0; slot < kExpectedSlots; slot++) {
      expect(seen[slot], "parameter slot has no registry row");
      expect(std::isfinite(values[slot]), "parameter default is not finite");
   }

   ps_params_set_defaults();

   int indices[] = {PS_PARAM_SLOT(exposure), PS_PARAM_SLOT(contrast)};
   float valid_values[] = {1.0f, 1.25f};

   expect(ps_engine_set_params(indices, valid_values, 2) == 1,
          "valid parameter transaction failed");
   expect(ps_engine_get_param(indices[0]) == valid_values[0],
          "parameter transaction did not publish exposure");
   expect(ps_engine_get_param(indices[1]) == valid_values[1],
          "parameter transaction did not publish contrast");

   float invalid_values[] = {2.0f, NAN};

   expect(ps_engine_set_params(indices, invalid_values, 2) == 0,
          "non-finite parameter transaction succeeded");
   expect(ps_engine_get_param(indices[0]) == valid_values[0],
          "failed parameter transaction was partially applied");
}

static void test_scene_signature(void) {
   PSSceneSignature valid = {};
   valid.has_depth = true;
   valid.has_gradeable_target = true;
   valid.has_scene_format = true;
   valid.color_width = 1280;
   valid.color_height = 720;
   valid.drawable_width = 2560;
   valid.drawable_height = 1440;

   expect(ps_scene_signature_matches(valid), "valid scene signature was rejected");

   PSSceneSignature missing_depth = valid;
   missing_depth.has_depth = false;
   expect(!ps_scene_signature_matches(missing_depth), "depthless pass was accepted");

   PSSceneSignature wrong_format = valid;
   wrong_format.has_scene_format = false;
   expect(!ps_scene_signature_matches(wrong_format), "non-scene format was accepted");

   PSSceneSignature too_small = valid;
   too_small.color_width = 128;
   too_small.color_height = 128;
   expect(!ps_scene_signature_matches(too_small), "small pass was accepted");

   expect(ps_scene_signature_area_floor(0, 0) == 250000,
          "unknown drawable should use the established floor");
   expect(ps_scene_signature_area_floor(640, 480) == 65536,
          "small drawable floor should clamp to the minimum");
}

// The grade and deband probes copy one texel, or a row, of the scene into a
// buffer sized from its format; RGBA16Float takes 8 bytes, which a 4-byte copy
// does not hold.
// The copy taken before a grade stands in for the scene on every later grade of the same
// render of the same scene texture, and only on those.
static void test_clean_scene(void) {
   int first_scene = 0;
   int second_scene = 0;
   PSCleanScene clean;

   expect(!ps_clean_scene_holds(clean, &first_scene, 7), "nothing is held before the first grade");

   ps_clean_scene_record(clean, &first_scene, 7);
   expect(ps_clean_scene_holds(clean, &first_scene, 7), "the render just copied is held");
   expect(!ps_clean_scene_holds(clean, &first_scene, 8), "a newer render of the scene is not held");
   expect(!ps_clean_scene_holds(clean, &second_scene, 7), "another scene texture is not held");

   ps_clean_scene_record(clean, &first_scene, 0);
   expect(!ps_clean_scene_holds(clean, &first_scene, 0), "a render that is not known is never held");

   ps_clean_scene_record(clean, &first_scene, 7);
   ps_clean_scene_forget(clean);
   expect(!ps_clean_scene_holds(clean, &first_scene, 7), "nothing is held once the copy is forgotten");
}

static void test_probe_texels(void) {
   expect(ps_probe_texel_bytes(MTLPixelFormatRGB10A2Unorm) == 4, "RGB10A2 texels take 4 bytes");
   expect(ps_probe_texel_bytes(MTLPixelFormatBGRA8Unorm) == 4, "BGRA8 texels take 4 bytes");
   expect(ps_probe_texel_bytes(MTLPixelFormatRGBA16Float) == 8, "RGBA16Float texels take 8 bytes");
   expect(ps_probe_texel_bytes(MTLPixelFormatRGBA32Float) == 0, "formats the probes don't decode are skipped");

   const uint8_t ten_bit[4] = {0x55, 0x01, 0x00, 0xC0};
   const uint8_t eight_bit_bgra[4] = {0x00, 0x00, 0xFF, 0xFF};
   const uint8_t half_floats[8] = {0x00, 0x38, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x3C};

   expect(ps_probe_red_level(MTLPixelFormatRGB10A2Unorm, ten_bit) == 341.0, "a 10-bit red code reads as itself");
   expect(ps_probe_red_level(MTLPixelFormatBGRA8Unorm, eight_bit_bgra) == 1023.0, "BGRA8 red is its third byte");
   expect(ps_probe_red_level(MTLPixelFormatRGBA16Float, half_floats) == 511.5, "a half float 0.5 reads as 511.5 levels");

   char hex[40] = {};
   ps_probe_texel_hex(half_floats, 8, hex, sizeof(hex));
   expect(std::strcmp(hex, "3c0000003c003800") == 0, "an 8-byte texel prints all 16 hex digits");

   char short_text[5] = {};
   ps_probe_texel_hex(half_floats, 8, short_text, sizeof(short_text));
   expect(std::strcmp(short_text, "3c00") == 0, "hex stops at the end of a short buffer");
}

static void test_config_values(void) {
   float value = 0.0f;

   expect(ps_config_parse_float("1.25", &value) && value == 1.25f,
          "ordinary config float was rejected");
   expect(ps_config_parse_float("-2.5  ", &value) && value == -2.5f,
          "trailing whitespace was rejected");
   expect(!ps_config_parse_float("1.0junk", &value),
          "trailing config garbage was accepted");
   expect(!ps_config_parse_float("1e300", &value),
          "float overflow was accepted");
   expect(!ps_config_parse_float("nan", &value),
          "non-finite config value was accepted");

   char name[32];
   size_t length = ps_config_sanitize_name("   Soft / Look  ", name, sizeof(name));

   expect(length == std::strlen("Soft  Look"), "sanitized config length is wrong");
   expect(std::strcmp(name, "Soft  Look") == 0, "config name sanitization is wrong");

   // The overlay saves, selects and reports a typed name as the file is named,
   // so a name of only dropped characters is refused rather than saved as "".
   expect(ps_config_sanitize_name("Night: v2", name, sizeof(name)) == std::strlen("Night v2") &&
             std::strcmp(name, "Night v2") == 0,
          "a colon in a config name was kept");
   expect(ps_config_sanitize_name("///", name, sizeof(name)) == 0 && name[0] == '\0',
          "a config name of only separators was not refused");
}

// Mode and count parameters become ints in the coordinator and the panels, and
// a config or Ctrl+click value can sit far outside the int range.
static void test_param_int(void) {
   expect(ps_param_int(3.0f) == 3, "in-range mode value changed");
   expect(ps_param_int(2.5f + 0.5f) == 3, "rounded mode value changed");
   expect(ps_param_int(-1.75f) == -1, "negative value no longer truncates toward zero");
   expect(ps_param_int(1.0e18f) == INT_MAX, "huge value did not saturate");
   expect(ps_param_int(-3.0e38f) == INT_MIN, "huge negative value did not saturate");
   expect(ps_param_int(2147483648.0f) == INT_MAX, "first value past INT_MAX did not saturate");
   expect(ps_param_int(NAN) == 0, "NaN did not read as zero");
}

static void test_input_capture_snapshot(void) {
   ps_input_capture_publish(true, false, false);
   expect(ps_input_capture_wants_mouse(), "mouse capture snapshot was not published");
   expect(!ps_input_capture_wants_keyboard(), "keyboard capture snapshot changed unexpectedly");
   expect(!ps_input_capture_wants_text(), "text capture snapshot changed unexpectedly");

   ps_input_capture_publish(false, true, true);
   expect(!ps_input_capture_wants_mouse(), "mouse capture snapshot did not clear");
   expect(ps_input_capture_wants_keyboard(), "keyboard capture snapshot was not published");
   expect(ps_input_capture_wants_text(), "text capture snapshot was not published");
}

static void test_color_math(void) {
   PSColorMatrix3 neutral = ps_color_white_balance_matrix(6500.0f, 0.0f, 1.0f);
   PSColorMatrix3 identity = ps_color_matrix_identity();

   for (int index = 0; index < 9; index++) {
      float difference = std::fabs(neutral.values[index] - identity.values[index]);
      expect(difference < 0.02f, "neutral white balance drifted from identity");
   }

   PSColorMatrix3 disabled = ps_color_white_balance_matrix(3200.0f, 0.01f, 0.0f);

   for (int index = 0; index < 9; index++) {
      expect(disabled.values[index] == identity.values[index],
             "zero-strength white balance was not identity");
   }
}

static void test_grade_resolver(void) {
   PSParams params;
   ps_params_defaults(&params);
   ps_grade_resolve(&params);

   expect(params.cgFlags == 0.0f, "neutral grade enabled a processing stage");

   float expected_rows[12] = {
      1.0f, 0.0f, 0.0f, 0.0f,
      0.0f, 1.0f, 0.0f, 0.0f,
      0.0f, 0.0f, 1.0f, 0.0f,
   };
   const float *resolved_rows = params.cgMatrixRow0;

   for (int index = 0; index < 12; index += 1) {
      expect(resolved_rows[index] == expected_rows[index],
             "neutral grade matrix was not identity");
   }

   params.cgEnabled = 1.0f;
   params.cgContrast = 1.2f;
   params.cgLevelsGamma = 1.1f;
   params.cgVibrance = 0.2f;
   ps_grade_resolve(&params);

   unsigned int flags = static_cast<unsigned int>(params.cgFlags);
   expect((flags & PS_GRADE_FLAG_CURVE) != 0, "contrast did not enable the curve stage");
   expect((flags & PS_GRADE_FLAG_LEVELS) != 0, "gamma did not enable the levels stage");
   expect((flags & PS_GRADE_FLAG_SATURATION) != 0,
          "vibrance did not enable the saturation stage");

   params.cgEnabled = 0.0f;
   ps_grade_resolve(&params);
   expect(params.cgFlags == 0.0f, "disabled grade retained processing flags");
}

static void fixture_path(const char *name, char *output, size_t capacity) {
   std::snprintf(output, capacity, "%s/lut/%s", PS_TEST_FIXTURE_DIRECTORY, name);
}

static float *parse_lut_fixture(const char *name, int *size, int *format, char *error) {
   char path[1024];
   fixture_path(name, path, sizeof(path));

   return ps_lut_cube_parse(path, size, format, error, 256);
}

static void expect_color_near(const float *actual, const float *expected, const char *message) {
   for (int channel = 0; channel < 3; channel += 1) {
      float difference = std::fabs(actual[channel] - expected[channel]);
      expect(difference < 1e-5f, message);
   }
}

static void test_lut_parser(void) {
   int size = 0;
   int format = PS_LUT_FORMAT_NONE;
   char error[256] = "";

   float *identity = parse_lut_fixture("identity-3d.cube", &size, &format, error);
   expect(identity != nullptr, "identity 3D LUT did not parse");
   expect(size == 64, "coarse 3D LUT was not normalized to 64 samples");
   expect(format == PS_LUT_FORMAT_CUBE_3D, "3D LUT format was not reported");

   if (identity != nullptr) {
      float input[3] = {0.25f, 0.5f, 0.75f};
      float output[3] = {};
      ps_lut_grid_sample_trilinear(identity, size, input, output);
      expect_color_near(output, input, "identity LUT changed its input");
   }

   std::free(identity);

   float *domain = parse_lut_fixture("domain-3d.cube", &size, &format, error);
   expect(domain != nullptr, "domain-remapped 3D LUT did not parse");

   if (domain != nullptr) {
      float input[3] = {0.0f, 0.5f, 1.0f};
      float expected[3] = {0.0f, 0.5f, 1.0f};
      float output[3] = {};
      ps_lut_grid_sample_trilinear(domain, size, input, output);
      expect_color_near(output, expected, "LUT domain remapping changed");
   }

   std::free(domain);

   float *curve = parse_lut_fixture("invert-1d.cube", &size, &format, error);
   expect(curve != nullptr, "1D LUT did not parse");
   expect(size == 33, "1D LUT bake resolution changed");
   expect(format == PS_LUT_FORMAT_CUBE_1D, "1D LUT format was not reported");

   if (curve != nullptr) {
      float input[3] = {0.25f, 0.5f, 0.75f};
      float expected[3] = {0.75f, 0.5f, 0.25f};
      float output[3] = {};
      ps_lut_grid_sample_trilinear(curve, size, input, output);
      expect_color_near(output, expected, "1D LUT bake changed");
   }

   std::free(curve);

   // An identity curve over red 0 to 0.5, green 0 to 1 and blue 0.25 to 1.
   float *domain_curve = parse_lut_fixture("domain-1d.cube", &size, &format, error);
   expect(domain_curve != nullptr, "domain-remapped 1D LUT did not parse");

   if (domain_curve != nullptr) {
      float low[3] = {0.25f, 0.25f, 0.25f};
      float high[3] = {0.75f, 0.75f, 0.75f};
      float expected_low[3] = {0.5f, 0.25f, 0.0f};
      float expected_high[3] = {1.0f, 0.75f, 2.0f / 3.0f};
      float output[3] = {};

      ps_lut_grid_sample_trilinear(domain_curve, size, low, output);
      expect_color_near(output, expected_low, "1D LUT domain was not applied");
      ps_lut_grid_sample_trilinear(domain_curve, size, high, output);
      expect_color_near(output, expected_high, "1D LUT domain was not applied or clamped");
   }

   std::free(domain_curve);

   static const char *invalid_fixtures[] = {
      "truncated.cube",
      "nonfinite.cube",
      "trailing-garbage.cube",
      "extra-sample.cube",
   };

   for (const char *fixture : invalid_fixtures) {
      error[0] = '\0';
      float *invalid = parse_lut_fixture(fixture, &size, &format, error);

      expect(invalid == nullptr, "invalid LUT fixture was accepted");
      expect(error[0] != '\0', "invalid LUT fixture did not report an error");
      std::free(invalid);
   }
}

static float grid_channel(const float *grid, int size, int r, int g, int b, int channel) {
   return grid[((static_cast<long>(b) * size + g) * size + r) * 3 + channel];
}

// Every texel holds its own position (red = x, green = y, blue = 7), so each
// grid entry shows which texel it was read from.
static std::vector<unsigned char> positional_image(size_t width, size_t height) {
   std::vector<unsigned char> pixels(width * height * 4, 0);

   for (size_t y = 0; y < height; y += 1) {
      for (size_t x = 0; x < width; x += 1) {
         unsigned char *texel = &pixels[(y * width + x) * 4];
         texel[0] = static_cast<unsigned char>(x);
         texel[1] = static_cast<unsigned char>(y);
         texel[2] = 7;
         texel[3] = 255;
      }
   }

   return pixels;
}

static bool reads_texel(const float *grid, int size, int r, int g, int b, int x, int y) {
   bool red = std::fabs(grid_channel(grid, size, r, g, b, 0) - static_cast<float>(x) / 255.0f) < 1e-6f;
   bool green = std::fabs(grid_channel(grid, size, r, g, b, 1) - static_cast<float>(y) / 255.0f) < 1e-6f;
   bool blue = std::fabs(grid_channel(grid, size, r, g, b, 2) - 7.0f / 255.0f) < 1e-6f;

   return red && green && blue;
}

static void test_lut_image_layouts(void) {
   struct LayoutCase {
      size_t width;
      size_t height;
      int size;
      int format;
   };

   static const LayoutCase layouts[] = {
      {256, 16, 16, PS_LUT_FORMAT_PNG_STRIP},
      {1024, 32, 32, PS_LUT_FORMAT_PNG_STRIP},
      {4096, 64, 64, PS_LUT_FORMAT_PNG_STRIP},
      {65536, 256, 256, PS_LUT_FORMAT_PNG_STRIP},
      {512, 512, 64, PS_LUT_FORMAT_PNG_GRID},
      {64, 64, 16, PS_LUT_FORMAT_PNG_GRID},
      {27, 27, 9, PS_LUT_FORMAT_PNG_GRID},
      {10, 3, 0, PS_LUT_FORMAT_NONE},
      {1, 1, 0, PS_LUT_FORMAT_NONE},
      {100, 100, 0, PS_LUT_FORMAT_NONE},
      {66049, 257, 0, PS_LUT_FORMAT_NONE},
      {4096, 4096, 256, PS_LUT_FORMAT_PNG_GRID},
      {4913, 4913, 0, PS_LUT_FORMAT_NONE},
   };

   for (const LayoutCase &expected : layouts) {
      PSLutImageLayout layout = {};
      int accepted = ps_lut_image_layout(expected.width, expected.height, &layout);
      bool matches = expected.format == PS_LUT_FORMAT_NONE
         ? accepted == 0
         : accepted == 1 && layout.size == expected.size && layout.format == expected.format;

      if (!matches) {
         std::fprintf(stderr, "LUT image %zux%zu: accepted=%d size=%d format=%d\n", expected.width,
                      expected.height, accepted, layout.size, layout.format);
      }

      expect(matches, "PNG LUT layout detection changed");
   }

   // ReShade's LUT.fx strip: blue picks the tile left to right, red runs
   // across it, green down it.
   PSLutImageLayout strip = {};
   std::vector<unsigned char> strip_pixels = positional_image(4, 2);
   expect(ps_lut_image_layout(4, 2, &strip) == 1, "2-grid strip was rejected");
   float *strip_grid = ps_lut_image_grid(strip_pixels.data(), 4, 2, 4 * 4, &strip);
   expect(strip_grid != nullptr, "2-grid strip did not load");

   if (strip_grid != nullptr) {
      expect(reads_texel(strip_grid, 2, 0, 0, 0, 0, 0), "strip grid (0,0,0) is not texel (0,0)");
      expect(reads_texel(strip_grid, 2, 1, 1, 0, 1, 1), "strip grid (1,1,0) is not texel (1,1)");
      expect(reads_texel(strip_grid, 2, 0, 0, 1, 2, 0), "strip grid (0,0,1) is not texel (2,0)");
      expect(reads_texel(strip_grid, 2, 1, 1, 1, 3, 1), "strip grid (1,1,1) is not texel (3,1)");
   }

   std::free(strip_grid);

   // A square atlas of 2 x 2 tiles of a 4-grid: blue picks the tile left to
   // right and then down, as in the common 512 x 512 lookup image.
   PSLutImageLayout atlas = {};
   std::vector<unsigned char> atlas_pixels = positional_image(8, 8);
   expect(ps_lut_image_layout(8, 8, &atlas) == 1, "2 x 2 atlas was rejected");
   float *atlas_grid = ps_lut_image_grid(atlas_pixels.data(), 8, 8, 8 * 4, &atlas);
   expect(atlas_grid != nullptr, "2 x 2 atlas did not load");

   if (atlas_grid != nullptr) {
      expect(reads_texel(atlas_grid, 4, 0, 0, 0, 0, 0), "atlas grid (0,0,0) is not texel (0,0)");
      expect(reads_texel(atlas_grid, 4, 0, 3, 1, 4, 3), "atlas grid (0,3,1) is not texel (4,3)");
      expect(reads_texel(atlas_grid, 4, 3, 0, 2, 3, 4), "atlas grid (3,0,2) is not texel (3,4)");
      expect(reads_texel(atlas_grid, 4, 1, 2, 3, 5, 6), "atlas grid (1,2,3) is not texel (5,6)");
   }

   std::free(atlas_grid);

   // An identity strip written as ReShade's LUT.fx reads it leaves colours
   // as they were, to within one 8-bit step.
   const int size = 16;
   std::vector<unsigned char> identity_pixels(static_cast<size_t>(size * size * size) * 4, 255);

   for (int b = 0; b < size; b += 1) {
      for (int g = 0; g < size; g += 1) {
         for (int r = 0; r < size; r += 1) {
            size_t x = static_cast<size_t>(b * size + r);
            size_t y = static_cast<size_t>(g);
            unsigned char *texel = &identity_pixels[(y * size * size + x) * 4];
            texel[0] = static_cast<unsigned char>(std::lround(r * 255.0 / (size - 1)));
            texel[1] = static_cast<unsigned char>(std::lround(g * 255.0 / (size - 1)));
            texel[2] = static_cast<unsigned char>(std::lround(b * 255.0 / (size - 1)));
         }
      }
   }

   PSLutImageLayout identity = {};
   expect(ps_lut_image_layout(size * size, size, &identity) == 1, "16-grid strip was rejected");
   float *identity_grid =
      ps_lut_image_grid(identity_pixels.data(), size * size, size, size * size * 4, &identity);

   if (identity_grid != nullptr) {
      float input[3] = {0.25f, 0.5f, 0.75f};
      float output[3] = {};
      ps_lut_grid_sample_trilinear(identity_grid, size, input, output);

      for (int channel = 0; channel < 3; channel += 1) {
         expect(std::fabs(output[channel] - input[channel]) <= 1.0f / 255.0f, "identity strip changed its input");
      }
   }

   std::free(identity_grid);
}

static void test_scheduler_cpu_gate(void) {
   expect(ps_scheduler_cpu_type_supported(0x0100000c),
          "scheduler patch refused an arm64 image");
   expect(!ps_scheduler_cpu_type_supported(0x01000007),
          "scheduler patch accepted an x86_64 image");
   expect(!ps_scheduler_cpu_type_supported(0),
          "scheduler patch accepted an unknown image");
   expect(std::strcmp(ps_scheduler_cpu_type_name(0x01000007), "x86_64") == 0,
          "x86_64 image was not named");
   expect(std::strcmp(ps_scheduler_cpu_type_name(0x0100000c), "arm64") == 0,
          "arm64 image was not named");
   expect(std::strcmp(ps_scheduler_cpu_type_name(0x12345), "unknown") == 0,
          "unknown image was not named");
}

static void test_scheduler_signatures(void) {
   uint32_t cap_signature[8] = {
      0x90000008, 0xb9400108, 0x52801e09, 0x7103c11f,
      kSchedulerCapInstruction, 0x5280078a, 0x7100011f, 0x1a890140,
   };
   uint32_t period_signature[6] = {
      0x52801e09, 0x7103c11f, kSchedulerPeriodClampInstruction,
      0x1e630100, 0x1e6e1001, 0x1e601820,
   };

   expect(ps_scheduler_cap_signature_matches(cap_signature),
          "scheduler cap signature was rejected");
   expect(ps_scheduler_period_signature_matches(period_signature),
          "scheduler period signature was rejected");

   cap_signature[4] ^= 1;
   period_signature[5] ^= 1;
   expect(!ps_scheduler_cap_signature_matches(cap_signature),
          "corrupt scheduler cap signature was accepted");
   expect(!ps_scheduler_period_signature_matches(period_signature),
          "corrupt scheduler period signature was accepted");
   cap_signature[4] ^= 1;
   period_signature[5] ^= 1;

   uint32_t text[24] = {};
   std::memcpy(&text[3], cap_signature, sizeof(cap_signature));
   std::memcpy(&text[15], period_signature, sizeof(period_signature));
   PSSchedulerSignatureMatches matches = ps_scheduler_find_signatures(text, 24);

   expect(matches.cap_count == 1 && matches.cap_index == 3,
          "scheduler cap scan did not return the unique match");
   expect(matches.period_count == 1 && matches.period_index == 15,
          "scheduler period scan did not return the unique match");
   expect(matches.cap_tail_count == 1, "scheduler tail count changed");

   uint32_t address_sequence[2] = {0x90000008, 0xb9400108 | (0x40u << 10)};
   uintptr_t expected_page = reinterpret_cast<uintptr_t>(address_sequence) & ~uintptr_t{0xfff};
   uintptr_t expected_address = expected_page + 0x100;
   expect(ps_scheduler_decode_target_address(address_sequence) == expected_address,
          "scheduler target address decoding changed");
}

// The capture only has a use if its counts are right, and a ray tracer sizes its
// acceleration structures from them, so the triangle count is pinned for every
// primitive type a draw can carry, and the snapshot schedule is pinned to a list that
// starts after the home screen has settled.
static void test_geometry_triangle_counts(void) {
   const int point = 0;
   const int line = 1;
   const int triangle_list = 3;
   const int triangle_strip = 4;

   expect(ps_geometry_triangle_count(triangle_list, 9) == 3, "a triangle list of nine indices is three triangles");
   expect(ps_geometry_triangle_count(triangle_list, 10) == 3, "a partial triangle at the end of a list is not counted");
   expect(ps_geometry_triangle_count(triangle_list, 2) == 0, "two indices make no triangle");
   expect(ps_geometry_triangle_count(triangle_strip, 5) == 3, "a strip of five vertices is three triangles");
   expect(ps_geometry_triangle_count(triangle_strip, 3) == 1, "a strip of three vertices is one triangle");
   expect(ps_geometry_triangle_count(triangle_strip, 2) == 0, "a strip of two vertices makes no triangle");
   expect(ps_geometry_triangle_count(point, 100) == 0, "points make no triangles");
   expect(ps_geometry_triangle_count(line, 100) == 0, "lines make no triangles");
}

static void test_geometry_snapshot_schedule(void) {
   size_t count = ps_geometry_snapshot_count();
   unsigned long long marked = 0;

   for (unsigned long long frame = 0; frame < 10000; frame += 1) {
      marked += ps_geometry_frame_is_snapshot(frame) ? 1 : 0;
   }

   expect(count >= 3, "the capture takes several snapshots over a session");
   expect(marked == count, "every scheduled snapshot frame is found and no other frame is");
   expect(!ps_geometry_frame_is_snapshot(0), "the first frame is not a snapshot, the scene is still loading");
   expect(ps_geometry_frame_is_snapshot(120), "the first snapshot comes after the home screen has settled");
}

static void test_neural_policy(void) {
   ps_neural::AdaptivePolicy policy;
   uint64_t serial = 1;
   for (int index = 0; index < 9; index++) {
      policy.observe(serial++, 20.0, true, true, true);
   }
   expect(policy.bucket() == 0, "neural slow observations did not lower resolution");
   for (int index = 0; index < 9; index++) {
      policy.observe(serial++, 20.0, true, true, true);
   }
   expect(policy.frequency() == 2, "neural slow observations did not reduce stationary frequency");
   for (uint64_t frame = 1; frame <= 242; frame++) {
      bool infer = policy.shouldInfer(true, frame, false, true);
      policy.observe(serial++, 4.0, infer, true, true);
   }
   expect(policy.frequency() == 1, "cadence-skipped neural frames erased recovery streaks");
   for (int index = 0; index < 8; index++) {
      policy.observe(serial++, 20.0, true, true, true);
   }
   policy.observe(serial++, 20.0, true, true, true, false);
   for (int index = 0; index < 8; index++) {
      policy.observe(serial++, 20.0, true, true, true);
   }
   expect(policy.frequency() == 1, "occluded neural samples did not reset adaptation");
   policy.observe(serial++, 20.0, true, true, true);
   expect(policy.frequency() == 2, "neural adaptation did not resume after an occluded sample");
}

int main(void) {
   test_parameter_contract();
   test_scene_signature();
   test_probe_texels();
   test_clean_scene();
   test_config_values();
   test_param_int();
   test_input_capture_snapshot();
   test_color_math();
   test_grade_resolver();
   test_lut_parser();
   test_lut_image_layouts();
   test_scheduler_cpu_gate();
   test_scheduler_signatures();
   test_geometry_triangle_counts();
   test_geometry_snapshot_schedule();
   test_neural_policy();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d contract test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade contract tests passed\n");

   return 0;
}
