#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

// ReShade's INI dialect, used by presets and by ReShade.ini, with ReShade's
// exact rules so any file written on Windows reads the same here:
//
// - A UTF-8 byte order mark is skipped. Lines are trimmed.
// - Lines starting with ';', '/' or '#' are comments.
// - "[name]" opens a section; keys before the first section are global.
// - "key=value" splits the value on single commas; ",," is a literal comma.
//   A repeated key appends to the earlier values.
// - A line without '=' is a key with no values.
// - Numbers read with strtol/strtoul/strtod semantics, missing components read
//   as zero, and nothing is ever clamped.
class PSFXIni {
public:
   using Values = std::vector<std::string>;
   using Section = std::unordered_map<std::string, Values>;

   bool load_file(const std::filesystem::path &path);
   void load_text(const std::string &text);

   std::string to_text() const;
   bool save_file(const std::filesystem::path &path) const;

   bool has(const std::string &section, const std::string &key) const;
   const Values *find(const std::string &section, const std::string &key) const;

   std::vector<std::string> section_names() const;
   std::vector<std::string> key_names(const std::string &section) const;

   bool get_string(const std::string &section, const std::string &key, std::string &value) const;
   bool get_strings(const std::string &section, const std::string &key,
                    std::vector<std::string> &values) const;
   bool get_definitions(const std::string &section, const std::string &key,
                        std::vector<std::pair<std::string, std::string>> &values) const;

   // Fill `count` components; components the file does not list read as zero,
   // as ReShade's fixed-size reads do. False when the key is absent, in which
   // case `values` is untouched.
   bool get_floats(const std::string &section, const std::string &key, float *values,
                   size_t count) const;
   bool get_ints(const std::string &section, const std::string &key, int32_t *values,
                 size_t count) const;
   bool get_uints(const std::string &section, const std::string &key, uint32_t *values,
                  size_t count) const;
   bool get_bool(const std::string &section, const std::string &key, bool &value) const;

   void set_strings(const std::string &section, const std::string &key,
                    std::vector<std::string> values);
   void set_string(const std::string &section, const std::string &key, const std::string &value);
   void set_floats(const std::string &section, const std::string &key, const float *values,
                   size_t count);
   void set_ints(const std::string &section, const std::string &key, const int32_t *values,
                 size_t count);
   void set_uints(const std::string &section, const std::string &key, const uint32_t *values,
                  size_t count);
   void set_definitions(const std::string &section, const std::string &key,
                        const std::vector<std::pair<std::string, std::string>> &values);

   void remove_key(const std::string &section, const std::string &key);

   // Moves a section to another name. False, with nothing changed, when `from` is absent or
   // `to` already exists.
   bool rename_section(const std::string &from, const std::string &to);
   void clear();
   bool empty() const;

private:
   std::unordered_map<std::string, Section> sections_;
};

// Formats a float the way ReShade's std::to_string does ("%f"), so a preset
// saved here diffs cleanly against one saved on Windows.
std::string ps_fx_format_float(float value);

// A path as ReShade.ini lists it, resolved the way the runtime reads it: spaces and
// quotes trimmed, Windows separators, a leading ".\" and relative paths against
// `base`, "~" as `home`, and a trailing "**" marking a recursive search.
std::filesystem::path ps_fx_resolve_ini_path(const std::string &value, const std::filesystem::path &base,
                                             const char *home, bool &recursive);
