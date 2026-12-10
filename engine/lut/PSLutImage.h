#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ReShade-style tables stored as images: a horizontal strip, or a square
// atlas of tiles.
typedef struct {
   int size;
   int tiles_x;
   int format;
} PSLutImageLayout;

// Fills `layout` and returns 1 when the dimensions are a strip or an atlas
// of a 2 to PS_LUT_MAX grid; returns 0 otherwise.
int ps_lut_image_layout(size_t width, size_t height, PSLutImageLayout *layout);

// Reads an image of 8-bit red, green, blue and ignored fourth bytes, laid
// out as `layout` describes, into a grid from ps_lut_grid_allocate. Values
// are used as stored. Returns NULL when the grid cannot be allocated.
float *ps_lut_image_grid(const unsigned char *pixels, size_t width, size_t height, size_t row_bytes,
                         const PSLutImageLayout *layout);

#ifdef __cplusplus
}
#endif
