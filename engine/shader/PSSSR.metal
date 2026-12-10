struct SSRTraceOut {
   float4 radiance [[color(0)]];
   float4 metadata [[color(1)]];
};

struct SSRResolveOut {
   float4 radiance [[color(0)]];
   float4 metadata [[color(1)]];
};

// Closest approach, measured in thickness bands, past which a ray that never
// registered a depth crossing stops contributing any coverage at all. One band
// is the same tolerance the refined crossing is accepted under, so the soft
// path captures exactly the rays the hit test would have taken had the grid
// resolved their crossing.
constant float kSSRMissCaptureRatio = 1.0;

// Coverage at or below which a pixel counts as a hole rather than a weak
// reflection, and is eligible to borrow from its neighbours.
constant float kSSRHoleCoverage = 0.02;

// Smallest share of the roughness width a reflection keeps where it meets the
// surface. Contact hardening drives the width toward this rather than to zero,
// because the trace is noisiest on the short rays and removing the filter
// entirely there trades a soft contact for a shimmering one.
constant float kSSRContactFloor = 0.15;

// A reflected ray that travels back toward the camera is not useless. The span
// builder already clamps one at the near plane, and the self-hit rejection in
// the walk covers what a blanket cutoff was really guarding against, so such a
// ray still finds anything standing between its surface and the camera - the
// pillar in front of you reflecting in the floor at your feet needs exactly
// that ray. What it cannot find is geometry behind the camera, and that is the
// only thing worth fading for.
//
// The window is in view space z, and for a horizontal floor under a camera
// pitched down by phi the reflected ray along the view axis has
// ray.z = cos(2 phi). The window this replaced ran from -0.15 to 0.1, which put
// full strength at 42 degrees of pitch, 65 percent at 45, and nothing at all by
// 49 - so looking down at a floor from any ordinary third person angle deleted
// the reflections outright. These values hold full strength to about 62 degrees
// and close at about 81, where the ray really is pointing behind the camera and
// there is nothing left on screen to find.
constant float kSSRTowardCameraFadeStart = -0.95;
constant float kSSRTowardCameraFadeEnd = -0.55;

static inline float2 ssr_uv_from_view(float3 view_pos, float2 proj_scale) {
   float2 ndc = view_pos.xy / (proj_scale * max(view_pos.z, 1e-4));
   ndc.y = -ndc.y;
   return ndc * 0.5 + 0.5;
}

static inline float ssr_axis_boundary_travel(float boundary_uv, bool y_axis,
                                             float3 origin, float3 ray, float2 proj_scale,
                                             float current_travel) {
   float ndc = y_axis ? 1.0 - boundary_uv * 2.0 : boundary_uv * 2.0 - 1.0;
   float origin_axis = y_axis ? origin.y : origin.x;
   float ray_axis = y_axis ? ray.y : ray.x;
   float projection = y_axis ? proj_scale.y : proj_scale.x;
   float denominator = ray_axis - ndc * projection * ray.z;
   bool has_solution = abs(denominator) > 1e-6;

   if (!has_solution) {
      return 1e20;
   }

   float candidate = (ndc * projection * origin.z - origin_axis) / denominator;
   bool moves_forward = candidate >= current_travel - 1e-5;

   return moves_forward ? max(candidate, current_travel) : 1e20;
}

static inline float ssr_next_cell_boundary_travel(texture2d<float> depth_pyr, float2 uv,
                                                  float3 origin, float3 ray, float2 proj_scale,
                                                  int mip, float current_travel) {
   uint level = uint(max(mip, 0));
   float2 mip_size = float2(max(depth_pyr.get_width(level), 1u),
                            max(depth_pyr.get_height(level), 1u));
   float2 projected_movement = float2(ray.x * origin.z - origin.x * ray.z,
                                      origin.y * ray.z - ray.y * origin.z);
   float2 direction = sign(projected_movement);
   float2 cell = floor(uv * mip_size);
   float2 boundary_index = cell + select(float2(0.0), float2(1.0), direction > 0.0);
   float2 boundary_uv = clamp(boundary_index / mip_size, 0.0, 1.0);

   float x_travel = direction.x == 0.0
      ? 1e20
      : ssr_axis_boundary_travel(boundary_uv.x, false, origin, ray, proj_scale, current_travel);
   float y_travel = direction.y == 0.0
      ? 1e20
      : ssr_axis_boundary_travel(boundary_uv.y, true, origin, ray, proj_scale, current_travel);

   return min(x_travel, y_travel);
}

static inline float2 ssr_oct_encode(float3 normal) {
   normal /= abs(normal.x) + abs(normal.y) + abs(normal.z) + 1e-6;
   float2 encoded = normal.xy;

   if (normal.z < 0.0) {
      encoded = (1.0 - abs(encoded.yx)) * select(float2(-1.0), float2(1.0), encoded >= 0.0);
   }

   return encoded * 0.5 + 0.5;
}

static inline float3 ssr_oct_decode(float2 encoded) {
   float2 value = encoded * 2.0 - 1.0;
   float3 normal = float3(value, 1.0 - abs(value.x) - abs(value.y));

   if (normal.z < 0.0) {
      normal.xy = (1.0 - abs(normal.yx)) * select(float2(-1.0), float2(1.0), normal.xy >= 0.0);
   }

   return normalize(normal);
}

