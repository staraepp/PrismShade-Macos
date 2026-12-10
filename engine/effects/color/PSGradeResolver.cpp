#include "PSGradeResolver.h"

#include <algorithm>
#include <cmath>
#include <cstdio>

#include "PSColorMath.h"
#include "PSDiagnostics.h"

static bool wheels_are_active(const PSParams *params) {
   for (int channel = 0; channel < 3; channel += 1) {
      bool lift_changed = params->lift[channel] != 0.0f;
      bool gamma_changed = params->gamma[channel] != 1.0f;
      bool gain_changed = params->gain[channel] != 1.0f;

      if (lift_changed || gamma_changed || gain_changed) {
         return true;
      }
   }

   bool master_lift_changed = params->lift[3] != 0.0f;
   bool master_gamma_changed = params->gamma[3] != 0.0f;
   bool master_gain_changed = params->gain[3] != 0.0f;

   return master_lift_changed || master_gamma_changed || master_gain_changed;
}

static bool hsl_is_active(const PSParams *params) {
   const float *shifts = &params->cgHueShiftRed;
   const float *saturations = &params->cgHueSatRed;
   const float *luminances = &params->cgHueLumRed;

   for (int band = 0; band < 8; band += 1) {
      bool shift_changed = shifts[band] != 0.0f;
      bool saturation_changed = saturations[band] != 1.0f;
      bool luminance_changed = luminances[band] != 0.0f;

      if (shift_changed || saturation_changed || luminance_changed) {
         return true;
      }
   }

   return params->cgHueShiftGlobal != 0.0f;
}

static PSColorMatrix3 resolve_mixer(const PSParams *params) {
   PSColorMatrix3 mixer = {{
      params->cgMixRR, params->cgMixRG, params->cgMixRB,
      params->cgMixGR, params->cgMixGG, params->cgMixGB,
      params->cgMixBR, params->cgMixBG, params->cgMixBB,
   }};

   if (params->cgMono >= 0.5f) {
      for (int row = 0; row < 3; row += 1) {
         mixer.values[row * 3 + 0] = 0.2126f;
         mixer.values[row * 3 + 1] = 0.7152f;
         mixer.values[row * 3 + 2] = 0.0722f;
      }
   }

   float amount = std::clamp(params->cgMixAmount, 0.0f, 1.0f);

   return ps_color_matrix_mix(ps_color_matrix_identity(), mixer, amount);
}

static unsigned int resolve_flags(const PSParams *params, PSColorMatrix3 *matrix, float *offset) {
   if (params->cgEnabled < 0.5f) {
      return 0;
   }

   unsigned int flags = 0;
   bool temperature_changed = params->cgTempK != 6500.0f || params->cgTintDuv != 0.0f;
   bool white_balance_enabled = params->cgWbStrength > 0.0f && params->cgWbMode >= 0.5f;

   if (temperature_changed && white_balance_enabled) {
      *matrix = ps_color_white_balance_matrix(params->cgTempK, params->cgTintDuv,
                                              params->cgWbStrength);
      flags |= PS_GRADE_FLAG_MATRIX;
   }

   if (params->cgMixEnabled >= 0.5f) {
      PSColorMatrix3 mixer = resolve_mixer(params);
      *matrix = ps_color_matrix_multiply(mixer, *matrix);
      flags |= PS_GRADE_FLAG_MATRIX;
   }

   offset[0] = params->cgOffsetR + params->cgOffsetMaster;
   offset[1] = params->cgOffsetG + params->cgOffsetMaster;
   offset[2] = params->cgOffsetB + params->cgOffsetMaster;

   bool offset_changed = offset[0] != 0.0f || offset[1] != 0.0f || offset[2] != 0.0f;

   if (offset_changed) {
      flags |= PS_GRADE_FLAG_MATRIX;
   }

   if (wheels_are_active(params)) {
      flags |= PS_GRADE_FLAG_WHEELS;
   }

   bool curve_changed = params->cgContrast != 1.0f || params->cgToe != 0.0f;
   curve_changed = curve_changed || params->cgShoulder != 0.0f || params->cgShadowLift != 0.0f;

   if (curve_changed) {
      flags |= PS_GRADE_FLAG_CURVE;
   }

   bool input_levels_changed = params->cgLevelsBlackIn != 0.0f;
   input_levels_changed = input_levels_changed || params->cgLevelsWhiteIn != 1.0f;
   bool output_levels_changed = params->cgLevelsBlackOut != 0.0f;
   output_levels_changed = output_levels_changed || params->cgLevelsWhiteOut != 1.0f;
   bool levels_changed = input_levels_changed || output_levels_changed;
   levels_changed = levels_changed || params->cgLevelsGamma != 1.0f;

   if (levels_changed) {
      flags |= PS_GRADE_FLAG_LEVELS;
   }

   if (hsl_is_active(params)) {
      flags |= PS_GRADE_FLAG_HSL;
   }

   bool vibrance_changed = params->cgVibrance != 0.0f;
   bool range_saturation_changed = params->cgSatShadows != 1.0f;
   range_saturation_changed = range_saturation_changed || params->cgSatMidtones != 1.0f;
   range_saturation_changed = range_saturation_changed || params->cgSatHighlights != 1.0f;

   if (vibrance_changed || range_saturation_changed) {
      flags |= PS_GRADE_FLAG_SATURATION;
   }

   if (params->cgSplitStrength != 0.0f) {
      flags |= PS_GRADE_FLAG_SPLIT_TONE;
   }

   return flags;
}

