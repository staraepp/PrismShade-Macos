#pragma once

#include <stdbool.h>

#include "PSFrameCamera.h"

#ifdef __cplusplus
extern "C" {
#endif

// One part in the game's instance table, read off the high-performance repository's decoder and
// its in-game run: a row-major 3x4 transform whose three rotation rows are unit length and whose
// fourth column is the translation (floats 0-11), the part size (12-14), and the color and alpha
// (16-19). Floats 20-27 are not decoded.
enum {
   PSGeometryPartRecordFloats = 28,
   PSGeometryPartRecordBytes = PSGeometryPartRecordFloats * 4,
   PSGeometryPartColorOffset = 16,
   PSGeometryPartAlphaOffset = 19,
};

// Reasons a view-projection matrix is refused, for the diagnostics.
typedef enum {
   PSGeometryCameraAccepted = 0,
   PSGeometryCameraNotFinite,
   PSGeometryCameraRowsNotUnit,
   PSGeometryCameraRowsNotOrthogonal,
   PSGeometryCameraProjectionOutOfRange,
   PSGeometryCameraNearPlaneOutOfRange,
   PSGeometryCameraDepthRowInconsistent,
} PSGeometryCameraVerdict;

// Takes the row-major 4x4 matrix the game's vertex shader multiplies a world position by,
// and recovers the camera from it when its rows have the structure of a reversed-depth
// perspective projection times a rigid view: x and y rows scaled by the projection, a depth
// row made of the view's z row and the near plane, and a w row equal to the view's z row.
// Anything else is refused, so a constant buffer that is not a camera never becomes one.
PSGeometryCameraVerdict ps_geometry_camera_from_view_projection(const float view_projection[16],
                                                                PSFrameCamera *camera);

const char *ps_geometry_camera_verdict_name(PSGeometryCameraVerdict verdict);

// Whether a measured camera value has moved far enough from the one last reported, as a fraction
// of the reported value, to be reported again. Nothing reported yet (a value of zero or less)
// counts as moved, and so does a measurement that is not finite.
bool ps_geometry_camera_value_moved(float reported, float measured, float relative_tolerance);

// A row-major 3x4 object-to-world transform with finite values and a usable determinant.
bool ps_geometry_object_transform_usable(const float transform[12]);

// Whether a record's rotation rows, size, translation and color are finite and in range. A table
// slot the game has not written, or a buffer that is not the table, fails.
bool ps_geometry_part_record_usable(const float record[PSGeometryPartRecordFloats]);

// The part's object-to-world transform, row-major 3x4: the rotation with each column scaled by
// the part size, then the translation. The meshes the parts draw are unit-sized.
void ps_geometry_part_transform(const float record[PSGeometryPartRecordFloats], float out[12]);

// transform = left * right, both row-major 3x4 affine transforms (right applied first).
void ps_geometry_transform_multiply(const float left[12], const float right[12], float out[12]);

#ifdef __cplusplus
}
#endif
