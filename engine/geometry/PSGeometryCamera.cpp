#include "PSGeometryCamera.h"

#include <cmath>
#include <cstring>

namespace {

constexpr float kUnitTolerance = 2e-3f;
constexpr float kOrthogonalTolerance = 2e-3f;
constexpr float kMinimumProjection = 0.05f;
constexpr float kMaximumProjection = 200.0f;
constexpr float kMinimumNearPlane = 1e-3f;
constexpr float kMaximumNearPlane = 50.0f;
constexpr float kDepthRowResidual = 1e-5f;
constexpr float kMaximumTranslation = 1e7f;

float dot3(const float *left, const float *right) {
   return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

bool all_finite(const float *values, int count) {
   for (int index = 0; index < count; index++) {
      if (!std::isfinite(values[index])) {
         return false;
      }
   }

   return true;
}

}

PSGeometryCameraVerdict ps_geometry_camera_from_view_projection(const float view_projection[16],
                                                                PSFrameCamera *camera) {
   if (camera != nullptr) {
      std::memset(camera, 0, sizeof(*camera));
   }

   if (!all_finite(view_projection, 16)) {
      return PSGeometryCameraNotFinite;
   }

   const float *row0 = view_projection;
   const float *row1 = view_projection + 4;
   const float *row2 = view_projection + 8;
   const float *row3 = view_projection + 12;

   float projection_x = std::sqrt(dot3(row0, row0));
   float projection_y = std::sqrt(dot3(row1, row1));
   float depth_axis_length = std::sqrt(dot3(row3, row3));

   bool projection_in_range = projection_x >= kMinimumProjection && projection_x <= kMaximumProjection
      && projection_y >= kMinimumProjection && projection_y <= kMaximumProjection;

   if (!projection_in_range) {
      return PSGeometryCameraProjectionOutOfRange;
   }

   bool depth_axis_is_unit = std::fabs(depth_axis_length - 1.0f) <= kUnitTolerance;

   if (!depth_axis_is_unit) {
      return PSGeometryCameraRowsNotUnit;
   }

   float x_axis[4];
   float y_axis[4];
   float z_axis[4];

   for (int index = 0; index < 4; index++) {
      x_axis[index] = row0[index] / projection_x;
      y_axis[index] = row1[index] / projection_y;
      z_axis[index] = row3[index] / depth_axis_length;
   }

   bool axes_are_orthogonal = std::fabs(dot3(x_axis, y_axis)) <= kOrthogonalTolerance
      && std::fabs(dot3(x_axis, z_axis)) <= kOrthogonalTolerance
      && std::fabs(dot3(y_axis, z_axis)) <= kOrthogonalTolerance;

   if (!axes_are_orthogonal) {
      return PSGeometryCameraRowsNotOrthogonal;
   }

   bool translation_is_sane = std::fabs(x_axis[3]) <= kMaximumTranslation
      && std::fabs(y_axis[3]) <= kMaximumTranslation
      && std::fabs(z_axis[3]) <= kMaximumTranslation;

   if (!translation_is_sane) {
      return PSGeometryCameraRowsNotOrthogonal;
   }

   float depth_scale = dot3(row2, z_axis);
   float residual[3] = {
      row2[0] - depth_scale * z_axis[0],
      row2[1] - depth_scale * z_axis[1],
      row2[2] - depth_scale * z_axis[2],
   };
   float residual_length = std::sqrt(dot3(residual, residual));

   if (residual_length > kDepthRowResidual) {
      return PSGeometryCameraDepthRowInconsistent;
   }

   float near_plane = row2[3] - depth_scale * z_axis[3];
   bool near_in_range = near_plane >= kMinimumNearPlane && near_plane <= kMaximumNearPlane;

   if (!near_in_range) {
      return PSGeometryCameraNearPlaneOutOfRange;
   }

   if (camera != nullptr) {
      std::memcpy(camera->worldToView, x_axis, sizeof(x_axis));
      std::memcpy(camera->worldToView + 4, y_axis, sizeof(y_axis));
      std::memcpy(camera->worldToView + 8, z_axis, sizeof(z_axis));
      camera->projectionX = projection_x;
      camera->projectionY = projection_y;
      camera->nearPlane = near_plane;
      camera->verticalFovRadians = 2.0f * std::atan(1.0f / projection_y);
      camera->aspect = projection_y / projection_x;
      camera->upInView[0] = x_axis[1];
      camera->upInView[1] = y_axis[1];
      camera->upInView[2] = z_axis[1];
      camera->valid = true;
   }

   return PSGeometryCameraAccepted;
}

const char *ps_geometry_camera_verdict_name(PSGeometryCameraVerdict verdict) {
   switch (verdict) {
      case PSGeometryCameraAccepted: return "accepted";
      case PSGeometryCameraNotFinite: return "not finite";
      case PSGeometryCameraRowsNotUnit: return "depth row is not a unit axis";
      case PSGeometryCameraRowsNotOrthogonal: return "rows are not orthogonal axes";
      case PSGeometryCameraProjectionOutOfRange: return "projection scale out of range";
      case PSGeometryCameraNearPlaneOutOfRange: return "near plane out of range";
      case PSGeometryCameraDepthRowInconsistent: return "depth row does not match the w row";
   }

   return "unknown";
}

bool ps_geometry_camera_value_moved(float reported, float measured, float relative_tolerance) {
   bool measurement_is_usable = std::isfinite(measured);
   bool nothing_reported = !(reported > 0.0f);

   if (!measurement_is_usable || nothing_reported) {
      return true;
   }

   return std::fabs(measured - reported) > relative_tolerance * reported;
}

bool ps_geometry_object_transform_usable(const float transform[12]) {
   if (!all_finite(transform, 12)) {
      return false;
   }

   float translation_limit = kMaximumTranslation;

   bool translation_is_sane = std::fabs(transform[3]) <= translation_limit
      && std::fabs(transform[7]) <= translation_limit
      && std::fabs(transform[11]) <= translation_limit;

   if (!translation_is_sane) {
      return false;
   }

   float determinant = transform[0] * (transform[5] * transform[10] - transform[6] * transform[9])
      - transform[1] * (transform[4] * transform[10] - transform[6] * transform[8])
      + transform[2] * (transform[4] * transform[9] - transform[5] * transform[8]);

   return std::fabs(determinant) > 1e-12f;
}

bool ps_geometry_part_record_usable(const float record[PSGeometryPartRecordFloats]) {
   if (!all_finite(record, PSGeometryPartRecordFloats)) {
      return false;
   }

   constexpr float kRotationRowTolerance = 0.05f;
   constexpr float kMaximumPartSize = 1e5f;

   for (int row = 0; row < 3; row++) {
      float length = std::sqrt(dot3(record + row * 4, record + row * 4));

      if (std::fabs(length - 1.0f) > kRotationRowTolerance) {
         return false;
      }

      if (std::fabs(record[row * 4 + 3]) > kMaximumTranslation) {
         return false;
      }
   }

   const float *size = record + 12;

   for (int axis = 0; axis < 3; axis++) {
      if (!(size[axis] > 0.0f && size[axis] < kMaximumPartSize)) {
         return false;
      }
   }

   return true;
}

void ps_geometry_part_transform(const float record[PSGeometryPartRecordFloats], float out[12]) {
   const float *size = record + 12;

   for (int row = 0; row < 3; row++) {
      for (int column = 0; column < 3; column++) {
         out[row * 4 + column] = record[row * 4 + column] * size[column];
      }

      out[row * 4 + 3] = record[row * 4 + 3];
   }
}

void ps_geometry_transform_multiply(const float left[12], const float right[12], float out[12]) {
   float result[12];

   for (int row = 0; row < 3; row++) {
      for (int column = 0; column < 3; column++) {
         result[row * 4 + column] = left[row * 4 + 0] * right[0 * 4 + column]
            + left[row * 4 + 1] * right[1 * 4 + column]
            + left[row * 4 + 2] * right[2 * 4 + column];
      }

      result[row * 4 + 3] = left[row * 4 + 0] * right[3] + left[row * 4 + 1] * right[7]
         + left[row * 4 + 2] * right[11] + left[row * 4 + 3];
   }

   std::memcpy(out, result, sizeof(result));
}
