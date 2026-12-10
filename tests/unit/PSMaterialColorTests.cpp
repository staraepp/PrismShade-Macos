#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>

#include "PSMaterialColor.h"

// The Material 3 colour maths against the baseline scheme Google's material-color-utilities makes for the
// seed #6750A4. The Material 3 token pages list the same scheme with a hand-picked error red (#B3261E) and
// neutrals one hue step off, so the error and light surface container values below are the library's.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

std::string hex(uint32_t argb) {
   char text[16];

   std::snprintf(text, sizeof(text), "#%06X", argb & 0xFFFFFFu);

   return text;
}

// Whether two colours are within `tolerance` in every channel. A step of one or two is rounding in
// the tone search, which Google's own implementation also does.
bool close(uint32_t actual, uint32_t expected, int tolerance) {
   for (int shift = 0; shift <= 16; shift += 8) {
      int difference = static_cast<int>((actual >> shift) & 0xFF) - static_cast<int>((expected >> shift) & 0xFF);

      if (std::abs(difference) > tolerance) {
         return false;
      }
   }

   return true;
}

void expect_colour(const char *name, uint32_t actual, uint32_t expected, int tolerance) {
   expect(close(actual, expected, tolerance), std::string(name) + " is " + hex(actual) + ", expected " + hex(expected));
}

void test_the_seed_has_the_hue_and_tone_google_lists() {
   PSHct seed = ps_hct_from_argb(kPSMaterialBaselineSeed);

   expect(seed.hue > 298.0 && seed.hue < 300.0, "the baseline seed's hue is about 299, got " + std::to_string(seed.hue));
   expect(seed.chroma > 47.0 && seed.chroma < 49.0, "its chroma is about 48, got " + std::to_string(seed.chroma));
   expect(seed.tone > 38.0 && seed.tone < 42.0, "its tone is about 40, got " + std::to_string(seed.tone));
}

void test_a_tone_comes_back_as_the_same_tone() {
   for (double tone : {10.0, 25.0, 40.0, 60.0, 80.0, 95.0}) {
      PSHct back = ps_hct_from_argb(ps_hct_to_argb(250.0, 30.0, tone));

      expect(back.tone > tone - 0.7 && back.tone < tone + 0.7, "tone " + std::to_string(tone) + " came back as " + std::to_string(back.tone));
   }
}

void test_grey_has_no_chroma() {
   uint32_t grey = ps_hct_to_argb(120.0, 0.0, 50.0);

   expect(((grey >> 16) & 0xFF) == ((grey >> 8) & 0xFF) && ((grey >> 8) & 0xFF) == (grey & 0xFF), "chroma 0 is grey: " + hex(grey));
   expect(ps_hct_to_argb(10.0, 40.0, 0.0) == 0xFF000000u, "tone 0 is black");
   expect(ps_hct_to_argb(10.0, 40.0, 100.0) == 0xFFFFFFFFu, "tone 100 is white");
}

void test_a_chroma_the_gamut_cannot_reach_is_lowered() {
   PSHct made = ps_hct_from_argb(ps_hct_to_argb(130.0, 120.0, 90.0));

   expect(made.chroma < 120.0, "a chroma of 120 at tone 90 does not fit sRGB");
   expect(made.tone > 89.0 && made.tone < 91.0, "the tone survives the lowering: " + std::to_string(made.tone));
}

void test_the_baseline_dark_scheme() {
   PSMaterialScheme dark = ps_material_scheme(kPSMaterialBaselineSeed, true);

   expect_colour("dark primary", dark.primary, 0xFFD0BCFFu, 2);
   expect_colour("dark on primary", dark.on_primary, 0xFF381E72u, 2);
   expect_colour("dark primary container", dark.primary_container, 0xFF4F378Bu, 2);
   expect_colour("dark on primary container", dark.on_primary_container, 0xFFEADDFFu, 2);
   expect_colour("dark secondary", dark.secondary, 0xFFCCC2DCu, 2);
   expect_colour("dark secondary container", dark.secondary_container, 0xFF4A4458u, 2);
   expect_colour("dark on secondary container", dark.on_secondary_container, 0xFFE8DEF8u, 2);
   expect_colour("dark tertiary", dark.tertiary, 0xFFEFB8C8u, 2);
   expect_colour("dark tertiary container", dark.tertiary_container, 0xFF633B48u, 2);
   expect_colour("dark error", dark.error, 0xFFFFB4ABu, 2);
   expect_colour("dark error container", dark.error_container, 0xFF93000Au, 2);
   expect_colour("dark surface", dark.surface, 0xFF141218u, 2);
   expect_colour("dark on surface", dark.on_surface, 0xFFE6E0E9u, 2);
   expect_colour("dark surface variant", dark.surface_variant, 0xFF49454Fu, 2);
   expect_colour("dark on surface variant", dark.on_surface_variant, 0xFFCAC4D0u, 2);
   expect_colour("dark outline", dark.outline, 0xFF938F99u, 2);
   expect_colour("dark outline variant", dark.outline_variant, 0xFF49454Fu, 2);
   expect_colour("dark surface container lowest", dark.surface_container_lowest, 0xFF0F0D13u, 2);
   expect_colour("dark surface container low", dark.surface_container_low, 0xFF1D1B20u, 2);
   expect_colour("dark surface container", dark.surface_container, 0xFF211F26u, 2);
   expect_colour("dark surface container high", dark.surface_container_high, 0xFF2B2930u, 2);
   expect_colour("dark surface container highest", dark.surface_container_highest, 0xFF36343Bu, 2);
   expect_colour("dark inverse primary", dark.inverse_primary, 0xFF6750A4u, 2);
}

