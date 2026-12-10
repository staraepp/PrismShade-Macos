#include "PSFXInputDumpFiles.h"

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <system_error>
#include <vector>

namespace fs = std::filesystem;

namespace {

constexpr size_t kMaxNameLength = 48;

bool write_whole(const fs::path &final_path, const void *bytes, size_t length) {
   fs::path partial = final_path;
   partial += ".partial";

   {
      std::ofstream stream(partial, std::ios::binary | std::ios::trunc);

      if (!stream) {
         return false;
      }

      stream.write(static_cast<const char *>(bytes), static_cast<std::streamsize>(length));

      if (!stream) {
         return false;
      }
   }

   std::error_code error;
   fs::rename(partial, final_path, error);

   return !error;
}

std::vector<uint8_t> bgra_to_rgba(const uint8_t *bgra, size_t pixel_count) {
   std::vector<uint8_t> rgba(pixel_count * 4);

   for (size_t pixel = 0; pixel < pixel_count; pixel++) {
      const uint8_t *from = bgra + pixel * 4;
      uint8_t *to = rgba.data() + pixel * 4;

      to[0] = from[2];
      to[1] = from[1];
      to[2] = from[0];
      to[3] = from[3];
   }

   return rgba;
}

}  // namespace

std::string ps_fx_input_dump_clean_name(const std::string &requested) {
   std::string clean;

   for (char letter : requested) {
      bool is_letter = (letter >= 'a' && letter <= 'z') || (letter >= 'A' && letter <= 'Z');
      bool is_digit = letter >= '0' && letter <= '9';
      bool is_separator = letter == '-' || letter == '_';

      if ((is_letter || is_digit || is_separator) && clean.size() < kMaxNameLength) {
         clean.push_back(letter);
      }
   }

   return clean;
}

bool ps_fx_input_dump_write(const std::string &directory, const std::string &name, const PSFXInputDumpFrame &frame) {
   bool has_size = frame.width > 0 && frame.height > 0;
   bool has_name = !name.empty() && name == ps_fx_input_dump_clean_name(name);

   if (!has_size || frame.bgra == nullptr || !has_name) {
      return false;
   }

   std::error_code error;
   fs::create_directories(directory, error);

   if (error) {
      return false;
   }

   const fs::path base = fs::path(directory) / name;
   size_t pixel_count = frame.width * frame.height;
   std::vector<uint8_t> rgba = bgra_to_rgba(frame.bgra, pixel_count);

   fs::path color_path = base;
   color_path += ".color.rgba8";

   if (!write_whole(color_path, rgba.data(), rgba.size())) {
      return false;
   }

   bool has_depth = frame.depth != nullptr;

   if (has_depth) {
      fs::path depth_path = base;
      depth_path += ".depth.f32";

      if (!write_whole(depth_path, frame.depth, pixel_count * sizeof(float))) {
         return false;
      }
   }

   char description[512];
   int length = std::snprintf(description, sizeof(description),
                              "{\n"
                              "   \"width\": %zu,\n"
                              "   \"height\": %zu,\n"
                              "   \"presentIndex\": %llu,\n"
                              "   \"color\": \"rgba8, display-referred, taken before the effects ran\",\n"
                              "   \"depth\": \"%s\",\n"
                              "   \"depthNear\": %.6f,\n"
                              "   \"depthFar\": %.6f\n"
                              "}\n",
                              frame.width, frame.height, static_cast<unsigned long long>(frame.present_index),
                              has_depth ? "float32 reversed-Z as the game wrote it" : "missing for this present",
                              static_cast<double>(frame.depth_near), static_cast<double>(frame.depth_far));

   if (length <= 0 || static_cast<size_t>(length) >= sizeof(description)) {
      return false;
   }

   fs::path json_path = base;
   json_path += ".json";

   return write_whole(json_path, description, static_cast<size_t>(length));
}
