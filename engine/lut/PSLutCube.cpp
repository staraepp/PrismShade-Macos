#include "PSLutCube.h"

#include <algorithm>
#include <cerrno>
#include <cfloat>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <locale.h>
#include <xlocale.h>

#include "PSLut.h"
#include "PSLutGrid.h"

static constexpr int kBakedSize = 33;
static constexpr int kMaximum3DSize = 128;
static constexpr int kMaximum1DSize = 65536;

typedef struct {
   int size_3d;
   int size_1d;
   float domain_min[3];
   float domain_max[3];
   float *values;
   long capacity;
   long written;
} PSCubeParseState;

static void write_error(char *error, size_t capacity, const char *format, ...) {
   bool output_is_available = error != nullptr && capacity > 0;

   if (!output_is_available) {
      return;
   }

   va_list arguments;
   va_start(arguments, format);
   std::vsnprintf(error, capacity, format, arguments);
   va_end(arguments);
}

static locale_t cube_c_locale(void) {
   static locale_t locale = newlocale(LC_NUMERIC_MASK, "C", nullptr);

   return locale;
}

static const char *skip_space(const char *cursor) {
   while (*cursor == ' ' || *cursor == '\t') {
      cursor += 1;
   }

   return cursor;
}

static bool line_is_complete(const char *line, FILE *file) {
   size_t length = std::strlen(line);
   bool has_newline = length > 0 && line[length - 1] == '\n';

   return has_newline || std::feof(file) != 0;
}

static bool token_matches(const char *line, const char *token, const char **value) {
   size_t length = std::strlen(token);

   if (strncasecmp(line, token, length) != 0) {
      return false;
   }

   char terminator = line[length];
   bool has_boundary = terminator == ' ' || terminator == '\t';

   if (!has_boundary) {
      return false;
   }

   *value = skip_space(line + length);

   return true;
}

static bool parse_integer(const char *text, int *output) {
   errno = 0;
   char *end = nullptr;
   long parsed = std::strtol(text, &end, 10);

   bool has_value = end != text;
   bool is_in_range = errno != ERANGE && parsed >= 0 && parsed <= kMaximum1DSize;

   if (!has_value || !is_in_range) {
      return false;
   }

   end = const_cast<char *>(skip_space(end));
   bool has_valid_end = *end == '\0' || *end == '\n' || *end == '\r' || *end == '#';

   if (!has_valid_end) {
      return false;
   }

   *output = static_cast<int>(parsed);

   return true;
}

static bool parse_triplet(const char *text, float *output) {
   locale_t locale = cube_c_locale();
   const char *cursor = text;

   for (int channel = 0; channel < 3; channel += 1) {
      cursor = skip_space(cursor);
      char *end = nullptr;
      errno = 0;
      double parsed = strtod_l(cursor, &end, locale);

      bool has_value = end != cursor;
      bool is_finite = std::isfinite(parsed);
      bool is_in_range = errno != ERANGE && parsed >= -FLT_MAX && parsed <= FLT_MAX;

      if (!has_value || !is_finite || !is_in_range) {
         return false;
      }

      output[channel] = static_cast<float>(parsed);
      cursor = end;
   }

   cursor = skip_space(cursor);
   bool has_valid_end = *cursor == '\0' || *cursor == '\n';
   has_valid_end = has_valid_end || *cursor == '\r' || *cursor == '#';

   return has_valid_end;
}

static bool allocate_values(PSCubeParseState *state, const char *path,
                            char *error, size_t error_capacity) {
   bool has_3d_size = state->size_3d > 0;
   bool has_1d_size = state->size_1d > 0;

   if (has_3d_size == has_1d_size) {
      write_error(error, error_capacity, "LOAD failed exactly one LUT size required %s", path);

      return false;
   }

   if (has_3d_size) {
      bool size_is_valid = state->size_3d >= 2 && state->size_3d <= kMaximum3DSize;

      if (!size_is_valid) {
         write_error(error, error_capacity, "LOAD failed LUT_3D_SIZE %d out of range %s",
                     state->size_3d, path);

         return false;
      }

      state->capacity = static_cast<long>(state->size_3d) * state->size_3d * state->size_3d * 3;
   } else {
      bool size_is_valid = state->size_1d >= 2 && state->size_1d <= kMaximum1DSize;

      if (!size_is_valid) {
         write_error(error, error_capacity, "LOAD failed LUT_1D_SIZE %d out of range %s",
                     state->size_1d, path);

         return false;
      }

      state->capacity = static_cast<long>(state->size_1d) * 3;
   }

   state->values = static_cast<float *>(std::calloc(static_cast<size_t>(state->capacity),
                                                    sizeof(float)));

   if (state->values == nullptr) {
      write_error(error, error_capacity, "LOAD failed allocation %s", path);

      return false;
   }

   return true;
}

static bool append_triplet(PSCubeParseState *state, const float *triplet, const char *path,
                           char *error, size_t error_capacity) {
   if (state->values == nullptr) {
      bool allocated = allocate_values(state, path, error, error_capacity);

      if (!allocated) {
         return false;
      }
   }

   bool has_capacity = state->written + 3 <= state->capacity;

   if (!has_capacity) {
      write_error(error, error_capacity, "LOAD failed extra samples %s", path);

      return false;
   }

   for (int channel = 0; channel < 3; channel += 1) {
      state->values[state->written + channel] = triplet[channel];
   }

   state->written += 3;

   return true;
}

