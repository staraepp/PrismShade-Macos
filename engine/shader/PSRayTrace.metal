#include <metal_raytracing>

// Ray traced reflections (ADR 0029). Two compute kernels trace the frame's view-space scene
// (PSRayScene) from the SSR chain's depth and hit metadata, and a fragment pass merges what
// they found into the SSR radiance. Everything is in the view space the SSR trace already
// works in: x right, y up, z forward, so a pixel's position and normal need no transform.

namespace rt = metal::raytracing;

// Must stay field-for-field identical with PSRayTraceUniforms in PSRayReflections.mm.
struct RTUniforms {
   float4 view;      // projection scale x and y, near plane, longest ray
   float4 up;        // world up in view space, how far from up a surface may tilt and be traced
   float4 shade0;    // origin bias base and per-depth scale, ambient share, measured light scale
   float4 shade1;    // lighting multiplier, on-screen match tolerance, distance fade start, far plane
   uint4 sizes;      // trace target width and height, SSR source width and height
   uint4 modes;      // 1 hybrid or 2 full, floors only, debug view, instance count
   uint4 sampling;   // validation cell, validation minimum, light sampling step, unused
};

// Must stay field-for-field identical with PSRayInstanceInfo in PSRayScene.h.
struct RTInstance {
   ulong positions;
   ulong indices;
   int base_vertex;
   uint flags;
   uint reserved0;
   uint reserved1;
   float4 albedo;
   float4 row0;
   float4 row1;
   float4 row2;
};

constant uint kRTFlagIndices32Bit = 1u;
constant uint kRTFlagGhost = 2u;

constant uint kRTStatAgree = 0;
constant uint kRTStatNearer = 1;
constant uint kRTStatFarther = 2;
constant uint kRTStatNone = 3;
constant uint kRTStatChecked = 4;
constant uint kRTStatHit = 5;
constant uint kRTStatMiss = 6;
constant uint kRTStatTilted = 7;
constant uint kRTStatVisibleLuma = 8;
constant uint kRTStatAlbedoLuma = 9;
constant uint kRTStatGated = 10;
constant uint kRTStatEligible = 11;

struct RTHit {
   bool valid;
   float distance;
   uint instance;
   uint primitive;
   uint first_instance;
   float first_distance;
};

// A part flagged as a ghost is one the game's own depth shows is not there, as when it hides a
// roof from a camera that has gone above it. The ray passes through it. The first part along the
// ray is reported even when it is a ghost, so the validation pass can keep judging it.
static RTHit rt_trace(float3 origin, float3 direction, float longest,
                      rt::instance_acceleration_structure scene,
                      device const RTInstance *instances, uint instance_count) {
   RTHit hit;

   hit.valid = false;
   hit.distance = 0.0;
   hit.instance = 0;
   hit.primitive = 0;
   hit.first_instance = 0xffffffffu;
   hit.first_distance = 0.0;

   rt::intersector<rt::triangle_data, rt::instancing> intersector;

   intersector.assume_geometry_type(rt::geometry_type::triangle);

   float start = 0.0;

   for (uint attempt = 0; attempt < 4; attempt += 1) {
      rt::ray probe(origin, direction, start, longest);
      rt::intersection_result<rt::triangle_data, rt::instancing> result = intersector.intersect(probe, scene);

      if (result.type == rt::intersection_type::none) {
         return hit;
      }

      if (attempt == 0) {
         hit.first_instance = result.instance_id;
         hit.first_distance = result.distance;
      }

      bool known = result.instance_id < instance_count;
      bool ghost = known && (instances[result.instance_id].flags & kRTFlagGhost) != 0;

      if (!ghost) {
         hit.valid = true;
         hit.distance = result.distance;
         hit.instance = result.instance_id;
         hit.primitive = result.primitive_id;

         return hit;
      }

      start = result.distance * 1.0005 + 0.01;
   }

   return hit;
}

static float3 rt_view_point(device const RTInstance &instance, float3 point) {
   return float3(dot(instance.row0.xyz, point) + instance.row0.w,
                 dot(instance.row1.xyz, point) + instance.row1.w,
                 dot(instance.row2.xyz, point) + instance.row2.w);
}

