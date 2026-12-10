#pragma once

#include "PSParams.h"

typedef enum {
   PS_GRADE_FLAG_MATRIX = 1u << 0,
   PS_GRADE_FLAG_WHEELS = 1u << 1,
   PS_GRADE_FLAG_CURVE = 1u << 2,
   PS_GRADE_FLAG_LEVELS = 1u << 3,
   PS_GRADE_FLAG_HSL = 1u << 4,
   PS_GRADE_FLAG_SATURATION = 1u << 5,
   PS_GRADE_FLAG_SPLIT_TONE = 1u << 6,
} PSGradeFlag;

void ps_grade_resolve(PSParams *params);
