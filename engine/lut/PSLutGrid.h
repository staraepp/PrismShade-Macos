#pragma once

#ifdef __cplusplus
extern "C" {
#endif

float *ps_lut_grid_allocate(int size);
void ps_lut_grid_sample_trilinear(const float *grid, int size, const float *input, float *output);
void ps_lut_grid_sample_tetrahedral(const float *grid, int size, const float *input, float *output);
float *ps_lut_grid_normalize(float *grid, int size, const float *domain_min,
                             const float *domain_max, int *output_size);

#ifdef __cplusplus
}
#endif