// The hit triangle's corners in view space, from the game's own buffers.
static void rt_triangle(device const RTInstance &instance, uint primitive,
                        thread float3 &a, thread float3 &b, thread float3 &c) {
   uint3 corner;

   if ((instance.flags & kRTFlagIndices32Bit) != 0) {
      device const uint *indices = reinterpret_cast<device const uint *>(instance.indices);

      corner = uint3(indices[primitive * 3], indices[primitive * 3 + 1], indices[primitive * 3 + 2]);
   } else {
      device const ushort *indices = reinterpret_cast<device const ushort *>(instance.indices);

      corner = uint3(indices[primitive * 3], indices[primitive * 3 + 1], indices[primitive * 3 + 2]);
   }

   device const packed_float3 *positions = reinterpret_cast<device const packed_float3 *>(instance.positions);

   a = rt_view_point(instance, float3(positions[instance.base_vertex + int(corner.x)]));
   b = rt_view_point(instance, float3(positions[instance.base_vertex + int(corner.y)]));
   c = rt_view_point(instance, float3(positions[instance.base_vertex + int(corner.z)]));
}

// Compares the traced world with the depth buffer on a coarse grid: a camera ray through the
// middle of each cell should land on a surface at the depth the game drew there. Each part is
// also judged on its own, counting the cells where it is where the game drew a surface and the
// cells where it is in front of everything the game drew.
kernel void prismshade_rt_validate(uint2 gid [[thread_position_in_grid]],
                                constant RTUniforms &u [[buffer(0)]],
                                rt::instance_acceleration_structure scene [[buffer(1)]],
                                device const RTInstance *instances [[buffer(2)]],
                                device atomic_uint *stats [[buffer(4)]],
                                device atomic_uint *parts [[buffer(5)]],
                                texture2d<float, access::sample> depth [[texture(0)]]) {
   uint cell = max(u.sampling.x, 1u);
   uint2 target = gid * cell + cell / 2;

   if (target.x >= u.sizes.x || target.y >= u.sizes.y) {
      return;
   }

   float2 uv = (float2(target) + 0.5) / float2(u.sizes.xy);
   float scene_z = depth.sample(g_point_sampler, uv, level(0)).r;
   bool sky = scene_z >= u.shade1.w * 0.999 || scene_z <= 0.0;

   if (sky) {
      return;
   }

   float2 proj_scale = u.view.xy;
   float3 direction = ao_view_position(uv, 1.0, proj_scale);
   RTHit primary = rt_trace(float3(0.0), direction, u.shade1.w, scene, instances, u.modes.w);
   float tolerance = 0.02 * scene_z + 0.15;

   // The direction has a unit z, so the distance along it is the depth.
   if (primary.first_instance != 0xffffffffu) {
      float first_z = primary.first_distance;

      if (abs(first_z - scene_z) <= tolerance) {
         atomic_fetch_add_explicit(&parts[primary.first_instance * 2u], 1u, memory_order_relaxed);
      } else if (first_z < scene_z) {
         atomic_fetch_add_explicit(&parts[primary.first_instance * 2u + 1u], 1u, memory_order_relaxed);
      }
   }

   uint slot = kRTStatNone;

   if (primary.valid) {
      float hit_z = primary.distance;

      slot = abs(hit_z - scene_z) <= tolerance ? kRTStatAgree : (hit_z < scene_z ? kRTStatNearer : kRTStatFarther);
   }

   atomic_fetch_add_explicit(&stats[slot], 1u, memory_order_relaxed);
   atomic_fetch_add_explicit(&stats[kRTStatChecked], 1u, memory_order_relaxed);
}

