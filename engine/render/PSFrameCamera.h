#pragma once

#include <stdbool.h>

// What is known about the camera of one frame. Every field is meaningless until valid is
// true, and a camera that could not be derived and checked stays invalid.
//
// View space has x to the right, y up and z along the view direction, the same space the
// screen-space effects reconstruct positions in. worldToView is a row-major 3x4: the rows
// are the view x, y and z axes, and the fourth column is the translation.
typedef struct {
   bool valid;
   float worldToView[12];
   float projectionX;
   float projectionY;
   float nearPlane;
   float verticalFovRadians;
   float aspect;
   float upInView[3];
} PSFrameCamera;
