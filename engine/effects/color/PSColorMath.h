#pragma once

typedef struct {
   float values[9];
} PSColorMatrix3;

PSColorMatrix3 ps_color_matrix_identity(void);
PSColorMatrix3 ps_color_matrix_multiply(PSColorMatrix3 left, PSColorMatrix3 right);
PSColorMatrix3 ps_color_matrix_mix(PSColorMatrix3 from, PSColorMatrix3 to, float amount);
PSColorMatrix3 ps_color_white_balance_matrix(float kelvin, float duv, float strength);
