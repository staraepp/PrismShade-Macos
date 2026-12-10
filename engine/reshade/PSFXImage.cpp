// Translated from ReShade runtime.cpp (load_textures):
// Copyright (C) 2014 Patrick Mours
// SPDX-License-Identifier: BSD-3-Clause

#include "PSFXImage.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <sstream>

#include <xlocale.h>

#include "stb_image.h"
#include "stb_image_dds.h"

namespace {

// Larger inputs are refused before decoding: a texture file is effect data
// and must not be able to exhaust the host's memory.
constexpr uintmax_t kMaxImageFileBytes = 512u * 1024u * 1024u;
constexpr uint64_t kMaxDecodedTexels = 64u * 1024u * 1024u;

locale_t c_locale() {
   static locale_t locale = newlocale(LC_ALL_MASK, "C", nullptr);

   return locale;
}

std::string trim(const std::string &text) {
   size_t first = text.find_first_not_of(" \t\r\n");

   if (first == std::string::npos) {
      return std::string();
   }

   return text.substr(first, text.find_last_not_of(" \t\r\n") - first + 1);
}

bool starts_with(const std::string &text, const char *prefix) {
   return text.compare(0, std::strlen(prefix), prefix) == 0;
}

// stb_image_dds skips the mipmaps after each image by shifting the image size
// by the level, and by the level plus two for compressed images, so a header
// claiming more than 30 levels shifts a 32-bit value by 32 or more, which is
// undefined. No texture has that many levels; such a header is malformed.
constexpr uint32_t kMaxDdsMipLevels = 30;
constexpr size_t kDdsHeightOffset = 12;
constexpr size_t kDdsWidthOffset = 16;
constexpr size_t kDdsDepthOffset = 24;
constexpr size_t kDdsMipCountOffset = 28;
constexpr size_t kDdsCapsOffset = 108;
constexpr size_t kDdsCaps2Offset = 112;
constexpr uint32_t kDdsCapsMipmap = 0x400000;
constexpr uint32_t kDdsCaps2Cubemap = 0x200;

uint32_t read_little_endian(const std::string &data, size_t offset) {
   uint32_t value = 0;

   for (size_t byte = 0; byte < 4; byte++) {
      value |= static_cast<uint32_t>(static_cast<uint8_t>(data[offset + byte])) << (8 * byte);
   }

   return value;
}

bool dds_mip_count_is_malformed(const std::string &data) {
   if (data.size() < kDdsCapsOffset + 4) {
      return false;
   }

   bool skips_mipmaps = (read_little_endian(data, kDdsCapsOffset) & kDdsCapsMipmap) != 0;

   return skips_mipmaps && read_little_endian(data, kDdsMipCountOffset) > kMaxDdsMipLevels;
}

// stb_image_dds allocates the decoded image from the header's dimensions
// before it reads a texel, so a header alone could ask for gigabytes. This
// counts what it would allocate, cube faces and volume slices included.
uint64_t dds_declared_texels(const std::string &data) {
   if (data.size() < kDdsCaps2Offset + 4) {
      return 0;
   }

   uint64_t width = read_little_endian(data, kDdsWidthOffset);
   uint64_t height = read_little_endian(data, kDdsHeightOffset);
   uint64_t depth = std::max<uint64_t>(read_little_endian(data, kDdsDepthOffset), 1);
   bool is_cube = (read_little_endian(data, kDdsCaps2Offset) & kDdsCaps2Cubemap) != 0 && width == height;

   return width * height * depth * (is_cube ? 6u : 1u);
}

bool is_float_format(reshadefx::texture_format format) {
   return format == reshadefx::texture_format::r32f || format == reshadefx::texture_format::rg32f
      || format == reshadefx::texture_format::rgba32f;
}

// A .cube lookup table becomes RGBA32F texels scaled into its domain.
bool load_cube(const std::string &text, PSFXImage &image, std::vector<float> &texels,
               std::string &error) {
   std::istringstream stream(text);
   std::string line;
   float domain_min[3] = {0.0f, 0.0f, 0.0f};
   float domain_max[3] = {1.0f, 1.0f, 1.0f};
   uint64_t texel_count = 0;
   bool reading_table = false;

   while (std::getline(stream, line)) {
      line = trim(line);

      if (line.empty() || line[0] == '#') {
         continue;
      }

      const char *cursor = line.c_str();
      char *end = nullptr;

      if (!reading_table) {
         if (starts_with(line, "TITLE")) {
            continue;
         }

         if (starts_with(line, "DOMAIN_MIN") || starts_with(line, "DOMAIN_MAX")) {
            float *target = starts_with(line, "DOMAIN_MIN") ? domain_min : domain_max;

            cursor += 10;

            for (int channel = 0; channel < 3; channel++) {
               target[channel] = static_cast<float>(strtod_l(cursor, &end, c_locale()));
               cursor = end;
            }

            continue;
         }

         bool is_1d = starts_with(line, "LUT_1D_SIZE");
         bool is_3d = starts_with(line, "LUT_3D_SIZE");

         if (is_1d || is_3d) {
            if (texel_count != 0) {
               break;
            }

            long size = strtol_l(cursor + 11, nullptr, 10, c_locale());

            if (size < 1 || size > (is_3d ? 256 : 65536)) {
               error = "LUT size is out of range";

               return false;
            }

            image.width = static_cast<uint32_t>(size);
            image.height = is_3d ? static_cast<uint32_t>(size) : 1u;
            image.depth = is_3d ? static_cast<uint32_t>(size) : 1u;
            texel_count = static_cast<uint64_t>(image.width) * image.height * image.depth;
            texels.reserve(static_cast<size_t>(texel_count * 4));
            continue;
         }

         reading_table = true;
      }

      if (texel_count == 0 || texels.size() / 4 >= texel_count) {
         break;
      }

      for (int channel = 0; channel < 3; channel++) {
         double value = strtod_l(cursor, &end, c_locale());

         cursor = end;
         texels.push_back(static_cast<float>(value) * (domain_max[channel] - domain_min[channel])
                          + domain_min[channel]);
      }

      texels.push_back(1.0f);
   }

   if (texel_count == 0) {
      error = "file has no LUT_1D_SIZE or LUT_3D_SIZE";

      return false;
   }

   // ReShade uploads whatever the table held; missing entries read as zero.
   texels.resize(static_cast<size_t>(texel_count * 4), 0.0f);

   return true;
}

// Collapses decoded RGBA to the texture format's channel count.
void collapse(const uint8_t *rgba, uint64_t texels, size_t channels, size_t channel_bytes,
              std::vector<uint8_t> &out) {
   out.resize(static_cast<size_t>(texels) * channels * channel_bytes);

   for (uint64_t texel = 0; texel < texels; texel++) {
      std::memcpy(out.data() + texel * channels * channel_bytes, rgba + texel * 4 * channel_bytes,
                  channels * channel_bytes);
   }
}

}  // namespace

