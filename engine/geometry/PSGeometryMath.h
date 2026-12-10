#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Primitive types use MTLPrimitiveType's numbering: 3 is a triangle list and 4 a
// triangle strip. Anything else contributes no triangles to a ray tracer.
size_t ps_geometry_triangle_count(int primitive_type, size_t element_count);

// The frames, counted from the first present the capture saw, at which a full draw
// list is recorded. They are spread over a session so the first one catches the
// home screen and the later ones catch a game, and a snapshot is a single frame so
// it costs almost nothing everywhere else.
int ps_geometry_frame_is_snapshot(unsigned long long frame);
size_t ps_geometry_snapshot_count(void);

#ifdef __cplusplus
}
#endif