kernel void prismshade_rt_reflect(uint2 gid [[thread_position_in_grid]],
                               constant RTUniforms &u [[buffer(0)]],
                               rt::instance_acceleration_structure scene [[buffer(1)]],
                               device const RTInstance *instances [[buffer(2)]],
                               device atomic_uint *stats [[buffer(4)]],
                               texture2d<float, access::sample> pack [[texture(0)]],
                               texture2d<float, access::sample> depth [[texture(1)]],
                               texture2d<float, access::sample> meta [[texture(2)]],
                               texture2d<float, access::write> out_color [[texture(3)]],
                               texture2d<float, access::write> out_hit [[texture(4)]]) {
   if (gid.x >= u.sizes.x || gid.y >= u.sizes.y) {
      return;
   }

   // The validation pass has already compared the traced world with the depth buffer. A world
   // that is somewhere else, as when the wrong pass was taken for the scene, would reflect
   // things that are not there, so the frame is left to the screen-space reflections. A world
   // that is merely missing parts is harmless and is not held back.
   uint checked = atomic_load_explicit(&stats[kRTStatChecked], memory_order_relaxed);
   uint agreed = atomic_load_explicit(&stats[kRTStatAgree], memory_order_relaxed);
   uint absent = atomic_load_explicit(&stats[kRTStatNone], memory_order_relaxed);
   bool displaced = checked >= u.sampling.y && agreed * 100 < checked * 40 && absent * 100 < checked * 50;

   if (displaced) {
      if (gid.x == 0 && gid.y == 0) {
         atomic_store_explicit(&stats[kRTStatGated], 1u, memory_order_relaxed);
      }

      out_color.write(float4(0.0), gid);
      out_hit.write(float4(0.0), gid);

      return;
   }

   float2 uv = (float2(gid) + 0.5) / float2(u.sizes.xy);
   float4 surface = meta.sample(g_point_sampler, uv, level(0));
   float status = surface.w;
   bool unresolved = status > 1.5 && status < 2.5;
   bool resolved = status >= 2.5;
   bool full_mode = u.modes.x >= 2;
   bool eligible = unresolved || (resolved && full_mode);

   if (!eligible) {
      out_color.write(float4(0.0), gid);
      out_hit.write(float4(0.0), gid);

      return;
   }

   float scene_z = depth.sample(g_point_sampler, uv, level(0)).r;
   bool sky = scene_z >= u.shade1.w * 0.999 || scene_z <= 0.0;

   if (sky) {
      out_color.write(float4(0.0), gid);
      out_hit.write(float4(0.0), gid);

      return;
   }

   atomic_fetch_add_explicit(&stats[kRTStatEligible], 1u, memory_order_relaxed);

   float2 proj_scale = u.view.xy;
   float3 origin = ao_view_position(uv, scene_z, proj_scale);
   float3 view_direction = normalize(origin);
   float3 normal = ssr_oct_decode(surface.xy);

   if (dot(normal, view_direction) > 0.0) {
      normal = -normal;
   }

   bool floors_only = u.modes.y != 0;

   // Walls, bushes and characters carry no material to say how mirror-like they are, so by
   // default only surfaces facing up are traced.
   if (floors_only && dot(normal, u.up.xyz) < u.up.w) {
      atomic_fetch_add_explicit(&stats[kRTStatTilted], 1u, memory_order_relaxed);
      out_color.write(float4(0.0), gid);
      out_hit.write(float4(0.0), gid);

      return;
   }

   float3 reflected = reflect(view_direction, normal);
   float bias = u.shade0.x + u.shade0.y * scene_z;
   RTHit hit = rt_trace(origin + normal * bias, reflected, u.view.w, scene, instances, u.modes.w);

   if (!hit.valid) {
      atomic_fetch_add_explicit(&stats[kRTStatMiss], 1u, memory_order_relaxed);
      out_color.write(float4(0.0), gid);
      out_hit.write(float4(0.0), gid);

      return;
   }

   atomic_fetch_add_explicit(&stats[kRTStatHit], 1u, memory_order_relaxed);

   RTInstance instance = instances[hit.instance];
   float3 a;
   float3 b;
   float3 c;

   rt_triangle(instances[hit.instance], hit.primitive, a, b, c);

   float3 hit_normal = cross(b - a, c - a);
   float normal_length = length(hit_normal);

   hit_normal = normal_length > 1.0e-12 ? hit_normal / normal_length : u.up.xyz;
   hit_normal = dot(hit_normal, reflected) > 0.0 ? -hit_normal : hit_normal;

   float3 hit_position = origin + normal * bias + reflected * hit.distance;
   float sky_light = 0.5 + 0.5 * dot(hit_normal, u.up.xyz);
   float3 lit_albedo = instance.albedo.xyz * (u.shade0.z + (1.0 - u.shade0.z) * sky_light);
   float3 radiance = lit_albedo * u.shade0.w * u.shade1.x;

   // A hit that is on screen and not hidden takes the frame's own color, which is the lit scene.
   // Its ratio to the flat color is also how much dimmer the scene is lit than paint, which the
   // hits that are off screen cannot see for themselves.
   float near_plane = u.view.z;

   if (hit_position.z > near_plane) {
      float2 ndc = hit_position.xy / (proj_scale * hit_position.z);

      ndc.y = -ndc.y;

      float2 hit_uv = ndc * 0.5 + 0.5;
      bool on_screen = all(hit_uv > 0.0) && all(hit_uv < 1.0);

      if (on_screen) {
         float seen = depth.sample(g_point_sampler, hit_uv, level(0)).r;
         bool visible = abs(seen - hit_position.z) < u.shade1.y * hit_position.z + 0.1;

         if (visible) {
            float3 frame_color = pack.sample(g_linear_sampler, hit_uv, level(0)).rgb;

            radiance = frame_color;

            uint step = max(u.sampling.z, 1u);

            if (((gid.x + gid.y * 3u) % step) == 0u) {
               atomic_fetch_add_explicit(&stats[kRTStatVisibleLuma], uint(luminance(frame_color) * 1000.0),
                                         memory_order_relaxed);
               atomic_fetch_add_explicit(&stats[kRTStatAlbedoLuma], uint(luminance(lit_albedo) * 1000.0),
                                         memory_order_relaxed);
            }
         }
      }
   }

   radiance = clamp(radiance, 0.0, 8.0);

   float fade_start = u.shade1.z * u.view.w;
   float weight = 1.0 - smoothstep(fade_start, u.view.w, hit.distance);

   out_color.write(float4(radiance * weight, weight), gid);
   out_hit.write(float4(hit_position.z * weight, 0.0, 0.0, 0.0), gid);
}