bool ps_fx_load_image(const std::filesystem::path &path, reshadefx::texture_format format,
                      PSFXImage &image, std::string &error) {
   std::error_code file_error;
   uintmax_t file_size = std::filesystem::file_size(path, file_error);

   if (file_error) {
      error = "cannot read '" + path.u8string() + "'";

      return false;
   }

   if (file_size > kMaxImageFileBytes) {
      error = "'" + path.u8string() + "' is larger than 512 MiB";

      return false;
   }

   std::ifstream stream(path, std::ios::binary);
   std::string data((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());

   if (!stream.good() && !stream.eof()) {
      error = "cannot read '" + path.u8string() + "'";

      return false;
   }

   const bool float_format = is_float_format(format);
   std::vector<uint8_t> rgba;
   std::vector<float> cube_texels;
   uint64_t texels = 0;

   if (path.extension() == ".cube") {
      if (!float_format) {
         error = "'" + path.filename().u8string()
            + "' is a Cube LUT file, which can only be loaded into textures with a floating-point format";

         return false;
      }

      if (!load_cube(data, image, cube_texels, error)) {
         error = "'" + path.filename().u8string() + "': " + error;

         return false;
      }

      texels = static_cast<uint64_t>(image.width) * image.height * image.depth;
      rgba.resize(cube_texels.size() * sizeof(float));
      std::memcpy(rgba.data(), cube_texels.data(), rgba.size());
   } else {
      const stbi_uc *bytes = reinterpret_cast<const stbi_uc *>(data.data());
      const int length = static_cast<int>(data.size());
      int width = 0;
      int height = 1;
      int depth = 1;
      int channels = 0;
      void *decoded = nullptr;

      if (data.size() > static_cast<size_t>(INT32_MAX)) {
         error = "'" + path.filename().u8string() + "' is too large to decode";

         return false;
      }

      int probe_width = 0;
      int probe_height = 0;
      int probe_channels = 0;
      bool probed = stbi_info_from_memory(bytes, length, &probe_width, &probe_height, &probe_channels) != 0;
      bool oversized = probed
         && static_cast<uint64_t>(probe_width) * static_cast<uint64_t>(probe_height) > kMaxDecodedTexels;

      if (oversized) {
         error = "'" + path.filename().u8string() + "' has more texels than a texture may hold";

         return false;
      }

      if (float_format) {
         decoded = stbi_loadf_from_memory(bytes, length, &width, &height, &channels, STBI_rgb_alpha);
      } else if (stbi_dds_test_memory(bytes, length)) {
         if (dds_mip_count_is_malformed(data)) {
            error = "'" + path.filename().u8string() + "' declares more mipmap levels than a texture can have";

            return false;
         }

         if (dds_declared_texels(data) > kMaxDecodedTexels) {
            error = "'" + path.filename().u8string() + "' has more texels than a texture may hold";

            return false;
         }

         decoded = stbi_dds_load_from_memory(bytes, length, &width, &height, &depth, &channels, STBI_rgb_alpha);
      } else {
         decoded = stbi_load_from_memory(bytes, length, &width, &height, &channels, STBI_rgb_alpha);
      }

      if (decoded == nullptr || width <= 0 || height <= 0 || depth <= 0) {
         const char *reason = stbi_failure_reason();

         stbi_image_free(decoded);
         error = "failed to load '" + path.filename().u8string() + "'"
            + (reason != nullptr ? std::string(": ") + reason : std::string());

         return false;
      }

      image.width = static_cast<uint32_t>(width);
      image.height = static_cast<uint32_t>(height);
      image.depth = static_cast<uint32_t>(depth);
      texels = static_cast<uint64_t>(image.width) * image.height * image.depth;

      if (texels > kMaxDecodedTexels) {
         stbi_image_free(decoded);
         error = "'" + path.filename().u8string() + "' has more texels than a texture may hold";

         return false;
      }

      size_t channel_bytes = float_format ? sizeof(float) : 1u;
      rgba.assign(static_cast<const uint8_t *>(decoded),
                  static_cast<const uint8_t *>(decoded) + texels * 4 * channel_bytes);
      stbi_image_free(decoded);
   }

   switch (format) {
      case reshadefx::texture_format::r8:
         collapse(rgba.data(), texels, 1, 1, image.pixels);
         image.bytes_per_pixel = 1;
         break;
      case reshadefx::texture_format::rg8:
         collapse(rgba.data(), texels, 2, 1, image.pixels);
         image.bytes_per_pixel = 2;
         break;
      case reshadefx::texture_format::rgba8:
         image.pixels = std::move(rgba);
         image.bytes_per_pixel = 4;
         break;
      case reshadefx::texture_format::r32f:
         collapse(rgba.data(), texels, 1, 4, image.pixels);
         image.bytes_per_pixel = 4;
         break;
      case reshadefx::texture_format::rg32f:
         collapse(rgba.data(), texels, 2, 4, image.pixels);
         image.bytes_per_pixel = 8;
         break;
      case reshadefx::texture_format::rgba32f:
         image.pixels = std::move(rgba);
         image.bytes_per_pixel = 16;
         break;
      default:
         error = "texture upload is not supported for format "
            + std::to_string(static_cast<int>(format));

         return false;
   }

   return true;
}