static inline float ssr_gloss_mask(float3 color, constant PSParams &p) {
   float perceptual_luma = sqrt(max(luminance(color), 0.0));
   float softness = max(p.ssrGlossSoftness, 1e-3);
   float gloss_key = 1.0 - smoothstep(p.ssrGlossThresh, p.ssrGlossThresh + softness, perceptual_luma);

   return mix(1.0, gloss_key, saturate(p.ssrGlossLuma));
}

// What the trace decided about a pixel, kept in the metadata's w for the ray pass that may
// follow: the pixel is not a reflective surface, it is one and the march found no usable hit
// (including rays the march cannot follow, such as those pointing back at the camera), or it
// is one and the march resolved it.
constant float kSSRStatusIneligible = 1.0;
constant float kSSRStatusUnresolved = 2.0;
constant float kSSRStatusResolved = 3.0;

// A hit weaker than this leaves the pixel open to the ray pass.
constant float kSSRResolvedConfidence = 0.35;

static inline SSRTraceOut ssr_trace_output(float3 color, float confidence,
                                           float3 normal, float hit_z, float status) {
   SSRTraceOut output;
   output.radiance = float4(color, confidence);
   output.metadata = float4(ssr_oct_encode(normal), hit_z, status);
   return output;
}

static inline float ssr_depth_hiz(texture2d<float> depth_pyr, float2 uv, int mip) {
   return depth_pyr.sample(g_point_mip_sampler, saturate(uv), level(float(mip))).r;
}

static inline float3 ssr_depth_position_at(texture2d<float> depth_pyr, float2 uv, float2 proj_scale) {
   return ao_view_position(uv, ssr_depth_point(depth_pyr, uv), proj_scale);
}

// The same closer-neighbour reconstruction the AO chain uses, fed from the
// SSR depth pyramid instead of a pack alpha.
static inline float3 ssr_reconstruct_normal(texture2d<float> depth_pyr, float2 uv, float2 texel,
                                            float3 center, float2 proj_scale) {
   float3 left = ssr_depth_position_at(depth_pyr, uv - float2(texel.x, 0.0), proj_scale);
   float3 right = ssr_depth_position_at(depth_pyr, uv + float2(texel.x, 0.0), proj_scale);
   float3 up = ssr_depth_position_at(depth_pyr, uv - float2(0.0, texel.y), proj_scale);
   float3 down = ssr_depth_position_at(depth_pyr, uv + float2(0.0, texel.y), proj_scale);

   float max_edge = max(center.z * 0.15, 0.3);
   float3 horizontal = abs(left.z - center.z) < abs(right.z - center.z) ? center - left : right - center;
   if (min(abs(left.z - center.z), abs(right.z - center.z)) > max_edge) {
      horizontal = float3(proj_scale.x * center.z * texel.x * 2.0, 0.0, 0.0);
   }

   float3 vertical = abs(up.z - center.z) < abs(down.z - center.z) ? center - up : down - center;
   if (min(abs(up.z - center.z), abs(down.z - center.z)) > max_edge) {
      vertical = float3(0.0, proj_scale.y * center.z * texel.y * 2.0, 0.0);
   }

   return normalize(cross(horizontal, vertical));
}

// Travel is view-space distance along the ray; s is the normalised position
// along the ray's projected screen segment. A straight view-space ray projects
// to a straight screen segment whose reciprocal depth is linear in s, so the
// two parameterisations convert through 1/z exactly. Marching in s is what
// keeps the step footprint constant on screen at any distance and any render
// scale: a hit position must not depend on the texel grid it was found on.
struct SSRRaySpan {
   float2 origin_uv;
   float2 end_uv;
   float origin_inv_z;
   float end_inv_z;
   float end_travel;
   bool valid;
};

static inline float ssr_screen_exit_travel(float3 origin, float3 ray, float2 proj_scale) {
   float2 projected_movement = float2(ray.x * origin.z - origin.x * ray.z,
                                      origin.y * ray.z - ray.y * origin.z);

   float x_exit = projected_movement.x == 0.0
      ? 1e20
      : ssr_axis_boundary_travel(projected_movement.x > 0.0 ? 1.0 : 0.0, false,
                                 origin, ray, proj_scale, 0.0);
   float y_exit = projected_movement.y == 0.0
      ? 1e20
      : ssr_axis_boundary_travel(projected_movement.y > 0.0 ? 1.0 : 0.0, true,
                                 origin, ray, proj_scale, 0.0);

   return min(x_exit, y_exit);
}

static inline SSRRaySpan ssr_build_span(float3 origin, float3 ray, float2 proj_scale,
                                        float near_plane, float max_distance) {
   float near_limit = 1e20;
   bool recedes_toward_camera = ray.z < -1e-6;

   if (recedes_toward_camera) {
      near_limit = (near_plane - origin.z) / ray.z;
   }

   float screen_limit = ssr_screen_exit_travel(origin, ray, proj_scale);
   float end_travel = min(max_distance, min(near_limit, screen_limit));

   SSRRaySpan span;
   span.valid = end_travel > 1e-4;
   span.end_travel = max(end_travel, 1e-4);

   float3 end_position = origin + ray * span.end_travel;

   span.origin_uv = ssr_uv_from_view(origin, proj_scale);
   span.end_uv = ssr_uv_from_view(end_position, proj_scale);
   span.origin_inv_z = 1.0 / max(origin.z, near_plane);
   span.end_inv_z = 1.0 / max(end_position.z, near_plane);

   return span;
}

static inline float2 ssr_span_uv(SSRRaySpan span, float s) {
   return mix(span.origin_uv, span.end_uv, s);
}

