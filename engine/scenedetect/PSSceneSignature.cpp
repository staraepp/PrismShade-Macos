#include "PSSceneSignature.h"

#include <algorithm>

size_t ps_scene_signature_area_floor(size_t drawable_width, size_t drawable_height) {
   constexpr size_t kMinimumArea = 65536;
   constexpr size_t kMaximumArea = 250000;

   size_t drawable_area = drawable_width * drawable_height;

   if (drawable_area == 0) {
      return kMaximumArea;
   }

   size_t relative_floor = drawable_area / 12;

   return std::min(kMaximumArea, std::max(kMinimumArea, relative_floor));
}

bool ps_scene_signature_matches(PSSceneSignature signature) {
   size_t color_area = signature.color_width * signature.color_height;
   size_t floor_area = ps_scene_signature_area_floor(signature.drawable_width,
                                                     signature.drawable_height);
   bool is_large = color_area >= floor_area;

   return signature.has_depth && signature.has_gradeable_target &&
          signature.has_scene_format && is_large;
}
