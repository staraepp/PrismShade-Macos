#include "PSConfigValue.h"

#include <cerrno>
#include <cmath>
#include <cctype>
#include <cstdlib>
#include <xlocale.h>

static locale_t config_value_c_locale(void) {
   static locale_t locale = newlocale(LC_NUMERIC_MASK, "C", nullptr);

   return locale;
}

bool ps_config_parse_float(const char *text, float *out) {
   if (text == nullptr || out == nullptr) {
      return false;
   }

   errno = 0;

   char *end = nullptr;
   double parsed = strtod_l(text, &end, config_value_c_locale());

   while (end != nullptr && std::isspace(static_cast<unsigned char>(*end)) != 0) {
      end++;
   }

   bool consumed_value = end != text;
   bool consumed_all = end != nullptr && *end == '\0';
   bool is_in_range = errno != ERANGE;
   bool is_finite_double = std::isfinite(parsed);
   float narrowed = static_cast<float>(parsed);
   bool is_finite_float = std::isfinite(narrowed);
   bool is_valid = consumed_value && consumed_all && is_in_range &&
                   is_finite_double && is_finite_float;

   if (!is_valid) {
      return false;
   }

   *out = narrowed;

   return true;
}

size_t ps_config_sanitize_name(const char *name, char *out, size_t capacity) {
   if (out == nullptr || capacity == 0) {
      return 0;
   }

   out[0] = '\0';

   if (name == nullptr) {
      return 0;
   }

   while (*name == ' ') {
      name++;
   }

   size_t written = 0;

   for (const char *cursor = name; *cursor != '\0' && written + 1 < capacity; cursor++) {
      unsigned char character = static_cast<unsigned char>(*cursor);
      bool is_plain = std::isalnum(character) != 0;
      bool is_punctuation = character == ' ' || character == '-' ||
                            character == '_' || character == '.';
      bool is_allowed = is_plain || is_punctuation;

      if (is_allowed) {
         out[written] = static_cast<char>(character);
         written++;
      }
   }

   while (written > 0 && out[written - 1] == ' ') {
      written--;
   }

   out[written] = '\0';

   return written;
}