// Each channel's curve covers its DOMAIN_MIN to DOMAIN_MAX; inputs outside take
// the nearer end.
static float *bake_1d(const float *curve, int curve_size, const float *domain_min, const float *domain_max,
                      int *output_size) {
   float *grid = ps_lut_grid_allocate(kBakedSize);

   if (grid == nullptr) {
      return nullptr;
   }

   for (int b = 0; b < kBakedSize; b += 1) {
      for (int g = 0; g < kBakedSize; g += 1) {
         for (int r = 0; r < kBakedSize; r += 1) {
            float source[3] = {
               static_cast<float>(r) / static_cast<float>(kBakedSize - 1),
               static_cast<float>(g) / static_cast<float>(kBakedSize - 1),
               static_cast<float>(b) / static_cast<float>(kBakedSize - 1),
            };
            long index = (static_cast<long>(b) * kBakedSize * kBakedSize
                          + static_cast<long>(g) * kBakedSize + r) * 3;

            for (int channel = 0; channel < 3; channel += 1) {
               float span = domain_max[channel] - domain_min[channel];
               float along = std::clamp((source[channel] - domain_min[channel]) / span, 0.0f, 1.0f);
               float position = along * static_cast<float>(curve_size - 1);
               int low = static_cast<int>(position);

               if (low > curve_size - 2) {
                  low = curve_size - 2;
               }

               float fraction = position - static_cast<float>(low);
               float lower = curve[low * 3 + channel];
               float upper = curve[(low + 1) * 3 + channel];

               grid[index + channel] = lower + (upper - lower) * fraction;
            }
         }
      }
   }

   *output_size = kBakedSize;

   return grid;
}

static bool domain_is_valid(const PSCubeParseState &state) {
   for (int channel = 0; channel < 3; channel += 1) {
      bool endpoints_are_finite = std::isfinite(state.domain_min[channel]);
      endpoints_are_finite = endpoints_are_finite && std::isfinite(state.domain_max[channel]);
      bool span_is_valid = state.domain_max[channel] - state.domain_min[channel] > 1e-6f;

      if (!endpoints_are_finite || !span_is_valid) {
         return false;
      }
   }

   return true;
}

float *ps_lut_cube_parse(const char *path, int *output_size, int *output_format,
                         char *error, size_t error_capacity) {
   bool arguments_are_valid = path != nullptr && output_size != nullptr;
   arguments_are_valid = arguments_are_valid && output_format != nullptr;

   if (!arguments_are_valid) {
      write_error(error, error_capacity, "LOAD failed invalid cube parser arguments");

      return nullptr;
   }

   *output_size = 0;
   *output_format = PS_LUT_FORMAT_NONE;

   if (error != nullptr && error_capacity > 0) {
      error[0] = '\0';
   }

   FILE *file = std::fopen(path, "r");

   if (file == nullptr) {
      write_error(error, error_capacity, "LOAD failed open %s", path);

      return nullptr;
   }

   PSCubeParseState state = {};
   state.domain_max[0] = 1.0f;
   state.domain_max[1] = 1.0f;
   state.domain_max[2] = 1.0f;

   bool succeeded = true;
   char line[512];
   int line_number = 0;

   while (succeeded && std::fgets(line, sizeof(line), file) != nullptr) {
      line_number += 1;

      if (!line_is_complete(line, file)) {
         write_error(error, error_capacity, "LOAD failed line %d too long %s", line_number, path);
         succeeded = false;

         break;
      }

      const char *cursor = skip_space(line);
      bool line_is_empty = *cursor == '\0' || *cursor == '\n' || *cursor == '\r';
      bool line_is_comment = *cursor == '#';

      if (line_is_empty || line_is_comment) {
         continue;
      }

      const char *value = nullptr;

      if (token_matches(cursor, "TITLE", &value)) {
         continue;
      }

      if (token_matches(cursor, "LUT_3D_SIZE", &value)) {
         succeeded = state.written == 0 && parse_integer(value, &state.size_3d);
      } else if (token_matches(cursor, "LUT_1D_SIZE", &value)) {
         succeeded = state.written == 0 && parse_integer(value, &state.size_1d);
      } else if (token_matches(cursor, "DOMAIN_MIN", &value)) {
         succeeded = state.written == 0 && parse_triplet(value, state.domain_min);
      } else if (token_matches(cursor, "DOMAIN_MAX", &value)) {
         succeeded = state.written == 0 && parse_triplet(value, state.domain_max);
      } else {
         float triplet[3];
         bool row_is_valid = parse_triplet(cursor, triplet);

         if (row_is_valid) {
            succeeded = append_triplet(&state, triplet, path, error, error_capacity);
         } else {
            succeeded = false;
         }
      }

      if (!succeeded && error != nullptr && error[0] == '\0') {
         write_error(error, error_capacity, "LOAD failed malformed line %d %s", line_number, path);
      }
   }

   std::fclose(file);

   if (!succeeded) {
      std::free(state.values);

      return nullptr;
   }

   bool has_complete_payload = state.values != nullptr && state.written == state.capacity;

   if (!has_complete_payload) {
      write_error(error, error_capacity, "LOAD failed truncated %s (%ld of %ld)",
                  path, state.written, state.capacity);
      std::free(state.values);

      return nullptr;
   }

   if (!domain_is_valid(state)) {
      write_error(error, error_capacity, "LOAD failed invalid domain %s", path);
      std::free(state.values);

      return nullptr;
   }

   if (state.size_3d > 0) {
      *output_size = state.size_3d;
      *output_format = PS_LUT_FORMAT_CUBE_3D;

      return ps_lut_grid_normalize(state.values, state.size_3d, state.domain_min,
                                   state.domain_max, output_size);
   }

   float *grid = bake_1d(state.values, state.size_1d, state.domain_min, state.domain_max, output_size);
   std::free(state.values);

   if (grid == nullptr) {
      write_error(error, error_capacity, "LOAD failed bake 1D %s", path);

      return nullptr;
   }

   *output_format = PS_LUT_FORMAT_CUBE_1D;

   return grid;
}
