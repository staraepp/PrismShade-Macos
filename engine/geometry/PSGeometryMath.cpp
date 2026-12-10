#include "PSGeometryMath.h"

static const unsigned long long kSnapshotFrames[] = {120, 600, 2400, 7200};

size_t ps_geometry_triangle_count(int primitive_type, size_t element_count) {
   const int triangle_list = 3;
   const int triangle_strip = 4;

   if (primitive_type == triangle_list) {
      return element_count / 3;
   }

   if (primitive_type == triangle_strip) {
      return element_count >= 3 ? element_count - 2 : 0;
   }

   return 0;
}

int ps_geometry_frame_is_snapshot(unsigned long long frame) {
   for (size_t index = 0; index < ps_geometry_snapshot_count(); index += 1) {
      if (kSnapshotFrames[index] == frame) {
         return 1;
      }
   }

   return 0;
}

size_t ps_geometry_snapshot_count(void) {
   return sizeof(kSnapshotFrames) / sizeof(kSnapshotFrames[0]);
}
