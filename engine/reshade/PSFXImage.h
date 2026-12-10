#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

#include "effect_module.hpp"

// Pixel data for a texture an effect names with a "source" annotation, in the
// texture's own format, decoded the way ReShade's load_textures does: images
// through stb_image (DDS included), .cube files as floating-point 1D or 3D
// lookup tables. Only r8, rg8, rgba8, r32f, rg32f and rgba32f accept uploads,
// as in ReShade.
struct PSFXImage {
   uint32_t width = 0;
   uint32_t height = 0;
   uint32_t depth = 0;
   uint32_t bytes_per_pixel = 0;
   std::vector<uint8_t> pixels;
};

bool ps_fx_load_image(const std::filesystem::path &path, reshadefx::texture_format format,
                      PSFXImage &image, std::string &error);
