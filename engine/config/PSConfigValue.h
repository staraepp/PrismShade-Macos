#pragma once

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

bool ps_config_parse_float(const char *text, float *out);
size_t ps_config_sanitize_name(const char *name, char *out, size_t capacity);

#ifdef __cplusplus
}
#endif
