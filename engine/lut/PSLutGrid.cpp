#include "PSLutGrid.h"

#include <cmath>
#include <cstdlib>

static void resolve_grid_coordinate(const float *input, int size, int *base, float *fraction) {
   for (int channel = 0; channel < 3; channel += 1) {
      float clamped = input[channel] < 0.0f ? 0.0f : input[channel];
      clamped = clamped > 1.0f ? 1.0f : clamped;

      float coordinate = clamped * static_cast<float>(size - 1);
      int low = static_cast<int>(coordinate);

      if (low > size - 2) {
         low = size - 2;
      }

      if (low < 0) {
         low = 0;
      }

      base[channel] = low;
      fraction[channel] = coordinate - static_cast<float>(low);
   }
}

static long grid_index(int r, int g, int b, int size) {
   return (static_cast<long>(b) * size * size + static_cast<long>(g) * size + r) * 3;
}

float *ps_lut_grid_allocate(int size) {
   bool size_is_valid = size >= 2;

   if (!size_is_valid) {
      return nullptr;
   }

   size_t cube_size = static_cast<size_t>(size);
   size_t texel_count = cube_size * cube_size * cube_size;

   return static_cast<float *>(std::calloc(texel_count * 3, sizeof(float)));
}

void ps_lut_grid_sample_trilinear(const float *grid, int size, const float *input, float *output) {
   bool arguments_are_valid = grid != nullptr && input != nullptr && output != nullptr;
   bool size_is_valid = size >= 2;

   if (!arguments_are_valid || !size_is_valid) {
      return;
   }

   int base[3];
   float fraction[3];
   resolve_grid_coordinate(input, size, base, fraction);

   output[0] = 0.0f;
   output[1] = 0.0f;
   output[2] = 0.0f;

   for (int corner = 0; corner < 8; corner += 1) {
      int offset_r = corner & 1;
      int offset_g = (corner >> 1) & 1;
      int offset_b = (corner >> 2) & 1;

      float weight_r = offset_r != 0 ? fraction[0] : 1.0f - fraction[0];
      float weight_g = offset_g != 0 ? fraction[1] : 1.0f - fraction[1];
      float weight_b = offset_b != 0 ? fraction[2] : 1.0f - fraction[2];
      float weight = weight_r * weight_g * weight_b;

      if (weight <= 0.0f) {
         continue;
      }

      int r = base[0] + offset_r;
      int g = base[1] + offset_g;
      int b = base[2] + offset_b;
      long index = grid_index(r, g, b, size);

      output[0] += grid[index + 0] * weight;
      output[1] += grid[index + 1] * weight;
      output[2] += grid[index + 2] * weight;
   }
}

void ps_lut_grid_sample_tetrahedral(const float *grid, int size, const float *input, float *output) {
   bool arguments_are_valid = grid != nullptr && input != nullptr && output != nullptr;
   bool size_is_valid = size >= 2;

   if (!arguments_are_valid || !size_is_valid) {
      return;
   }

   int base[3];
   float fraction[3];
   resolve_grid_coordinate(input, size, base, fraction);

   int stride_r = 3;
   int stride_g = size * 3;
   int stride_b = size * size * 3;
   long origin = grid_index(base[0], base[1], base[2], size);

   const float *c000 = grid + origin;
   const float *c111 = grid + origin + stride_r + stride_g + stride_b;

   float fr = fraction[0];
   float fg = fraction[1];
   float fb = fraction[2];

   const float *second = nullptr;
   const float *third = nullptr;
   float weight_first = 0.0f;
   float weight_second = 0.0f;
   float weight_third = 0.0f;

   bool red_green_blue = fr >= fg && fg >= fb;
   bool red_blue_green = fr >= fb && fb >= fg;
   bool blue_red_green = fb >= fr && fr >= fg;
   bool green_red_blue = fg >= fr && fr >= fb;
   bool green_blue_red = fg >= fb && fb >= fr;

   if (red_green_blue) {
      second = grid + origin + stride_r;
      third = grid + origin + stride_r + stride_g;
      weight_first = fr;
      weight_second = fg;
      weight_third = fb;
   } else if (red_blue_green) {
      second = grid + origin + stride_r;
      third = grid + origin + stride_r + stride_b;
      weight_first = fr;
      weight_second = fb;
      weight_third = fg;
   } else if (blue_red_green) {
      second = grid + origin + stride_b;
      third = grid + origin + stride_r + stride_b;
      weight_first = fb;
      weight_second = fr;
      weight_third = fg;
   } else if (green_red_blue) {
      second = grid + origin + stride_g;
      third = grid + origin + stride_r + stride_g;
      weight_first = fg;
      weight_second = fr;
      weight_third = fb;
   } else if (green_blue_red) {
      second = grid + origin + stride_g;
      third = grid + origin + stride_g + stride_b;
      weight_first = fg;
      weight_second = fb;
      weight_third = fr;
   } else {
      second = grid + origin + stride_b;
      third = grid + origin + stride_g + stride_b;
      weight_first = fb;
      weight_second = fg;
      weight_third = fr;
   }

   for (int channel = 0; channel < 3; channel += 1) {
      float value = c000[channel] * (1.0f - weight_first)
         + second[channel] * (weight_first - weight_second)
         + third[channel] * (weight_second - weight_third)
         + c111[channel] * weight_third;

      output[channel] = value;
   }
}

float *ps_lut_grid_normalize(float *grid, int size, const float *domain_min,
                             const float *domain_max, int *output_size) {
   bool arguments_are_valid = grid != nullptr && domain_min != nullptr;
   arguments_are_valid = arguments_are_valid && domain_max != nullptr && output_size != nullptr;

   if (!arguments_are_valid) {
      return grid;
   }

   bool unit_domain = true;

   for (int channel = 0; channel < 3; channel += 1) {
      float span = domain_max[channel] - domain_min[channel];
      bool channel_is_unit = std::fabs(domain_min[channel]) <= 1e-6f;
      channel_is_unit = channel_is_unit && std::fabs(span - 1.0f) <= 1e-6f;

      if (!channel_is_unit) {
         unit_domain = false;
      }
   }

   int target = size < 48 ? 64 : size;
   bool grid_is_normalized = unit_domain && target == size;

   if (grid_is_normalized) {
      return grid;
   }

   float *dense = ps_lut_grid_allocate(target);

   if (dense == nullptr) {
      return grid;
   }

   for (int b = 0; b < target; b += 1) {
      for (int g = 0; g < target; g += 1) {
         for (int r = 0; r < target; r += 1) {
            float address[3] = {
               static_cast<float>(r) / static_cast<float>(target - 1),
               static_cast<float>(g) / static_cast<float>(target - 1),
               static_cast<float>(b) / static_cast<float>(target - 1),
            };

            for (int channel = 0; channel < 3; channel += 1) {
               float span = domain_max[channel] - domain_min[channel];
               address[channel] = (address[channel] - domain_min[channel]) / span;
            }

            long index = grid_index(r, g, b, target);
            ps_lut_grid_sample_tetrahedral(grid, size, address, &dense[index]);
         }
      }
   }

   std::free(grid);
   *output_size = target;

   return dense;
}
