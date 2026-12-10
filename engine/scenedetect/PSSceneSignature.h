#pragma once

#include <stdbool.h>
#include <stddef.h>

typedef struct {
   bool has_depth;
   bool has_gradeable_target;
   bool has_scene_format;
   size_t color_width;
   size_t color_height;
   size_t drawable_width;
   size_t drawable_height;
} PSSceneSignature;

size_t ps_scene_signature_area_floor(size_t drawable_width, size_t drawable_height);
bool ps_scene_signature_matches(PSSceneSignature signature);
