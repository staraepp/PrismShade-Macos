// Translated from ReShade ini_file.cpp and ini_file.hpp:
// Copyright (C) 2014 Patrick Mours
// SPDX-License-Identifier: BSD-3-Clause OR MIT

#include "PSFXIni.h"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <sstream>

#include <unistd.h>
#include <xlocale.h>

namespace {

// Presets store '.' as the decimal separator on every system. The host
// process may run under a locale that reads ',' instead, so numbers are always
// parsed and printed in the C locale.
locale_t c_locale() {
   static locale_t locale = newlocale(LC_ALL_MASK, "C", nullptr);

   return locale;
}

std::string trim(const std::string &text, const char *characters = " \t") {
   size_t first = text.find_first_not_of(characters);

   if (first == std::string::npos) {
      return std::string();
   }

   size_t last = text.find_last_not_of(characters);

   return text.substr(first, last - first + 1);
}

std::string upper(std::string text) {
   std::transform(text.begin(), text.end(), text.begin(),
                  [](char character) { return static_cast<char>(std::toupper(static_cast<unsigned char>(character))); });

   return text;
}

bool less_ignoring_case(const std::string &left, const std::string &right) {
   return upper(left) < upper(right);
}

void split_values(const std::string &value, PSFXIni::Values &elements) {
   const size_t length = value.size();

   for (size_t offset = 0, base = 0; offset <= length;) {
      // ",," is an escaped comma; only a single ',' separates values.
      const size_t found = std::min(value.find(',', offset), length);

      if (found + 1 < length && value[found + 1] == ',') {
         offset = found + 2;
         continue;
      }

      std::string &element = elements.emplace_back();
      element.reserve(found - base);

      while (base < found) {
         const char character = value[base++];
         element += character;

         if (character == ',' && base < found && value[base] == ',') {
            base++;
         }
      }

      offset = base = found + 1;
   }
}

double to_double(const PSFXIni::Values &values, size_t index) {
   return index < values.size() ? strtod_l(values[index].c_str(), nullptr, c_locale()) : 0.0;
}

long to_long(const PSFXIni::Values &values, size_t index) {
   return index < values.size() ? strtol_l(values[index].c_str(), nullptr, 10, c_locale()) : 0L;
}

unsigned long to_unsigned_long(const PSFXIni::Values &values, size_t index) {
   return index < values.size() ? strtoul_l(values[index].c_str(), nullptr, 10, c_locale()) : 0UL;
}

std::string format_int(long long value) {
   char buffer[32];

   snprintf_l(buffer, sizeof(buffer), c_locale(), "%lld", value);

   return buffer;
}

std::string format_unsigned(unsigned long long value) {
   char buffer[32];

   snprintf_l(buffer, sizeof(buffer), c_locale(), "%llu", value);

   return buffer;
}

}  // namespace

std::string ps_fx_format_float(float value) {
   char buffer[64];

   // ReShade writes "%f". That loses anything below a millionth, so a value
   // that would not survive the round trip is written with full precision,
   // which ReShade reads back just as well.
   snprintf_l(buffer, sizeof(buffer), c_locale(), "%f", static_cast<double>(value));

   if (static_cast<float>(strtod_l(buffer, nullptr, c_locale())) != value) {
      snprintf_l(buffer, sizeof(buffer), c_locale(), "%.9g", static_cast<double>(value));
   }

   return buffer;
}

bool PSFXIni::load_file(const std::filesystem::path &path) {
   std::ifstream stream(path, std::ios::binary);

   sections_.clear();

   if (!stream) {
      return false;
   }

   std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());

   load_text(text);

   return true;
}

void PSFXIni::load_text(const std::string &text) {
   sections_.clear();

   size_t position = 0;
   bool has_byte_order_mark = text.size() >= 3 && static_cast<unsigned char>(text[0]) == 0xEF
      && static_cast<unsigned char>(text[1]) == 0xBB && static_cast<unsigned char>(text[2]) == 0xBF;

   if (has_byte_order_mark) {
      position = 3;
   }

   std::string section;

   while (position < text.size()) {
      size_t end = text.find('\n', position);

      if (end == std::string::npos) {
         end = text.size();
      }

      const std::string line = trim(text.substr(position, end - position), " \t\r\n");
      position = end + 1;

      if (line.empty() || line[0] == ';' || line[0] == '/' || line[0] == '#') {
         continue;
      }

      if (line[0] == '[') {
         section = trim(line.substr(0, line.find(']')), " \t[]");
         continue;
      }

      const size_t assign = line.find('=');

      if (assign == std::string::npos) {
         sections_[section].insert({line, {}});
         continue;
      }

      const std::string key = trim(line.substr(0, assign));
      const std::string value = trim(line.substr(assign + 1));

      if (value.empty()) {
         sections_[section].insert({key, {}});
         continue;
      }

      split_values(value, sections_[section][key]);
   }
}