static void publish_matrix(PSParams *params, PSColorMatrix3 matrix, const float *offset) {
   float *rows[3] = {params->cgMatrixRow0, params->cgMatrixRow1, params->cgMatrixRow2};

   for (int row = 0; row < 3; row += 1) {
      rows[row][0] = matrix.values[row * 3 + 0];
      rows[row][1] = matrix.values[row * 3 + 1];
      rows[row][2] = matrix.values[row * 3 + 2];
      rows[row][3] = offset[row];
   }
}

static void log_resolved_grade(const PSParams *params, PSColorMatrix3 matrix,
                               const float *offset, unsigned int flags) {
   static unsigned int previous_flags = 0xffffffff;
   static float previous_temperature = -1.0f;
   static float previous_duv = -1.0f;
   static float previous_matrix[9] = {};
   static float previous_offset[3] = {};

   bool matrix_changed = false;

   for (int index = 0; index < 9; index += 1) {
      matrix_changed = matrix_changed || previous_matrix[index] != matrix.values[index];
   }

   for (int index = 0; index < 3; index += 1) {
      matrix_changed = matrix_changed || previous_offset[index] != offset[index];
   }

   bool scalar_changed = previous_flags != flags;
   scalar_changed = scalar_changed || previous_temperature != params->cgTempK;
   scalar_changed = scalar_changed || previous_duv != params->cgTintDuv;

   if (!matrix_changed && !scalar_changed) {
      return;
   }

   previous_flags = flags;
   previous_temperature = params->cgTempK;
   previous_duv = params->cgTintDuv;

   for (int index = 0; index < 9; index += 1) {
      previous_matrix[index] = matrix.values[index];
   }

   for (int index = 0; index < 3; index += 1) {
      previous_offset[index] = offset[index];
   }

   char line[256];
   std::snprintf(line, sizeof(line),
                 "GRADE flags=0x%02x temp=%.0f duv=%.3f wb=[%.3f %.3f %.3f | %.3f %.3f %.3f | %.3f %.3f %.3f] offset=[%.3f %.3f %.3f]",
                 flags, params->cgTempK, params->cgTintDuv,
                 matrix.values[0], matrix.values[1], matrix.values[2],
                 matrix.values[3], matrix.values[4], matrix.values[5],
                 matrix.values[6], matrix.values[7], matrix.values[8],
                 offset[0], offset[1], offset[2]);
   ps_diag_write("/tmp/prismshade_grade.txt", line);
}

void ps_grade_resolve(PSParams *params) {
   if (params == nullptr) {
      return;
   }

   PSColorMatrix3 matrix = ps_color_matrix_identity();
   float offset[3] = {};
   unsigned int flags = resolve_flags(params, &matrix, offset);

   publish_matrix(params, matrix, offset);
   params->cgFlags = static_cast<float>(flags);

   log_resolved_grade(params, matrix, offset, flags);
}
