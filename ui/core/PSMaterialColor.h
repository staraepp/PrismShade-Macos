#pragma once

#include <cstdint>

// Material 3 colour: the HCT space (CAM16 hue and chroma with CIE L* as tone), the tonal palettes
// that come out of a seed colour, and the named roles of the Material 3 colour scheme. Colours are
// 0xAARRGGBB. This file has no ImGui in it, so the maths is tested on its own.

struct PSHct {
   double hue = 0.0;
   double chroma = 0.0;
   double tone = 0.0;
};

PSHct ps_hct_from_argb(uint32_t argb);

// The sRGB colour closest to a hue, chroma and tone that fits in the sRGB gamut. A chroma the gamut
// cannot reach at that tone is lowered until it fits.
uint32_t ps_hct_to_argb(double hue, double chroma, double tone);

// The Material 3 baseline seed, #6750A4.
constexpr uint32_t kPSMaterialBaselineSeed = 0xFF6750A4u;

// The colour roles of a Material 3 scheme (tonal spot variant).
struct PSMaterialScheme {
   uint32_t primary;
   uint32_t on_primary;
   uint32_t primary_container;
   uint32_t on_primary_container;
   uint32_t secondary;
   uint32_t on_secondary;
   uint32_t secondary_container;
   uint32_t on_secondary_container;
   uint32_t tertiary;
   uint32_t on_tertiary;
   uint32_t tertiary_container;
   uint32_t on_tertiary_container;
   uint32_t error;
   uint32_t on_error;
   uint32_t error_container;
   uint32_t on_error_container;
   uint32_t background;
   uint32_t on_background;
   uint32_t surface;
   uint32_t on_surface;
   uint32_t surface_variant;
   uint32_t on_surface_variant;
   uint32_t outline;
   uint32_t outline_variant;
   uint32_t surface_dim;
   uint32_t surface_bright;
   uint32_t surface_container_lowest;
   uint32_t surface_container_low;
   uint32_t surface_container;
   uint32_t surface_container_high;
   uint32_t surface_container_highest;
   uint32_t inverse_surface;
   uint32_t inverse_on_surface;
   uint32_t inverse_primary;
   uint32_t scrim;
   uint32_t shadow;
};

// The scheme a seed colour makes. The primary palette takes the seed's hue and at least 48 chroma,
// the secondary and tertiary palettes 16 and 24 chroma at the seed's hue and 60 degrees on, and the
// neutral palettes 6 and 8 chroma at the seed's hue.
PSMaterialScheme ps_material_scheme(uint32_t seed_argb, bool dark);

// Material 3 state layers draw the content colour over a surface at a fixed opacity.
constexpr float kPSStateHover = 0.08f;
constexpr float kPSStateFocus = 0.10f;
constexpr float kPSStatePressed = 0.10f;
constexpr float kPSStateDragged = 0.16f;

// Blends `over` onto `under` by `amount`, ignoring alpha, the way a state layer does.
uint32_t ps_material_blend(uint32_t under, uint32_t over, float amount);
