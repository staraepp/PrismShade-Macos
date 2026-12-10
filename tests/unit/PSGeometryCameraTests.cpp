#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

#include "PSGeometryCamera.h"

// Recovering a camera from the view-projection matrix a game's vertex shader uses. The
// fixture is the matrix decoded from the first capture inside Roblox (2026-10-06): a 70
// degree vertical field of view, a 0.1 near plane, a camera pitched 15 degrees down and 20
// studs from its focus. Everything runs on the CPU.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

bool near(float value, float expected, float tolerance) {
   return std::fabs(value - expected) <= tolerance;
}

constexpr float kPitch = 0.2617994f;
constexpr float kVerticalFov = 1.2217305f;
constexpr float kAspect = 1920.0f / 1018.0f;
constexpr float kNear = 0.1f;
constexpr float kDepthEpsilon = -1e-6f;

struct Fixture {
   float matrix[16];
   float x_axis[4];
   float y_axis[4];
   float z_axis[4];
   float projection_x;
   float projection_y;
};

Fixture make_fixture() {
   Fixture fixture = {};
   float sine = std::sin(kPitch);
   float cosine = std::cos(kPitch);

   float x_axis[4] = {1.0f, 0.0f, 0.0f, -3.279f};
   float y_axis[4] = {0.0f, cosine, -sine, -4.576f};
   float z_axis[4] = {0.0f, -sine, -cosine, 20.0f};

   std::memcpy(fixture.x_axis, x_axis, sizeof(x_axis));
   std::memcpy(fixture.y_axis, y_axis, sizeof(y_axis));
   std::memcpy(fixture.z_axis, z_axis, sizeof(z_axis));

   fixture.projection_y = 1.0f / std::tan(kVerticalFov * 0.5f);
   fixture.projection_x = fixture.projection_y / kAspect;

   for (int index = 0; index < 4; index++) {
      fixture.matrix[index] = fixture.projection_x * x_axis[index];
      fixture.matrix[4 + index] = fixture.projection_y * y_axis[index];
      fixture.matrix[8 + index] = kDepthEpsilon * z_axis[index] + (index == 3 ? kNear : 0.0f);
      fixture.matrix[12 + index] = z_axis[index];
   }

   return fixture;
}

void test_the_decoded_capture_is_accepted() {
   Fixture fixture = make_fixture();
   PSFrameCamera camera = {};
   PSGeometryCameraVerdict verdict = ps_geometry_camera_from_view_projection(fixture.matrix, &camera);

   expect(verdict == PSGeometryCameraAccepted, "the matrix decoded from the capture is accepted");
   expect(camera.valid, "an accepted matrix gives a valid camera");
   expect(near(camera.verticalFovRadians, kVerticalFov, 1e-4f), "the vertical field of view is 70 degrees");
   expect(near(camera.nearPlane, kNear, 1e-4f), "the near plane is 0.1");
   expect(near(camera.aspect, kAspect, 1e-4f), "the aspect ratio is the frame's");
   expect(near(camera.projectionX, fixture.projection_x, 1e-5f), "the horizontal projection scale is kept");

   for (int index = 0; index < 4; index++) {
      expect(near(camera.worldToView[index], fixture.x_axis[index], 1e-5f), "the view x row is kept");
      expect(near(camera.worldToView[4 + index], fixture.y_axis[index], 1e-5f), "the view y row is kept");
      expect(near(camera.worldToView[8 + index], fixture.z_axis[index], 1e-5f), "the view z row is kept");
   }

   expect(near(camera.upInView[0], 0.0f, 1e-5f) && near(camera.upInView[1], std::cos(kPitch), 1e-5f)
             && near(camera.upInView[2], -std::sin(kPitch), 1e-5f),
          "world up in view space follows the pitch");
}

void test_a_world_point_projects_where_the_capture_put_it() {
   Fixture fixture = make_fixture();
   PSFrameCamera camera = {};

   ps_geometry_camera_from_view_projection(fixture.matrix, &camera);

   float head[3] = {1.47f, 2.832f, -23.79f};
   float view[3];

   for (int row = 0; row < 3; row++) {
      const float *axis = camera.worldToView + row * 4;
      view[row] = axis[0] * head[0] + axis[1] * head[1] + axis[2] * head[2] + axis[3];
   }

   float ndc_x = camera.projectionX * view[0] / view[2];
   float ndc_y = camera.projectionY * view[1] / view[2];
   float pixel_x = (ndc_x * 0.5f + 0.5f) * 1920.0f;
   float pixel_y = (0.5f - ndc_y * 0.5f) * 1018.0f;

   expect(view[2] > 0.0f, "the head is in front of the camera");
   expect(near(pixel_x, 929.0f, 2.0f), "the head lands near the screen's horizontal centre");
   expect(near(pixel_y, 435.0f, 2.0f), "the head lands where the avatar's head was on screen");
}

