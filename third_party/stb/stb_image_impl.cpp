// Single translation unit for the stb image decoders, as ReShade builds them
// in deps/stb_impl.c, with every format ReShade accepts. Only decoding is
// compiled in.
#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_DDS_IMPLEMENTATION

#include "stb_image.h"
#include "stb_image_dds.h"

// ReShade resizes a source image to the texture's declared size with
// stb_image_resize's default filter.
#define STB_IMAGE_RESIZE_IMPLEMENTATION
#include "stb_image_resize2.h"
