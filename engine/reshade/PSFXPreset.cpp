#include "PSFXPreset.h"

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <set>

std::vector<std::string> ps_fx_merge_preset_list(const std::vector<std::string> &previous,
                                                 const std::vector<std::string> &known,
                                                 const std::function<bool(const std::string &)> &keep) {
   std::vector<std::string> result;
   size_t next_known = 0;

   for (const std::string &entry : previous) {
      bool kept = keep(entry) && std::find(known.begin(), known.end(), entry) == known.end();

      if (kept) {
         if (std::find(result.begin(), result.end(), entry) == result.end()) {
            result.push_back(entry);
         }
      } else if (next_known < known.size()) {
         result.push_back(known[next_known++]);
      }
   }

   result.insert(result.end(), known.begin() + static_cast<std::ptrdiff_t>(next_known), known.end());

   return result;
}

std::string ps_fx_strip_download_suffix(const std::string &file_name) {
   size_t extension = file_name.rfind('.');
   bool has_extension = extension != std::string::npos && extension > 0;

   if (!has_extension || file_name[extension - 1] != ')') {
      return file_name;
   }

   size_t digits_end = extension - 1;
   size_t digits_begin = digits_end;

   while (digits_begin > 0 && std::isdigit(static_cast<unsigned char>(file_name[digits_begin - 1])) != 0) {
      digits_begin--;
   }

   bool has_digits = digits_begin < digits_end;
   bool has_bracket_and_space = digits_begin >= 2 && file_name[digits_begin - 1] == '(' && file_name[digits_begin - 2] == ' ';
   size_t base_length = has_bracket_and_space ? digits_begin - 2 : 0;

   if (!has_digits || base_length == 0) {
      return file_name;
   }

   return file_name.substr(0, base_length) + file_name.substr(extension);
}

std::vector<PSFXRenamedFile> ps_fx_resolve_renamed_files(PSFXIni &preset, const std::vector<std::string> &library_files) {
   const char *lists[] = {"Techniques", "TechniqueSorting"};
   std::set<std::string> named;

   for (const char *key : lists) {
      std::vector<std::string> entries;
      preset.get_strings("", key, entries);

      for (const std::string &entry : entries) {
         size_t at = entry.find('@');

         if (at != std::string::npos) {
            named.insert(entry.substr(at + 1));
         }
      }
   }

   for (const std::string &section : preset.section_names()) {
      if (!section.empty()) {
         named.insert(section);
      }
   }

   auto in_library = [&library_files](const std::string &name) {
      return std::find(library_files.begin(), library_files.end(), name) != library_files.end();
   };

   std::vector<PSFXRenamedFile> renamed;
   std::set<std::string> taken;

   for (const std::string &name : named) {
      std::string plain = ps_fx_strip_download_suffix(name);
      bool is_download_copy = plain != name;
      bool library_has_it_as_written = in_library(name);
      bool preset_names_plain_file = named.count(plain) != 0 || taken.count(plain) != 0;
      bool can_use_plain_file = is_download_copy && !library_has_it_as_written && in_library(plain) && !preset_names_plain_file;

      if (!can_use_plain_file) {
         continue;
      }

      taken.insert(plain);
      renamed.push_back({name, plain});
   }

   for (const PSFXRenamedFile &file : renamed) {
      for (const char *key : lists) {
         std::vector<std::string> entries;

         if (!preset.get_strings("", key, entries)) {
            continue;
         }

         for (std::string &entry : entries) {
            size_t at = entry.find('@');
            bool names_this_file = at != std::string::npos && entry.compare(at + 1, std::string::npos, file.preset_name) == 0;

            if (names_this_file) {
               entry = entry.substr(0, at + 1) + file.library_name;
            }
         }

         preset.set_strings("", key, entries);
      }

      preset.rename_section(file.preset_name, file.library_name);
   }

   return renamed;
}