static inline float ssr_span_z(SSRRaySpan span, float s) {
   return 1.0 / max(mix(span.origin_inv_z, span.end_inv_z, s), 1e-6);
}

static inline float ssr_span_travel(SSRRaySpan span, float3 origin, float3 ray, float s) {
   bool depth_varies = abs(ray.z) > 1e-6;

   if (!depth_varies) {
      return s * span.end_travel;
   }

   return (ssr_span_z(span, s) - origin.z) / ray.z;
}

static inline float ssr_span_position(SSRRaySpan span, float3 origin, float3 ray,
                                      float near_plane, float travel) {
   bool depth_varies = abs(ray.z) > 1e-6;
   float linear_fraction = travel / max(span.end_travel, 1e-6);

   if (!depth_varies) {
      return linear_fraction;
   }

   float inv_z = 1.0 / max(origin.z + ray.z * travel, near_plane);
   float span_gap = span.end_inv_z - span.origin_inv_z;
   bool gap_usable = abs(span_gap) > 1e-9;

   return gap_usable ? (inv_z - span.origin_inv_z) / span_gap : linear_fraction;
}

// s at which the ray reaches a given view depth. Reciprocal depth is affine in
// s for the perspective projection of a straight line, so this is exact and
// removes the need to bisect towards a crossing.
static inline float ssr_span_s_at_depth(SSRRaySpan span, float z) {
   float target = 1.0 / max(z, 1e-6);
   float gap = span.end_inv_z - span.origin_inv_z;
   bool resolvable = abs(gap) > 1e-9;

   return resolvable ? saturate((target - span.origin_inv_z) / gap) : 0.0;
}

// Screen position is affine in s, so the ray is a straight line in texel space
// and the cells it crosses can be walked in order, one axis at a time. Only the
// crossing parameters are carried: t_max is the s at which the next boundary on
// each axis is met, t_delta the s spent crossing one whole cell on that axis.
// Advancing the nearer axis by its own delta cannot skip a cell, which a step
// that recomputes the cell from a nudged position can and does at corners.
struct SSRCellWalk {
   float2 t_max;
   float2 t_delta;
};

static inline float2 ssr_mip_size(texture2d<float> depth_pyr, int mip) {
   uint level = uint(max(mip, 0));

   return float2(max(depth_pyr.get_width(level), 1u),
                 max(depth_pyr.get_height(level), 1u));
}

static inline SSRCellWalk ssr_walk_begin(SSRRaySpan span, float2 size, float s) {
   float2 origin_px = span.origin_uv * size;
   float2 move_px = (span.end_uv - span.origin_uv) * size;

   // Every advance lands exactly on a boundary, which is ambiguous between the
   // cell being left and the one being entered. Nudging along the direction of
   // travel resolves it towards the one being entered; a thousandth of a texel
   // is far too small to step over anything.
   float2 here = origin_px + move_px * s + sign(move_px) * 1e-3;

   SSRCellWalk walk;

   for (int axis = 0; axis < 2; axis++) {
      float move = move_px[axis];
      bool travels = abs(move) > 1e-9;
      float boundary = floor(here[axis]) + (move > 0.0 ? 1.0 : 0.0);

      walk.t_max[axis] = travels ? (boundary - origin_px[axis]) / move : 1e20;
      walk.t_delta[axis] = travels ? abs(1.0 / move) : 1e20;
   }

   return walk;
}

static inline float ssr_walk_exit(SSRCellWalk walk) {
   return min(min(walk.t_max.x, walk.t_max.y), 1.0);
}

static inline float ssr_walk_advance(thread SSRCellWalk &walk) {
   int axis = walk.t_max.x < walk.t_max.y ? 0 : 1;
   float reached = walk.t_max[axis];

   walk.t_max[axis] += walk.t_delta[axis];

   return min(reached, 1.0);
}

