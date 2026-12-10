#include "PSLutImage.h"

#include <cmath>

#include "PSLut.h"
#include "PSLutGrid.h"

int ps_lut_image_layout(size_t width, size_t height, PSLutImageLayout *layout) {
   int size = 0;
   int tiles_x = 0;
   int format = PS_LUT_FORMAT_NONE;

   if (width == height * height) {
      size = static_cast<int>(height);
      tiles_x = size;
      format = PS_LUT_FORMAT_PNG_STRIP;
   } else if (width == height) {
      // A square atlas holds T x T tiles of an S-grid, and a grid of S needs
      // S tiles, so S = T * T and the image is T^3 on a side.
      int tiles = static_cast<int>(std::cbrt(static_cast<double>(width)) + 0.5);
      size_t side = static_cast<size_t>(tiles);
      bool is_cube_side = tiles > 1 && side * side * side == width;

      if (is_cube_side) {
         size = tiles * tiles;
         tiles_x = tiles;
         format = PS_LUT_FORMAT_PNG_GRID;
      }
   }

   // An upper bound as well as a lower one: a strip whose height parses into a
   // grid of hundreds cubes the allocation, so reject it before treating the
   // layout as valid rather than trying to build a table from it.
   if (size < 2 || size > PS_LUT_MAX) {
      return 0;
   }

   layout->size = size;
   layout->tiles_x = tiles_x;
   layout->format = format;

   return 1;
}

// Blue selects the tile, left to right and then down; red runs across a
// tile and green down it.
float *ps_lut_image_grid(const unsigned char *pixels, size_t width, size_t height, size_t row_bytes,
                         const PSLutImageLayout *layout) {
   int size = layout->size;
   int tiles_x = layout->tiles_x;
   float *grid = ps_lut_grid_allocate(size);

   if (grid == nullptr) {
      return nullptr;
   }

   for (int b = 0; b < size; b += 1) {
      int tile_x = tiles_x > 0 ? (b % tiles_x) : b;
      int tile_y = tiles_x > 0 ? (b / tiles_x) : 0;

      for (int g = 0; g < size; g += 1) {
         for (int r = 0; r < size; r += 1) {
            size_t x = static_cast<size_t>(tile_x * size + r);
            size_t y = static_cast<size_t>(tile_y * size + g);

            if (x >= width || y >= height) {
               continue;
            }

            const unsigned char *texel = pixels + y * row_bytes + x * 4;
            long index = (static_cast<long>(b) * size * size + static_cast<long>(g) * size + r) * 3;

            grid[index + 0] = static_cast<float>(texel[0]) / 255.0f;
            grid[index + 1] = static_cast<float>(texel[1]) / 255.0f;
            grid[index + 2] = static_cast<float>(texel[2]) / 255.0f;
         }
      }
   }

   return grid;
}