std::string PSFXIni::to_text() const {
   std::string data;
   std::vector<std::string> sections = section_names();

   for (const std::string &section_name : sections) {
      const Section &keys = sections_.at(section_name);

      if (keys.empty()) {
         continue;
      }

      if (!section_name.empty()) {
         data += '[' + section_name + "]\n";
      }

      for (const std::string &key : key_names(section_name)) {
         data += key + '=';

         std::string value;

         for (const std::string &element : keys.at(key)) {
            // Empty elements break escaped commas, so ReShade skips them.
            if (element.empty()) {
               continue;
            }

            for (const char character : element) {
               value.append(character == ',' ? 2 : 1, character);
            }

            value += ',';
         }

         if (!value.empty()) {
            value.pop_back();
         }

         data += value + '\n';
      }

      data += '\n';
   }

   return data;
}

// Each save writes a staging file of its own, so saves that overlap, from
// this process or another, never write into the same file; the last rename
// wins with a complete file.
bool PSFXIni::save_file(const std::filesystem::path &path) const {
   static std::atomic<uint64_t> saves(0);

   std::filesystem::path staging = path;
   staging += ".partial-" + std::to_string(getpid()) + "-" + std::to_string(saves.fetch_add(1));

   std::error_code error;

   {
      std::ofstream stream(staging, std::ios::binary | std::ios::trunc);

      if (!stream) {
         return false;
      }

      const std::string text = to_text();
      stream.write(text.data(), static_cast<std::streamsize>(text.size()));
      stream.close();

      if (!stream) {
         std::filesystem::remove(staging, error);

         return false;
      }
   }

   std::filesystem::rename(staging, path, error);

   if (error) {
      std::error_code ignored;
      std::filesystem::remove(staging, ignored);
   }

   return !error;
}

bool PSFXIni::has(const std::string &section, const std::string &key) const {
   return find(section, key) != nullptr;
}

const PSFXIni::Values *PSFXIni::find(const std::string &section, const std::string &key) const {
   auto section_it = sections_.find(section);

   if (section_it == sections_.end()) {
      return nullptr;
   }

   auto key_it = section_it->second.find(key);

   return key_it == section_it->second.end() ? nullptr : &key_it->second;
}

std::vector<std::string> PSFXIni::section_names() const {
   std::vector<std::string> names;

   for (const auto &section : sections_) {
      names.push_back(section.first);
   }

   std::sort(names.begin(), names.end(), less_ignoring_case);

   return names;
}

std::vector<std::string> PSFXIni::key_names(const std::string &section) const {
   std::vector<std::string> names;
   auto section_it = sections_.find(section);

   if (section_it == sections_.end()) {
      return names;
   }

   for (const auto &key : section_it->second) {
      names.push_back(key.first);
   }

   std::sort(names.begin(), names.end(), less_ignoring_case);

   return names;
}

bool PSFXIni::get_string(const std::string &section, const std::string &key,
                         std::string &value) const {
   const Values *values = find(section, key);

   if (values == nullptr) {
      return false;
   }

   value = values->empty() ? std::string() : values->front();

   return true;
}

bool PSFXIni::get_strings(const std::string &section, const std::string &key,
                          std::vector<std::string> &values) const {
   const Values *found = find(section, key);

   if (found == nullptr) {
      return false;
   }

   values = *found;

   return true;
}

bool PSFXIni::get_definitions(const std::string &section, const std::string &key,
                              std::vector<std::pair<std::string, std::string>> &values) const {
   const Values *found = find(section, key);

   if (found == nullptr) {
      return false;
   }

   values.clear();

   for (const std::string &element : *found) {
      const size_t equals = element.find('=');

      if (equals == std::string::npos) {
         values.emplace_back(element, std::string());
      } else {
         values.emplace_back(element.substr(0, equals), element.substr(equals + 1));
      }
   }

   return true;
}

bool PSFXIni::get_floats(const std::string &section, const std::string &key, float *values,
                         size_t count) const {
   const Values *found = find(section, key);

   if (found == nullptr) {
      return false;
   }

   for (size_t index = 0; index < count; index++) {
      values[index] = static_cast<float>(to_double(*found, index));
   }

   return true;
}

