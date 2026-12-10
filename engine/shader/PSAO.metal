// A field of view only means something below 180 degrees, and a typed value
// far past the slider sends tan() out of range, where it returns NaN.
static inline float2 ao_projection_scale(float fov_degrees, float aspect) {
   float half_fov = clamp(fov_degrees, 10.0, 179.0) * 0.5 * (3.14159265 / 180.0);
   float tan_half = tan(half_fov);
   return float2(tan_half * aspect, tan_half);
}

static inline float3 ao_view_position(float2 uv, float linear_z, float2 proj_scale) {
   float2 ndc = uv * 2.0 - 1.0;
   ndc.y = -ndc.y;
   return float3(ndc * proj_scale * linear_z, linear_z);
}

static inline float ao_prepared_z(texture2d<float> prepared, float2 uv) {
   return prepared.sample(g_linear_sampler, saturate(uv)).a;
}

// Point-sampled depth for the SSR march: a ray intersecting real texels
// instead of interpolated ramps stops hit/miss decisions flipping as surfaces
// slide across the bilinear footprint. The AO and GI gathers stay on the
// linear accessor above - their soft look depends on it. SSR depth lives in
// its own R16Float pyramid; the values are the same halves the pack alpha
// carries, fetched at a quarter of the bandwidth.
static inline float ssr_depth_point(texture2d<float> depth_pyr, float2 uv) {
   return depth_pyr.sample(g_point_sampler, saturate(uv)).r;
}

static inline float ssr_depth_linear(texture2d<float> depth_pyr, float2 uv) {
   return depth_pyr.sample(g_linear_sampler, saturate(uv)).r;
}

static inline float3 ao_position_at(texture2d<float> prepared, float2 uv, float2 proj_scale) {
   return ao_view_position(uv, ao_prepared_z(prepared, uv), proj_scale);
}

// Four-tap reconstruction that keeps the closer neighbour on each axis, so a
// silhouette does not smear its normal across the depth discontinuity.
static inline float3 ao_reconstruct_normal(texture2d<float> prepared, float2 uv, float2 texel,
                                           float3 center, float2 proj_scale) {
   float3 left = ao_position_at(prepared, uv - float2(texel.x, 0.0), proj_scale);
   float3 right = ao_position_at(prepared, uv + float2(texel.x, 0.0), proj_scale);
   float3 up = ao_position_at(prepared, uv - float2(0.0, texel.y), proj_scale);
   float3 down = ao_position_at(prepared, uv + float2(0.0, texel.y), proj_scale);

   float3 horizontal = abs(left.z - center.z) < abs(right.z - center.z) ? center - left : right - center;
   float3 vertical = abs(up.z - center.z) < abs(down.z - center.z) ? center - up : down - center;

   return normalize(cross(horizontal, vertical));
}

static inline float ao_interleaved_noise(float2 pixel) {
   return fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715))));
}

static inline float3 ao_multi_bounce(float visibility, float3 albedo, float strength) {
   float3 a = 2.0404 * albedo - 0.3324;
   float3 b = -4.7951 * albedo + 0.6417;
   float3 c = 2.7552 * albedo + 0.6903;

   float3 bounced = saturate(visibility * (visibility * (visibility * a + b) + c));
   return mix(float3(visibility), bounced, saturate(strength));
}

