#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

float *ps_lut_cube_parse(const char *path, int *output_size, int *output_format,
                         char *error, size_t error_capacity);

#ifdef __cplusplus
}
#endif