bool PSFXIni::get_ints(const std::string &section, const std::string &key, int32_t *values,
                       size_t count) const {
   const Values *found = find(section, key);

   if (found == nullptr) {
      return false;
   }

   for (size_t index = 0; index < count; index++) {
      values[index] = static_cast<int32_t>(to_long(*found, index));
   }

   return true;
}

bool PSFXIni::get_uints(const std::string &section, const std::string &key, uint32_t *values,
                        size_t count) const {
   const Values *found = find(section, key);

   if (found == nullptr) {
      return false;
   }

   for (size_t index = 0; index < count; index++) {
      values[index] = static_cast<uint32_t>(to_unsigned_long(*found, index));
   }

   return true;
}

bool PSFXIni::get_bool(const std::string &section, const std::string &key, bool &value) const {
   const Values *found = find(section, key);

   if (found == nullptr) {
      return false;
   }

   bool spelled_true = !found->empty()
      && (found->front() == "true" || found->front() == "True" || found->front() == "TRUE");

   value = to_long(*found, 0) != 0 || spelled_true;

   return true;
}

void PSFXIni::set_strings(const std::string &section, const std::string &key,
                          std::vector<std::string> values) {
   sections_[section][key] = std::move(values);
}

void PSFXIni::set_string(const std::string &section, const std::string &key,
                         const std::string &value) {
   sections_[section][key] = Values{value};
}

void PSFXIni::set_floats(const std::string &section, const std::string &key, const float *values,
                         size_t count) {
   Values &elements = sections_[section][key];
   elements.clear();

   for (size_t index = 0; index < count; index++) {
      elements.push_back(ps_fx_format_float(values[index]));
   }
}

void PSFXIni::set_ints(const std::string &section, const std::string &key, const int32_t *values,
                       size_t count) {
   Values &elements = sections_[section][key];
   elements.clear();

   for (size_t index = 0; index < count; index++) {
      elements.push_back(format_int(values[index]));
   }
}

void PSFXIni::set_uints(const std::string &section, const std::string &key,
                        const uint32_t *values, size_t count) {
   Values &elements = sections_[section][key];
   elements.clear();

   for (size_t index = 0; index < count; index++) {
      elements.push_back(format_unsigned(values[index]));
   }
}

void PSFXIni::set_definitions(const std::string &section, const std::string &key,
                              const std::vector<std::pair<std::string, std::string>> &values) {
   Values &elements = sections_[section][key];
   elements.clear();

   for (const auto &definition : values) {
      elements.push_back(definition.second.empty() ? definition.first
                                                   : definition.first + '=' + definition.second);
   }
}

void PSFXIni::remove_key(const std::string &section, const std::string &key) {
   auto section_it = sections_.find(section);

   if (section_it != sections_.end()) {
      section_it->second.erase(key);
   }
}

bool PSFXIni::rename_section(const std::string &from, const std::string &to) {
   auto found = sections_.find(from);
   bool can_rename = found != sections_.end() && sections_.find(to) == sections_.end();

   if (!can_rename) {
      return false;
   }

   auto node = sections_.extract(found);
   node.key() = to;
   sections_.insert(std::move(node));

   return true;
}

void PSFXIni::clear() {
   sections_.clear();
}

bool PSFXIni::empty() const {
   return sections_.empty();
}

std::filesystem::path ps_fx_resolve_ini_path(const std::string &value, const std::filesystem::path &base,
                                             const char *home, bool &recursive) {
   std::string text = trim(value, " \t\r\n\"'");

   std::replace(text.begin(), text.end(), '\\', '/');
   recursive = text.size() >= 2 && text.compare(text.size() - 2, 2, "**") == 0;

   if (recursive) {
      text.erase(text.size() - 2);
   }

   while (!text.empty() && text.back() == '/') {
      text.pop_back();
   }

   if (text.compare(0, 2, "./") == 0) {
      text.erase(0, 2);
   }

   bool names_home = text == "~" || text.compare(0, 2, "~/") == 0;
   bool has_home = home != nullptr && home[0] != '\0';

   if (names_home && has_home) {
      text = std::string(home) + text.substr(1);
   }

   if (text.empty() || text == ".") {
      return base;
   }

   std::filesystem::path path = std::filesystem::u8path(text);

   return (path.is_absolute() ? path : base / path).lexically_normal();
}