fragment float4 prismshade_ao(VertexOut in [[stage_in]],
                           texture2d<float> prepared [[texture(0)]],
                           constant PSParams &p [[buffer(0)]]) {
   float2 target_size = float2(prepared.get_width(), prepared.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));
   float aspect = target_size.x / max(target_size.y, 1.0);

   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   float2 proj_scale = ao_projection_scale(p.aoFov, aspect);

   float center_z = ao_prepared_z(prepared, in.uv);

   float fade_start = max(p.aoFadeStart, 0.0) * far_plane;
   float fade_end = max(p.aoFadeEnd * far_plane, fade_start + 1.0);
   float fade = 1.0 - smoothstep(fade_start, fade_end, center_z);

   bool sky_or_faded = center_z >= far_plane * 0.999 || fade <= 0.001;

   if (sky_or_faded) {
      return float4(0.0, 0.0, 0.0, 1.0);
   }

   float3 center = ao_view_position(in.uv, center_z, proj_scale);
   float3 normal = ao_reconstruct_normal(prepared, in.uv, texel, center, proj_scale);

   float radius = max(p.aoRadius, 0.01);
   // Metres of world radius -> uv radius at this depth, via the vertical half-angle.
   float uv_radius = (radius / max(center_z, near_plane)) / max(proj_scale.y * 2.0, 1e-4);
   uv_radius = min(uv_radius, 0.15);

   int sample_count = clamp(int(round(p.aoSamples)), 4, 64);
   float noise = ao_interleaved_noise(in.uv * target_size);
   float golden_angle = 2.39996323;
   float normal_bias = clamp(p.aoNormalBias, 0.0, 0.9);
   float thickness = max(p.aoThickness, 0.05);
   bool gather_indirect = p.ilEnabled > 0.5 && p.ilAmount > 0.0;

   float occlusion = 0.0;
   float3 indirect = float3(0.0);

   for (int tap = 0; tap < sample_count; tap++) {
      float ring = sqrt((float(tap) + 0.5) / float(sample_count));
      float angle = float(tap) * golden_angle + noise * 6.2831853;
      float2 direction = float2(cos(angle), sin(angle));
      float2 sample_uv = in.uv + direction * ring * uv_radius * float2(1.0 / aspect, 1.0);

      float4 tap_sample = prepared.sample(g_linear_sampler, saturate(sample_uv));
      float3 sample_position = ao_view_position(sample_uv, tap_sample.a, proj_scale);

      float3 to_sample = sample_position - center;
      float distance_squared = dot(to_sample, to_sample);
      float distance = sqrt(max(distance_squared, 1e-6));

      float cosine = dot(to_sample / distance, normal) - normal_bias;
      float horizon = saturate(cosine);

      // Range check keeps a distant occluder from carving a hole, and the
      // thickness term stops thin geometry from occluding everything behind it.
      float range = saturate(1.0 - distance_squared / (radius * radius));
      float thin = saturate((radius * thickness * 2.0 - distance) / max(radius * thickness, 1e-3));
      float weight = horizon * range * thin;

      occlusion += weight;

      if (gather_indirect && weight > 0.0) {
         float falloff = pow(range, max(p.ilFalloff, 0.0));
         indirect += tap_sample.rgb * weight * falloff;
      }
   }

   float inverse_samples = 1.0 / float(sample_count);
   occlusion = occlusion * inverse_samples * max(p.aoAmount, 0.0) * 2.0;

   float visibility = saturate(1.0 - occlusion);
   visibility = pow(visibility, max(p.aoPower, 0.05));
   visibility = mix(1.0, visibility, fade);

   indirect *= inverse_samples * max(p.ilAmount, 0.0) * 4.0 * fade;

   float indirect_luma = luminance(indirect);
   indirect = max(mix(float3(indirect_luma), indirect, max(p.ilSaturation, 0.0)), 0.0);

   return float4(indirect, visibility);
}

static inline float4 ao_bilateral_blur(texture2d<float> ao_tex, texture2d<float> prepared,
                                       float2 uv, float2 direction, constant PSParams &p) {
   float2 target_size = float2(ao_tex.get_width(), ao_tex.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));

   float center_z = ao_prepared_z(prepared, uv);

   int radius = clamp(int(round(p.aoBlurRadius)), 0, 6);

   if (radius == 0) {
      return ao_tex.sample(g_linear_sampler, uv);
   }

   // Capped far above the slider range: a typed value near the float maximum
   // overflows to infinity, and infinity times a zero depth difference is NaN.
   float sharpness = min(max(p.aoBlurSharpness, 0.0), 1.0e4) * 8.0 / max(center_z, 1.0);
   float sigma = max(float(radius) * 0.5, 0.5);

   float4 accum = ao_tex.sample(g_linear_sampler, uv);
   float weight_sum = 1.0;

   for (int step = 1; step <= radius; step++) {
      for (int side = -1; side <= 1; side += 2) {
         float2 offset = direction * texel * float(step * side);
         float2 tap_uv = saturate(uv + offset);

         float tap_z = ao_prepared_z(prepared, tap_uv);
         float depth_delta = abs(tap_z - center_z) * sharpness;

         float spatial = exp(-float(step * step) / (2.0 * sigma * sigma));
         float range = exp(-depth_delta * depth_delta);
         float weight = spatial * range;

         accum += ao_tex.sample(g_linear_sampler, tap_uv) * weight;
         weight_sum += weight;
      }
   }

   return accum / max(weight_sum, 1e-4);
}

fragment float4 prismshade_ao_blur_h(VertexOut in [[stage_in]],
                                  texture2d<float> ao_tex [[texture(0)]],
                                  texture2d<float> prepared [[texture(1)]],
                                  constant PSParams &p [[buffer(0)]]) {
   return ao_bilateral_blur(ao_tex, prepared, in.uv, float2(1.0, 0.0), p);
}

fragment float4 prismshade_ao_blur_v(VertexOut in [[stage_in]],
                                  texture2d<float> ao_tex [[texture(0)]],
                                  texture2d<float> prepared [[texture(1)]],
                                  constant PSParams &p [[buffer(0)]]) {
   return ao_bilateral_blur(ao_tex, prepared, in.uv, float2(0.0, 1.0), p);
}

// Screen-space reflections use a coherent color/depth hierarchy, emit hit
// metadata, and reject stale history when either the receiver or reflected
// content changes. True velocity reprojection remains unavailable at this hook.
