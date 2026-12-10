#pragma once

#include "PSExport.h"

#ifdef __cplusplus
extern "C" {
#endif

PS_API void ps_engine_set_enabled(int on);
PS_API int ps_engine_is_enabled(void);
PS_API void ps_engine_set_bypass(int bypass);

PS_API int ps_engine_param_count(void);
PS_API float ps_engine_get_param(int index);
PS_API void ps_engine_set_param(int index, float value);
PS_API int ps_engine_set_params(const int *indices, const float *values, int count);

#ifdef __cplusplus
}
#endif