fragment SSRTraceOut prismshade_ssr_trace(VertexOut in [[stage_in]],
                                       texture2d<float> prepared [[texture(0)]],
                                       texture2d<float> depth_pyr [[texture(1)]],
                                       constant PSParams &p [[buffer(0)]]) {
   float2 target_size = float2(prepared.get_width(), prepared.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));
   float aspect = target_size.x / max(target_size.y, 1.0);

   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   float2 proj_scale = ao_projection_scale(p.aoFov, aspect);

   float4 receiver = prepared.sample(g_point_sampler, in.uv);

   // The receiver depth comes from the same pyramid every other depth read in
   // this trace uses. Taking it from the pack alpha instead compares a value
   // rounded in one texture against values rounded in another.
   float center_z = ssr_depth_point(depth_pyr, in.uv);
   bool is_sky = center_z >= far_plane * 0.999;

   if (is_sky) {
      return ssr_trace_output(float3(0.0), 0.0, float3(0.0, 0.0, 1.0), far_plane, kSSRStatusIneligible);
   }

   float3 origin = ao_view_position(in.uv, center_z, proj_scale);
   float3 normal = ssr_reconstruct_normal(depth_pyr, in.uv, texel, origin, proj_scale);
   bool raw_trace = int(round(p.ssrDebugView)) == 3;
   float surface_mask = ssr_gloss_mask(receiver.rgb, p);
   bool surface_rejected = !raw_trace && surface_mask <= 0.002;

   if (surface_rejected) {
      return ssr_trace_output(float3(0.0), 0.0, normal, far_plane, kSSRStatusIneligible);
   }

   float3 view_dir = normalize(origin);
   float3 ray = reflect(view_dir, normal);
   float origin_bias = max(p.ssrOriginBiasBase, 0.0) + center_z * max(p.ssrOriginBiasScale, 0.0);
   origin += normal * origin_bias;

   float toward_camera_fade = smoothstep(kSSRTowardCameraFadeStart,
                                         kSSRTowardCameraFadeEnd, ray.z);

   if (!raw_trace && toward_camera_fade <= 0.001) {
      return ssr_trace_output(float3(0.0), 0.0, normal, far_plane, kSSRStatusUnresolved);
   }

   // The slider counted samples along the span; it now buys walk iterations,
   // which are spent on level changes as well as on cells. A sample count and an
   // iteration count are not the same quantity: forty samples always reached the
   // end of the span, coarsely, while forty iterations may not reach it at all.
   // The presets set this as low as 32, and the reflections that need the most
   // iterations are the ones furthest from the object being reflected, so a
   // budget that runs out does not fade the reflection evenly - it removes the
   // far half and leaves the image collapsed against the surface.
   //
   // The budget only binds for rays that neither hit nor leave the view, so
   // raising it costs far less than the numbers suggest; most rays finish long
   // before it. That is an argument, not a measurement, and it is the reason the
   // floor below is no higher than it needs to be: if the claim is wrong, the
   // slider has to be able to prove it.
   //
   // The floor was 192 for a while, which was high enough to swallow the entire
   // bottom quarter of the slider - every setting from four steps to twenty-four
   // produced the same budget, so a machine that could not afford reflections
   // had no way to buy anything back. It protected no preset either, since the
   // cheapest preset asks for thirty-two steps and clears the floor on its own.
   // Sixty-four keeps a short ray able to cross a few cells and change level,
   // and binds only below eight steps.
   int budget = clamp(int(round(p.ssrSteps)) * 8, 64, 768);
   float max_distance = max(p.ssrDistance, 1.0);
   float thickness_max = max(p.ssrThicknessMax, 0.05);
   float thickness_base = clamp(p.ssrThickness, 0.05, thickness_max);
   float thickness_slope = max(p.ssrThicknessSlope, 0.0);

   SSRRaySpan span = ssr_build_span(origin, ray, proj_scale, near_plane, max_distance);

   if (!span.valid) {
      return ssr_trace_output(float3(0.0), 0.0, normal, far_plane, kSSRStatusUnresolved);
   }

   // The crossing is resolved against mip 0; the coarse levels exist so the walk
   // can pass over regions that provably hold no surface. ssrMostDetailedMip,
   // ssrJitter, ssrJitterFrames and ssrRefineSteps are retained by the
   // append-only ABI and no longer read: the first three set the phase of a
   // fixed sample grid and the last refined towards a crossing, and a walk that
   // visits every cell and solves the crossing exactly has neither.
   int maximum_mip = max(int(depth_pyr.get_num_mip_levels()) - 1, 0);
   bool skip_empty_space = p.ssrTraversalMode > 0.5 && maximum_mip > 0;

   // A fixed count of samples spread over a span whose screen length is decided
   // by where the ray leaves the view can leave tens of texels between samples,
   // and geometry thinner than that falls between them. Whether it is caught is
   // then a question of sample phase, which drifts smoothly from pixel to pixel
   // and terraces the reflection. Walking cells removes the question: the depth
   // under one cell is a single value, so the test is whether the ray's depth
   // crosses it anywhere inside that cell.
   int coarsest_mip = skip_empty_space ? maximum_mip : 0;
   int mip = coarsest_mip;
   SSRCellWalk walk = ssr_walk_begin(span, ssr_mip_size(depth_pyr, mip), 0.0);

   float s = 0.0;

   float2 hit_uv = float2(0.0);
   float hit_z = far_plane;
   float hit_travel = span.end_travel;
   float hit_band_confidence = 0.0;
   bool hit = false;

   // Closest approach to any surface, in units of the thickness band and with no
   // regard to which side the ray passed on. It carries partial coverage where a
   // hit cannot: it grows continuously as a ray slides past an edge, so an
   // outline ramps instead of deciding.
   float best_miss_ratio = 1e6;
   float best_miss_travel = span.end_travel;
   float2 best_miss_uv = float2(0.0);

   // A ray leaves its own surface close to it, and closeness to a surface is
   // what both partial coverage and the hit test are scored on, so neither may
   // count until the ray has been clearly in front of the scene at least once.
   // Without it every pixel reflects the geometry it started from.
   bool separated = false;

   bool finished = false;

   // Each iteration either descends one level or advances one whole cell, and
   // the level count is bounded, so the walk always makes progress.
   for (int iteration = 0; iteration < budget && !finished && !hit; iteration++) {
      float s_exit = ssr_walk_exit(walk);
      float2 cell_uv = ssr_span_uv(span, (s + s_exit) * 0.5);
      float z_enter = ssr_span_z(span, s);
      float z_exit = ssr_span_z(span, s_exit);
      float cell_travel = ssr_span_travel(span, origin, ray, s_exit);
      float cell_band = min(thickness_base + cell_travel * thickness_slope, thickness_max);

      if (mip > 0) {
         // A coarse texel carries the nearest depth over its whole region, so a
         // ray in front of that for the entire cell cannot meet anything inside
         // it. This was once widened by the capture window so that cells the ray
         // merely passed near were walked at mip 0 for the partial-coverage
         // measure. That spent a large part of the iteration budget on descents
         // that found nothing, and the budget is what reflection range is made
         // of, so the test is the plain one again.
         float cell_depth = ssr_depth_hiz(depth_pyr, cell_uv, mip);
         bool empty = max(z_enter, z_exit) < cell_depth;

         if (!empty) {
            mip -= 1;
            walk = ssr_walk_begin(span, ssr_mip_size(depth_pyr, mip), s);
            continue;
         }

         // An empty coarse cell proves the ray is more than a band clear of
         // everything in that whole region, which is exactly what separation
         // asks. Establishing it only from mip 0 would almost never fire: the
         // walk descends to mip 0 near geometry, so a ray that skipped straight
         // to the surface it reflects would arrive still counting as unseparated
         // and have its hit thrown away.
         separated = true;

         s = ssr_walk_advance(walk);
         finished = s >= 1.0;
         mip = min(mip + 1, coarsest_mip);
         walk = ssr_walk_begin(span, ssr_mip_size(depth_pyr, mip), s);
         continue;
      }

      float scene_z = ssr_depth_point(depth_pyr, cell_uv);
      float delta_enter = z_enter - scene_z;
      float delta_exit = z_exit - scene_z;

      if (max(delta_enter, delta_exit) < -cell_band) {
         separated = true;
      }

      if (separated) {
         bool straddles = delta_enter <= 0.0 && delta_exit >= 0.0;
         float approach = straddles ? 0.0 : min(abs(delta_enter), abs(delta_exit));
         float ratio = approach / max(cell_band, 1e-4);

         if (ratio < best_miss_ratio) {
            best_miss_ratio = ratio;
            best_miss_uv = cell_uv;
            best_miss_travel = cell_travel;
         }
      }

      // Hits must not self-intersect the receiver texel or origin offset.
      // Genuine contact hits (e.g. floor ray hitting an object on the floor)
      // land in neighbouring cells with positive reach.
      if (delta_exit > 0.0) {
         float hit_s = clamp(ssr_span_s_at_depth(span, scene_z), s, s_exit);
         float reach = ssr_span_travel(span, origin, ray, hit_s);
         float2 candidate_uv = ssr_span_uv(span, hit_s);
         bool is_self_texel = all(abs(candidate_uv - in.uv) < texel * 1.25);
         bool is_self_origin = reach < max(origin_bias * 1.5, 0.04) || (s <= 0.0 && is_self_texel);

         if (!is_self_origin) {
            float residual = abs(ssr_span_z(span, hit_s) - scene_z);
            float thickness = min(thickness_base + reach * thickness_slope, thickness_max);
            float traversed = abs(z_exit - z_enter);
            float band = min(max(thickness, traversed * 0.25), thickness_max);

            if (residual < band) {
               hit_uv = candidate_uv;
               hit_z = scene_z;
               hit_travel = reach;
               hit_band_confidence = saturate(1.0 - residual / max(band, 1e-4));
               hit = true;
               continue;
            }
         }
      }

      bool clear_of_surface = delta_exit < -cell_band;

      s = ssr_walk_advance(walk);
      finished = s >= 1.0;

      if (clear_of_surface && mip < coarsest_mip) {
         mip += 1;
         walk = ssr_walk_begin(span, ssr_mip_size(depth_pyr, mip), s);
      }
   }

   if (!hit) {
      if (raw_trace) {
         return ssr_trace_output(float3(0.0), 0.0, normal, far_plane, kSSRStatusUnresolved);
      }

      // A ray that came this close and still registered no crossing is a ray
      // the grid stepped over, not a ray with nothing to reflect. Its coverage
      // falls off with the closest approach, which turns the outline into a
      // gradient. This is the same expression the hit branch scores a crossing
      // with, over the same window, so the two sides of the old boolean now
      // meet at one value instead of stepping between them.
      float coverage = saturate(p.ssrMissFade)
         * saturate(1.0 - best_miss_ratio / kSSRMissCaptureRatio);

      if (coverage <= 0.0) {
         return ssr_trace_output(float3(0.0), 0.0, normal, far_plane, kSSRStatusUnresolved);
      }

      hit_uv = best_miss_uv;
      hit_z = ssr_depth_point(depth_pyr, hit_uv);
      hit_travel = best_miss_travel;
      hit_band_confidence = coverage;
   }

   // Point sampling is what keeps the depth reads honest - an interpolated
   // depth ramp flips hit decisions as a surface slides across the footprint -
   // but the hit colour has no such constraint. Fetching it unfiltered carries
   // the pack's own texel grid into the reflection, and the pack is built by
   // selecting one source texel per block rather than averaging, so that grid
   // is already aliased before the trace reads it.
   float4 hit_sample = prepared.sample(g_linear_sampler, saturate(hit_uv));

   if (raw_trace) {
      return ssr_trace_output(hit_sample.rgb, 1.0, normal, hit_z, kSSRStatusResolved);
   }

   float sky_fade = 1.0;

   if (p.ssrSkyMask > 0.5) {
      sky_fade = 1.0 - smoothstep(far_plane * 0.98, far_plane, hit_z);
   }

   float edge = max(p.ssrEdgeFade, 1e-3);
   float2 border = min(hit_uv, 1.0 - hit_uv);
   float edge_fade = saturate(min(border.x, border.y) / edge);
   float distance_fade = 1.0 - saturate(hit_travel / max_distance);
   float confidence = edge_fade * distance_fade * toward_camera_fade * hit_band_confidence * sky_fade;

   // The floor drops contributions too weak to be worth compositing, but a
   // hard comparison puts a step at the bottom of every ramp the trace now
   // produces. Fading across it removes the step and leaves anything already
   // above the floor at its own value.
   float confidence_floor = max(p.ssrHitConfidenceFloor, 0.0);
   confidence *= smoothstep(0.0, max(confidence_floor, 1e-4), confidence);

   if (confidence <= 0.0) {
      return ssr_trace_output(float3(0.0), 0.0, normal, hit_z, kSSRStatusUnresolved);
   }

   float status = confidence >= kSSRResolvedConfidence ? kSSRStatusResolved : kSSRStatusUnresolved;

   return ssr_trace_output(hit_sample.rgb, confidence, normal, hit_z, status);
}