void test_matrices_that_are_not_cameras_are_refused() {
   Fixture good = make_fixture();
   PSFrameCamera camera = {};

   float not_finite[16];
   std::memcpy(not_finite, good.matrix, sizeof(not_finite));
   not_finite[5] = NAN;
   expect(ps_geometry_camera_from_view_projection(not_finite, &camera) == PSGeometryCameraNotFinite,
          "a matrix with a NaN is refused");
   expect(!camera.valid, "a refused matrix leaves the camera invalid");

   float identity[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
   expect(ps_geometry_camera_from_view_projection(identity, &camera) != PSGeometryCameraAccepted,
          "the identity is not a camera");

   float zeros[16] = {};
   expect(ps_geometry_camera_from_view_projection(zeros, &camera) != PSGeometryCameraAccepted,
          "a zero matrix is not a camera");

   float shadow_pass[16] = {-0.003726f, -0.002859f, 0.0f, 0.0f, -0.00114f, 0.001485f, 0.004307f, 0.4914f,
                            0.001157f, -0.001508f, 0.0008263f, 0.5663f, 0.0f, 0.0f, 0.0f, 1.0f};
   expect(ps_geometry_camera_from_view_projection(shadow_pass, &camera) != PSGeometryCameraAccepted,
          "an orthographic shadow cascade is not taken for the camera");

   float skewed[16];
   std::memcpy(skewed, good.matrix, sizeof(skewed));
   skewed[1] += 0.4f;
   expect(ps_geometry_camera_from_view_projection(skewed, &camera) != PSGeometryCameraAccepted,
          "rows that are not orthogonal axes are refused");

   float wrong_w[16];
   std::memcpy(wrong_w, good.matrix, sizeof(wrong_w));
   for (int index = 0; index < 3; index++) {
      wrong_w[12 + index] *= 3.0f;
   }
   expect(ps_geometry_camera_from_view_projection(wrong_w, &camera) == PSGeometryCameraRowsNotUnit,
          "a w row that is not a unit axis is refused");

   float wrong_depth[16];
   std::memcpy(wrong_depth, good.matrix, sizeof(wrong_depth));
   wrong_depth[8] += 0.01f;
   expect(ps_geometry_camera_from_view_projection(wrong_depth, &camera) == PSGeometryCameraDepthRowInconsistent,
          "a depth row that is not the w row plus a near plane is refused");

   float wrong_near[16];
   std::memcpy(wrong_near, good.matrix, sizeof(wrong_near));
   wrong_near[11] = 5000.0f;
   expect(ps_geometry_camera_from_view_projection(wrong_near, &camera) == PSGeometryCameraNearPlaneOutOfRange,
          "an absurd near plane is refused");
}

void test_object_transforms() {
   float identity[12] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
   expect(ps_geometry_object_transform_usable(identity), "the identity transform is usable");

   float scaled[12] = {512, 0, 0, 10, 0, 4, 0, 2, 0, 0, 512, -7};
   expect(ps_geometry_object_transform_usable(scaled), "a large non-uniform scale is usable");

   float flat[12] = {1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0};
   expect(!ps_geometry_object_transform_usable(flat), "a transform with no volume is refused");

   float huge[12] = {1, 0, 0, 1e9f, 0, 1, 0, 0, 0, 0, 1, 0};
   expect(!ps_geometry_object_transform_usable(huge), "a translation of a billion studs is refused");

   float broken[12] = {1, 0, 0, NAN, 0, 1, 0, 0, 0, 0, 1, 0};
   expect(!ps_geometry_object_transform_usable(broken), "a transform with a NaN is refused");
}

void test_transform_multiply() {
   float view[12] = {0, 1, 0, 5, 1, 0, 0, 6, 0, 0, 1, 7};
   float object[12] = {2, 0, 0, 1, 0, 3, 0, 2, 0, 0, 4, 3};
   float combined[12];

   ps_geometry_transform_multiply(view, object, combined);

   float local[3] = {1.0f, 1.0f, 1.0f};
   float world[3];
   float expected[3];

   for (int row = 0; row < 3; row++) {
      world[row] = object[row * 4] * local[0] + object[row * 4 + 1] * local[1] + object[row * 4 + 2] * local[2]
                   + object[row * 4 + 3];
   }

   for (int row = 0; row < 3; row++) {
      expected[row] = view[row * 4] * world[0] + view[row * 4 + 1] * world[1] + view[row * 4 + 2] * world[2]
                      + view[row * 4 + 3];
   }

   for (int row = 0; row < 3; row++) {
      float actual = combined[row * 4] * local[0] + combined[row * 4 + 1] * local[1]
                     + combined[row * 4 + 2] * local[2] + combined[row * 4 + 3];

      expect(near(actual, expected[row], 1e-4f), "a combined transform equals applying the two in turn");
   }

   float in_place[12];
   std::memcpy(in_place, object, sizeof(in_place));
   ps_geometry_transform_multiply(view, in_place, in_place);

   expect(near(in_place[3], combined[3], 1e-5f) && near(in_place[11], combined[11], 1e-5f),
          "the product may be written over its right operand");
}

void make_part_record(float record[PSGeometryPartRecordFloats]) {
   std::memset(record, 0, PSGeometryPartRecordFloats * sizeof(float));

   // A part turned a quarter about the up axis: rows of the rotation, then translation, size, color.
   record[0] = 0.0f;
   record[1] = 0.0f;
   record[2] = 1.0f;
   record[3] = 12.0f;
   record[5] = 1.0f;
   record[7] = 3.0f;
   record[8] = -1.0f;
   record[11] = -40.0f;
   record[12] = 4.0f;
   record[13] = 0.5f;
   record[14] = 8.0f;
   record[16] = 0.3f;
   record[17] = 0.5f;
   record[18] = 0.7f;
   record[19] = 1.0f;
}

void test_part_records() {
   float record[PSGeometryPartRecordFloats];

   make_part_record(record);
   expect(ps_geometry_part_record_usable(record), "a rotated, scaled part is usable");

   float transform[12];

   ps_geometry_part_transform(record, transform);

   // Column k of the rotation scaled by size k: a unit cube corner (1, 1, 1) lands on the part's corner.
   float local[3] = {1.0f, 1.0f, 1.0f};
   float world[3];

   for (int row = 0; row < 3; row++) {
      world[row] = transform[row * 4] * local[0] + transform[row * 4 + 1] * local[1]
         + transform[row * 4 + 2] * local[2] + transform[row * 4 + 3];
   }

   expect(near(world[0], 8.0f + 12.0f, 1e-5f), "the first row picks the z extent and adds the translation");
   expect(near(world[1], 0.5f + 3.0f, 1e-5f), "the second row picks the y extent");
   expect(near(world[2], -4.0f - 40.0f, 1e-5f), "the third row picks the x extent, turned");

   float broken[PSGeometryPartRecordFloats];

   make_part_record(broken);
   broken[0] = 0.0f;
   broken[1] = 0.0f;
   broken[2] = 0.0f;
   expect(!ps_geometry_part_record_usable(broken), "a row with no rotation is refused");

   make_part_record(broken);
   broken[13] = 0.0f;
   expect(!ps_geometry_part_record_usable(broken), "a part with no thickness is refused");

   make_part_record(broken);
   broken[12] = 1.0e6f;
   expect(!ps_geometry_part_record_usable(broken), "an absurd size is refused");

   make_part_record(broken);
   broken[27] = std::nanf("");
   expect(!ps_geometry_part_record_usable(broken), "a NaN anywhere in the record is refused");

   make_part_record(broken);
   broken[7] = 5.0e8f;
   expect(!ps_geometry_part_record_usable(broken), "a translation a million times past the world is refused");

   float zeros[PSGeometryPartRecordFloats] = {0};

   expect(!ps_geometry_part_record_usable(zeros), "a table slot the game never wrote is refused");
}

// The recovery must not be tuned to Roblox's default camera: games set their own field of view,
// and the near plane and the window's aspect ratio vary. Each case builds the matrix a reversed-depth
// perspective projection times a rigid view gives, with the view turned about all three axes and
// the camera far from the origin, and asks for the same numbers back.
struct CameraCase {
   float vertical_fov_degrees;
   float near_plane;
   float aspect;
   float yaw;
   float pitch;
   float roll;
};

void build_view_projection(const CameraCase &camera_case, float matrix[16]) {
   const float degrees_to_radians = 3.14159265f / 180.0f;
   float projection_y = 1.0f / std::tan(camera_case.vertical_fov_degrees * degrees_to_radians * 0.5f);
   float projection_x = projection_y / camera_case.aspect;

   float cy = std::cos(camera_case.yaw);
   float sy = std::sin(camera_case.yaw);
   float cp = std::cos(camera_case.pitch);
   float sp = std::sin(camera_case.pitch);
   float cr = std::cos(camera_case.roll);
   float sr = std::sin(camera_case.roll);

   // rows of Rz(roll) * Rx(pitch) * Ry(yaw)
   float x_axis[4] = {cr * cy + sr * sp * sy, sr * cp, -cr * sy + sr * sp * cy, 137.5f};
   float y_axis[4] = {-sr * cy + cr * sp * sy, cr * cp, sr * sy + cr * sp * cy, -22.25f};
   float z_axis[4] = {cp * sy, -sp, cp * cy, 640.0f};

   for (int index = 0; index < 4; index++) {
      matrix[index] = projection_x * x_axis[index];
      matrix[4 + index] = projection_y * y_axis[index];
      matrix[8 + index] = kDepthEpsilon * z_axis[index] + (index == 3 ? camera_case.near_plane : 0.0f);
      matrix[12 + index] = z_axis[index];
   }
}

void test_other_fields_of_view_and_near_planes_round_trip() {
   const CameraCase cases[] = {
      {70.0f, 0.1f, 1920.0f / 1018.0f, 0.3f, 0.2f, 0.0f},
      {20.0f, 0.1f, 16.0f / 9.0f, 1.0f, -0.4f, 0.1f},
      {45.0f, 0.05f, 4.0f / 3.0f, -2.0f, 0.9f, -0.2f},
      {90.0f, 0.5f, 21.0f / 9.0f, 2.8f, -1.2f, 0.0f},
      {110.0f, 1.0f, 1.0f, -0.7f, 0.0f, 0.5f},
      {120.0f, 0.25f, 16.0f / 10.0f, 3.1f, 1.4f, -0.5f},
   };

   for (const CameraCase &camera_case : cases) {
      float matrix[16];
      PSFrameCamera camera = {};

      build_view_projection(camera_case, matrix);

      std::string label = " (fov " + std::to_string(static_cast<int>(camera_case.vertical_fov_degrees)) + ", near "
                          + std::to_string(camera_case.near_plane) + ")";

      expect(ps_geometry_camera_from_view_projection(matrix, &camera) == PSGeometryCameraAccepted,
             "a rotated camera is accepted" + label);
      expect(near(camera.verticalFovRadians * (180.0f / 3.14159265f), camera_case.vertical_fov_degrees, 0.01f),
             "the field of view comes back" + label);
      expect(near(camera.nearPlane, camera_case.near_plane, camera_case.near_plane * 2e-3f),
             "the near plane comes back" + label);
      expect(near(camera.aspect, camera_case.aspect, camera_case.aspect * 1e-3f), "the aspect ratio comes back" + label);
   }
}

void test_a_camera_value_is_reported_again_only_when_it_moves() {
   expect(ps_geometry_camera_value_moved(0.0f, 0.1f, 0.01f), "the first measurement is always reported");
   expect(!ps_geometry_camera_value_moved(0.1f, 0.1f, 0.01f), "an unchanged value is not reported again");
   expect(!ps_geometry_camera_value_moved(0.1f, 0.1005f, 0.01f), "a change under the tolerance is not reported");
   expect(ps_geometry_camera_value_moved(0.1f, 0.103f, 0.01f), "a change over the tolerance is reported");
   expect(ps_geometry_camera_value_moved(0.1f, 0.097f, 0.01f), "a drop over the tolerance is reported");
   expect(ps_geometry_camera_value_moved(0.1f, std::nanf(""), 0.01f), "a NaN measurement is reported");
   expect(ps_geometry_camera_value_moved(0.1f, -1.0f, 0.01f), "a negative measurement is reported");
}

}

int main() {
   test_a_camera_value_is_reported_again_only_when_it_moves();
   test_other_fields_of_view_and_near_planes_round_trip();
   test_part_records();
   test_the_decoded_capture_is_accepted();
   test_a_world_point_projects_where_the_capture_put_it();
   test_matrices_that_are_not_cameras_are_refused();
   test_object_transforms();
   test_transform_multiply();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d geometry camera test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade geometry camera tests passed\n");

   return 0;
}