struct RTFillOut {
   float4 radiance [[color(0)]];
   float4 metadata [[color(1)]];
};

// Merges the traced reflections into the SSR trace. Where the march found nothing the ray's hit
// is used. In the full mode a ray also replaces a march hit when the ray's hit is the nearer one
// along the way, which is the case when the scene holds geometry the depth buffer smeared over.
// A pixel the march resolved and the ray did not beat keeps the march's result, so what is not in
// the traced world, a character for one, is still reflected by the march.
fragment RTFillOut prismshade_rt_fill(VertexOut in [[stage_in]],
                                   texture2d<float> trace [[texture(0)]],
                                   texture2d<float> trace_meta [[texture(1)]],
                                   texture2d<float> rt_color [[texture(2)]],
                                   texture2d<float> rt_hit [[texture(3)]],
                                   constant PSParams &p [[buffer(0)]]) {
   float4 march = trace.sample(g_point_sampler, in.uv);
   float4 march_meta = trace_meta.sample(g_point_sampler, in.uv);
   float4 traced = rt_color.sample(g_linear_sampler, in.uv);

   float status = march_meta.w;
   bool unresolved = status > 1.5 && status < 2.5;
   bool resolved = status >= 2.5;
   bool full_mode = p.rtMode >= 1.5;
   float weight = traced.a;
   bool has_ray = weight > 0.02;
   float3 ray_color = traced.rgb / max(weight, 1.0e-4);
   float ray_z = rt_hit.sample(g_linear_sampler, in.uv).r / max(weight, 1.0e-4);

   bool take_ray = false;

   if (has_ray && unresolved) {
      take_ray = weight > march.a;
   } else if (has_ray && resolved && full_mode) {
      float margin = 0.15 + 0.01 * march_meta.z;

      take_ray = ray_z < march_meta.z - margin && weight > 0.5;
   }

   RTFillOut output;

   output.radiance = take_ray ? float4(ray_color, weight) : march;
   output.metadata = march_meta;

   if (take_ray) {
      output.metadata.z = ray_z;
   }

   int debug_view = int(round(p.rtDebugView));

   if (debug_view > 0 && (unresolved || resolved)) {
      float3 shown = float3(0.0);

      if (debug_view == 1) {
         // Who answered: yellow a ray, green the march, red a reflective pixel nobody answered.
         if (take_ray) {
            shown = float3(1.0, 0.85, 0.1);
         } else if (resolved) {
            shown = float3(0.1, 0.9, 0.2);
         } else {
            shown = float3(0.9, 0.1, 0.1);
         }
      } else if (debug_view == 2) {
         shown = has_ray ? ray_color : float3(0.0, 0.0, 0.25);
      } else if (debug_view == 3) {
         shown = has_ray ? float3(saturate(ray_z / max(p.rtMaxDistance, 1.0))) : float3(0.0, 0.0, 0.25);
      }

      output.radiance = float4(shown, 1.0);
   }

   return output;
}