static inline float3 ssr_limit_firefly(float3 color, float3 center, float clamp_ratio) {
   float color_luma = luminance(color);
   float center_luma = luminance(center);
   float cap = max(center_luma * max(clamp_ratio, 1.0), center_luma + 0.05);
   float scale = color_luma > cap ? cap / max(color_luma, 1e-5) : 1.0;

   return color * scale;
}

static inline float4 ssr_roughness_blur(texture2d<float> ssr_tex, texture2d<float> depth_pyr,
                                        texture2d<float> history, texture2d<float> metadata,
                                        float2 uv, float2 direction, constant PSParams &p) {
   float2 target_size = float2(ssr_tex.get_width(), ssr_tex.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));

   float4 center_sample = ssr_tex.sample(g_point_sampler, uv);
   float spatial_strength = max(p.ssrSpatialStrength, 0.0);

   // A pixel with no coverage is one whose ray found nothing. At the silhouette
   // of something standing on the reflecting surface that is not a failure the
   // trace can fix: the geometry the ray wanted is behind the occluder and is
   // not in the depth buffer at all. Neighbours on the same surface did find
   // something, and beside an object they are reflecting very nearly what this
   // pixel would have. Borrowing from them is a guess rather than a
   // reconstruction, and it is the honest name for it - but a guess reads
   // better than the hard edged hole an occluder otherwise cuts.
   //
   // Only holes borrow. A pixel that already carries coverage is untouched by
   // any of this, so nothing that currently resolves gets softer.
   float center_z = ssr_depth_point(depth_pyr, uv);
   float4 center_meta = metadata.sample(g_point_sampler, uv);
   float3 center_normal = ssr_oct_decode(center_meta.xy);

   float hole_fill = saturate(p.ssrHoleFill);
   float hole_radius = clamp(p.ssrHoleRadius, 0.0, 8.0);
   bool center_is_hole = center_sample.a <= kSSRHoleCoverage
      && hole_fill > 0.0 && hole_radius > 0.0;

   if (spatial_strength <= 0.0 && !center_is_hole) {
      return center_sample;
   }

   float3 fill_radiance = float3(0.0);
   float fill_coverage = 0.0;
   float fill_weight_sum = 0.0;
   float fill_sigma = max(hole_radius * 0.5, 0.5);

   float base_radius = saturate(p.ssrRoughness) * 8.0 * spatial_strength;

   float instability = 0.0;
   bool variance_guided = p.ssrTemporalEnabled > 0.5 && p.ssrVarianceBlur > 0.0;

   if (variance_guided) {
      float4 settled = history.sample(g_point_sampler, uv);
      float confidence_gap = abs(center_sample.a - settled.a);
      float luma_gap = abs(sqrt(max(luminance(center_sample.rgb), 0.0))
                           - sqrt(max(luminance(settled.rgb), 0.0)));
      instability = saturate(confidence_gap * 1.5 + luma_gap * 2.0);
   }

   float variance_scale = mix(1.0, mix(0.85, 1.5, instability), saturate(p.ssrVarianceBlur));

   // A glossy lobe leaves the surface as a cone, so the patch of the scene a
   // pixel averages over grows with how far its ray travelled before it landed.
   // Something resting on the surface reflects almost exactly, and only distant
   // geometry smears. A width that ignores the distance blurs the contact point
   // by the same amount as the far wall, which is what makes a rough floor read
   // as fogged glass rather than a polished surface.
   //
   // The trace already records where the ray landed, so the distance is free:
   // metadata.z is the hit depth and center_z is the surface under this pixel.
   // Their gap is not the true path length - a ray running along the surface
   // covers ground without gaining depth - but it is monotonic with it for the
   // reflections this matters on, and it costs no extra sample.
   float contact_strength = saturate(p.ssrContactHardening);
   float contact_scale = 1.0;

   if (contact_strength > 0.0 && center_sample.a > 0.0) {
      float reflected = max(center_meta.z - center_z, 0.0);
      float falloff = max(p.ssrContactFalloff, 1e-3);
      float spread = reflected / (reflected + falloff);
      contact_scale = mix(1.0, mix(kSSRContactFloor, 1.0, spread), contact_strength);
   }

   // The two channels share a width. They are weighted differently and must be:
   // radiance is weighted by confidence so a missed ray's black cannot bleed
   // into the reflection, and coverage must not be, or the filter dilates the
   // mask instead of smoothing it. Coverage carried a deliberately wider support
   // for a while, to low-pass the bands the old sample grid left along a
   // reflected outline. The walk removes those at the source, so the extra width
   // now only costs sharpness.
   float radiance_radius = clamp(base_radius * variance_scale * contact_scale, 0.0, 8.0);
   float coverage_radius = radiance_radius;
   float radiance_sigma = max(radiance_radius * 0.5, 0.5);
   float coverage_sigma = radiance_sigma;
   // Radiance is weighted by confidence so a missed ray's black cannot bleed
   // into the reflection. Coverage must not be weighted the same way: alpha
   // accumulated through a term proportional to alpha lets one hit tap outweigh
   // a miss tap fifty to one, so the filter dilates the mask rather than
   // smoothing it, and the one channel it exists to smooth is the one it can
   // never touch. Coverage is filtered on the geometric weights alone.
   float center_confidence = 0.02 + center_sample.a;
   float3 radiance_accum = center_sample.rgb * center_confidence;
   float radiance_weight_sum = center_confidence;
   float coverage_accum = center_sample.a;
   float coverage_weight_sum = 1.0;

   for (int step = 1; step <= 8; step++) {
      float radiance_support = saturate(radiance_radius + 0.5 - float(step));
      float coverage_support = saturate(coverage_radius + 0.5 - float(step));
      float fill_support = center_is_hole ? saturate(hole_radius + 0.5 - float(step)) : 0.0;

      // Every support only shrinks with step, so the first step at which none of
      // them still reaches ends the filter.
      if (radiance_support <= 0.0 && coverage_support <= 0.0 && fill_support <= 0.0) {
         break;
      }

      for (int side = -1; side <= 1; side += 2) {
         float2 tap_uv = saturate(uv + direction * texel * float(step * side));
         float tap_z = ssr_depth_point(depth_pyr, tap_uv);
         float depth_gap = abs(tap_z - center_z) / max(center_z, 1.0);
         float depth_weight = exp(-depth_gap * depth_gap * max(p.ssrDenoiseDepth, 0.0));

         float3 tap_normal = ssr_oct_decode(metadata.sample(g_point_sampler, tap_uv).xy);
         float normal_gap = 1.0 - saturate(dot(center_normal, tap_normal));
         float normal_weight = exp(-normal_gap * max(p.ssrDenoiseNormal, 0.0));

         float4 tap_sample = ssr_tex.sample(g_point_sampler, tap_uv);

         // Kept before the firefly clamp, which limits a tap against the centre.
         // For a hole the centre is black, so clamping against it would crush
         // exactly the neighbours the fill exists to borrow.
         float3 tap_radiance = tap_sample.rgb;

         tap_sample.rgb = ssr_limit_firefly(tap_sample.rgb, center_sample.rgb, p.ssrFireflyClamp);

         float geometry = depth_weight * normal_weight;
         float step_squared = float(step * step);
         float radiance_weight = radiance_support * geometry * (0.02 + tap_sample.a)
            * exp(-step_squared / (2.0 * radiance_sigma * radiance_sigma));
         float coverage_weight = coverage_support * geometry
            * exp(-step_squared / (2.0 * coverage_sigma * coverage_sigma));

         radiance_accum += tap_sample.rgb * radiance_weight;
         radiance_weight_sum += radiance_weight;

         coverage_accum += tap_sample.a * coverage_weight;
         coverage_weight_sum += coverage_weight;

         // Only taps that actually resolved are worth borrowing, and the depth
         // and normal weights keep the borrow on this surface rather than
         // pulling colour across the edge of it.
         if (fill_support > 0.0 && tap_sample.a > kSSRHoleCoverage) {
            float fill_weight = fill_support * geometry
               * exp(-step_squared / (2.0 * fill_sigma * fill_sigma));

            fill_radiance += tap_radiance * fill_weight;
            fill_coverage += tap_sample.a * fill_weight;
            fill_weight_sum += fill_weight;
         }
      }
   }

   float4 filtered = float4(radiance_accum / max(radiance_weight_sum, 1e-4),
                            coverage_accum / max(coverage_weight_sum, 1e-4));

   bool borrowed = center_is_hole && fill_weight_sum > 0.0;

   if (!borrowed) {
      return filtered;
   }

   float sample_strength = saturate(fill_weight_sum / (fill_weight_sum + 0.5));
   float borrowed_coverage = (fill_coverage / max(fill_weight_sum, 1e-4)) * sample_strength * hole_fill;

   return float4(fill_radiance / max(fill_weight_sum, 1e-4), borrowed_coverage);
}

