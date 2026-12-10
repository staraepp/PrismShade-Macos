#pragma once

#import <Metal/Metal.h>

// A render target and the pipeline that writes into it agree on a pixel format without being
// able to see each other, and Metal only rejects a disagreement when the validation layer is
// active. Formats shared between the two sides are declared once, here.

// SSR linear view depth. A half's ULP reaches 1.0 unit around z = 1024 and 2.0 by z = 2048,
// which meets or exceeds the whole SSR thickness band, so hit acceptance past that range
// becomes a function of the quantisation grid rather than of the geometry. The march reads
// this dozens of times per pixel, so it stays a single channel at SSR render scale.
static const MTLPixelFormat kPSSSRDepthFormat = MTLPixelFormatR32Float;

// GI reads depth to weight a gather rather than to intersect a ray, so it has no thickness
// band to lose and keeps the narrower format.
static const MTLPixelFormat kPSGIDepthFormat = MTLPixelFormatR16Float;
