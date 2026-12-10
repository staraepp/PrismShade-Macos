#include "PSFXLookRequest.h"

#include <algorithm>
#include <cctype>

namespace {

constexpr const char *kPresetPrefix = "preset ";
constexpr size_t kLongestRequest = 1024;

bool is_space(char character) {
   return std::isspace(static_cast<unsigned char>(character)) != 0;
}

std::string trimmed(const std::string &text) {
   auto first = std::find_if_not(text.begin(), text.end(), is_space);
   auto last = std::find_if_not(text.rbegin(), text.rend(), is_space).base();

   return first < last ? std::string(first, last) : std::string();
}

bool names_a_preset_file(const std::filesystem::path &path) {
   std::string extension = path.extension().u8string();

   std::transform(extension.begin(), extension.end(), extension.begin(), [](char character) {
      return static_cast<char>(std::tolower(static_cast<unsigned char>(character)));
   });

   return extension == ".ini" || extension == ".txt";
}

}  // namespace

std::optional<std::filesystem::path> ps_fx_look_request_preset(const std::string &text) {
   std::string request = trimmed(text);
   bool is_preset_request = request.rfind(kPresetPrefix, 0) == 0;
   bool is_short_enough = request.size() <= kLongestRequest;
   bool is_one_line = request.find_first_of("\r\n") == std::string::npos;

   if (!is_preset_request || !is_short_enough || !is_one_line) {
      return std::nullopt;
   }

   std::filesystem::path path = std::filesystem::u8path(trimmed(request.substr(std::string(kPresetPrefix).size())));

   if (!path.is_absolute() || !names_a_preset_file(path)) {
      return std::nullopt;
   }

   return path.lexically_normal();
}