fragment float4 prismshade_ssr_blur_h(VertexOut in [[stage_in]],
                                   texture2d<float> ssr_tex [[texture(0)]],
                                   texture2d<float> depth_pyr [[texture(1)]],
                                   texture2d<float> history [[texture(2)]],
                                   texture2d<float> metadata [[texture(3)]],
                                   constant PSParams &p [[buffer(0)]]) {
   return ssr_roughness_blur(ssr_tex, depth_pyr, history, metadata, in.uv, float2(1.0, 0.0), p);
}

fragment float4 prismshade_ssr_blur_v(VertexOut in [[stage_in]],
                                   texture2d<float> ssr_tex [[texture(0)]],
                                   texture2d<float> depth_pyr [[texture(1)]],
                                   texture2d<float> history [[texture(2)]],
                                   texture2d<float> metadata [[texture(3)]],
                                   constant PSParams &p [[buffer(0)]]) {
   return ssr_roughness_blur(ssr_tex, depth_pyr, history, metadata, in.uv, float2(0.0, 1.0), p);
}

static inline float3 ssr_rgb_to_ycocg(float3 color) {
   float co = color.r - color.b;
   float temporary = color.b + co * 0.5;
   float cg = color.g - temporary;
   float y = temporary + cg * 0.5;

   return float3(y, co, cg);
}