void test_the_baseline_light_scheme() {
   PSMaterialScheme light = ps_material_scheme(kPSMaterialBaselineSeed, false);

   expect_colour("light primary", light.primary, 0xFF6750A4u, 2);
   expect_colour("light on primary", light.on_primary, 0xFFFFFFFFu, 0);
   expect_colour("light primary container", light.primary_container, 0xFFEADDFFu, 2);
   expect_colour("light on primary container", light.on_primary_container, 0xFF21005Du, 2);
   expect_colour("light secondary", light.secondary, 0xFF625B71u, 2);
   expect_colour("light secondary container", light.secondary_container, 0xFFE8DEF8u, 2);
   expect_colour("light tertiary", light.tertiary, 0xFF7D5260u, 2);
   expect_colour("light tertiary container", light.tertiary_container, 0xFFFFD8E4u, 2);
   expect_colour("light error", light.error, 0xFFBA1A1Au, 2);
   expect_colour("light surface", light.surface, 0xFFFEF7FFu, 2);
   expect_colour("light on surface", light.on_surface, 0xFF1D1B20u, 2);
   expect_colour("light on surface variant", light.on_surface_variant, 0xFF49454Fu, 2);
   expect_colour("light outline", light.outline, 0xFF79747Eu, 2);
   expect_colour("light outline variant", light.outline_variant, 0xFFCAC4D0u, 2);
   expect_colour("light surface container", light.surface_container, 0xFFF3EDF7u, 3);
   expect_colour("light surface container highest", light.surface_container_highest, 0xFFE6E0E9u, 2);
   expect_colour("light inverse primary", light.inverse_primary, 0xFFD0BCFFu, 2);
}

void test_another_seed_moves_the_whole_scheme() {
   PSMaterialScheme blue = ps_material_scheme(0xFF1A73E8u, true);
   PSMaterialScheme baseline = ps_material_scheme(kPSMaterialBaselineSeed, true);
   PSHct blue_primary = ps_hct_from_argb(blue.primary);
   PSHct seed = ps_hct_from_argb(0xFF1A73E8u);

   expect(blue.primary != baseline.primary, "a blue seed does not make the baseline primary");
   expect(std::abs(blue_primary.hue - seed.hue) < 6.0, "the primary keeps the seed's hue: " + std::to_string(blue_primary.hue));
   expect(blue.surface != baseline.surface, "the neutral surfaces take the seed's hue too");
}

void test_a_state_layer_blends_toward_the_content_colour() {
   uint32_t surface = 0xFF141218u;
   uint32_t content = 0xFFD0BCFFu;

   expect(ps_material_blend(surface, content, 0.0f) == surface, "no opacity leaves the surface");
   expect(ps_material_blend(surface, content, 1.0f) == content, "full opacity is the content colour");

   uint32_t hovered = ps_material_blend(surface, content, kPSStateHover);

   expect(((hovered >> 16) & 0xFF) > ((surface >> 16) & 0xFF), "hover lightens a dark surface toward a light content colour");
}

}  // namespace

int main() {
   test_the_seed_has_the_hue_and_tone_google_lists();
   test_a_tone_comes_back_as_the_same_tone();
   test_grey_has_no_chroma();
   test_a_chroma_the_gamut_cannot_reach_is_lowered();
   test_the_baseline_dark_scheme();
   test_the_baseline_light_scheme();
   test_another_seed_moves_the_whole_scheme();
   test_a_state_layer_blends_toward_the_content_colour();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d check(s) failed\n", g_failures);

      return 1;
   }

   std::printf("material colour checks passed\n");

   return 0;
}