static inline float3 ssr_ycocg_to_rgb(float3 color) {
   float temporary = color.x - color.z * 0.5;
   float g = color.z + temporary;
   float b = temporary - color.y * 0.5;
   float r = b + color.y;

   return float3(r, g, b);
}

fragment SSRResolveOut prismshade_ssr_resolve(VertexOut in [[stage_in]],
                                           texture2d<float> ssr_tex [[texture(0)]],
                                           texture2d<float> history [[texture(1)]],
                                           texture2d<float> depth_pyr [[texture(2)]],
                                           texture2d<float> prev_depth [[texture(3)]],
                                           texture2d<float> metadata [[texture(4)]],
                                           texture2d<float> history_metadata [[texture(5)]],
                                           constant PSParams &p [[buffer(0)]]) {
   float4 current = ssr_tex.sample(g_point_sampler, in.uv);
   float4 current_metadata = metadata.sample(g_point_sampler, in.uv);

   SSRResolveOut output;
   output.radiance = current;
   output.metadata = float4(current_metadata.xyz, 1.0);

   bool temporal_off = p.ssrTemporalEnabled < 0.5 || p.ssrHistoryWeight <= 0.0;

   if (temporal_off) {
      return output;
   }

   float2 target_size = float2(ssr_tex.get_width(), ssr_tex.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));
   float3 current_ycocg = ssr_rgb_to_ycocg(current.rgb);
   float3 box_min = current_ycocg;
   float3 box_max = current_ycocg;
   float alpha_min = current.a;
   float alpha_max = current.a;

   for (int tap = 0; tap < 8; tap++) {
      float4 neighbour = ssr_tex.sample(g_point_sampler, saturate(in.uv + g_ssr_resolve_offsets[tap] * texel));
      float3 neighbour_ycocg = ssr_rgb_to_ycocg(neighbour.rgb);

      box_min = min(box_min, neighbour_ycocg);
      box_max = max(box_max, neighbour_ycocg);
      alpha_min = min(alpha_min, neighbour.a);
      alpha_max = max(alpha_max, neighbour.a);
   }

   float expand = max(p.ssrClampSize, 0.0);
   float3 box_center = (box_min + box_max) * 0.5;
   float3 box_half = (box_max - box_min) * 0.5 * expand + 1e-4;
   float alpha_center = (alpha_min + alpha_max) * 0.5;
   float alpha_half = (alpha_max - alpha_min) * 0.5 * expand + 1e-4;

   float4 settled = history.sample(g_point_sampler, in.uv);
   float3 settled_ycocg = ssr_rgb_to_ycocg(settled.rgb);
   float3 clamped_ycocg = clamp(settled_ycocg, box_center - box_half, box_center + box_half);
   float4 clamped = float4(max(ssr_ycocg_to_rgb(clamped_ycocg), 0.0),
                           clamp(settled.a, alpha_center - alpha_half, alpha_center + alpha_half));

   float current_z = ssr_depth_point(depth_pyr, in.uv);
   float previous_z = ssr_depth_point(prev_depth, in.uv);
   float receiver_gap = abs(current_z - previous_z) / max(min(current_z, previous_z), 1.0);
   float receiver_reject = saturate(receiver_gap * max(p.ssrDepthReject, 0.0));

   float4 previous_metadata = history_metadata.sample(g_point_sampler, in.uv);
   float3 current_normal = ssr_oct_decode(current_metadata.xy);
   float3 previous_normal = ssr_oct_decode(previous_metadata.xy);
   float normal_gap = 1.0 - saturate(dot(current_normal, previous_normal));
   float normal_threshold = max(p.ssrNormalReject, 1e-4);
   float normal_reject = smoothstep(normal_threshold, normal_threshold * 2.0, normal_gap);

   float current_hit_z = current_metadata.z;
   float previous_hit_z = previous_metadata.z;
   float hit_gap = abs(current_hit_z - previous_hit_z) / max(min(current_hit_z, previous_hit_z), 1.0);
   float hit_threshold = max(p.ssrHitDepthReject, 1e-4);
   float hit_reject = smoothstep(hit_threshold, hit_threshold * 2.0, hit_gap);

   float current_luma = sqrt(max(luminance(current.rgb), 0.0));
   float history_luma = sqrt(max(luminance(settled.rgb), 0.0));
   float radiance_gap = abs(current_luma - history_luma) / max(max(current_luma, history_luma), 0.05);
   float radiance_threshold = max(p.ssrRadianceReject, 1e-4);
   float radiance_reject = smoothstep(radiance_threshold, radiance_threshold * 2.0, radiance_gap);

   float confidence_reject = saturate(abs(current.a - settled.a) * 2.0);
   float reactive = max(max(receiver_reject, normal_reject), max(hit_reject, radiance_reject));
   reactive = max(reactive, confidence_reject) * max(p.ssrReactiveStrength, 0.0);
   reactive = saturate(reactive);

   float maximum_history = max(round(p.ssrHistoryFrames), 1.0);
   float previous_age = clamp(previous_metadata.w, 1.0, maximum_history);
   float age_weight = previous_age / (previous_age + 1.0);
   float history_weight = min(saturate(p.ssrHistoryWeight), age_weight) * (1.0 - reactive);

   output.radiance = mix(current, clamped, history_weight);

   float accepted_age = min(previous_age + 1.0, maximum_history);
   float next_age = mix(accepted_age, 1.0, reactive);
   output.metadata = float4(current_metadata.xyz, next_age);

   return output;
}
