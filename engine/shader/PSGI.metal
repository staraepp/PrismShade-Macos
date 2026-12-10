fragment float4 prismshade_gi(VertexOut in [[stage_in]],
                           texture2d<float> prepared [[texture(0)]],
                           texture2d<float> gi_depth [[texture(1)]],
                           constant PSParams &p [[buffer(0)]]) {
   float2 target_size = float2(prepared.get_width(), prepared.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));
   float aspect = target_size.x / max(target_size.y, 1.0);

   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   float2 proj_scale = ao_projection_scale(p.aoFov, aspect);

   float center_z = ssr_depth_linear(gi_depth, in.uv);

   float fade_start = max(p.giFadeStart, 0.0) * far_plane;
   float fade_end = max(p.giFadeEnd * far_plane, fade_start + 1.0);
   float fade = 1.0 - smoothstep(fade_start, fade_end, center_z);

   bool sky_or_faded = center_z >= far_plane * 0.999 || fade <= 0.001;

   if (sky_or_faded) {
      return float4(0.0);
   }

   float3 center = ao_view_position(in.uv, center_z, proj_scale);
   float3 normal = ssr_reconstruct_normal(gi_depth, in.uv, texel, center, proj_scale);

   float radius = max(p.giRadius, 0.01);
   int ring_count = clamp(int(round(p.giRings)), 1, 4);
   int ring_samples = clamp(int(round(p.giSamples)), 8, 48);

   float noise = ao_interleaved_noise(in.uv * target_size);
   float golden_angle = 2.39996323;
   float thickness = max(p.giThickness, 0.05);
   float falloff_power = max(p.giFalloff, 0.0);
   float sky_amount = min(max(p.giSkyAmount, 0.0), 1.0e4);

   float3 bounce = float3(0.0);
   float3 sky_light = float3(0.0);
   int tap_total = ring_count * ring_samples;

   float noise_phase = noise * 6.2831853;
   float2 aspect_correct = float2(1.0 / aspect, 1.0);
   float inverse_projected = 1.0 / (max(center_z, near_plane) * max(proj_scale.y * 2.0, 1e-4));

   for (int ring = 0; ring < ring_count; ring++) {
      float ring_fraction = float(ring + 1) / float(ring_count);
      float ring_radius = radius * ring_fraction;

      // World radius -> uv radius at this depth via the vertical half-angle.
      // The aspect correction belongs on x: the other convention inflates the
      // world disk by aspect and the range check then rejects the outer taps.
      float uv_radius = min(ring_radius * inverse_projected, 0.35);

      float ring_radius_squared = ring_radius * ring_radius;
      float thin_reach = ring_radius * thickness * 2.0;
      float thin_scale = 1.0 / max(ring_radius * thickness, 1e-3);
      float2 uv_step = uv_radius * aspect_correct;
      float color_lod = float(ring);

      for (int tap = 0; tap < ring_samples; tap++) {
         float angle = float(tap + ring * ring_samples) * golden_angle + noise_phase;
         float2 direction = float2(cos(angle), sin(angle));
         float2 sample_uv = saturate(in.uv + direction * uv_step);

         // Ring 0's color rides the trilinear sampler at level 0, which is the
         // same bilinear mip-0 fetch the depth wants - one sample serves both.
         // Wider rings take color at their mip and depth from the R16Float
         // texture, never a mip-averaged depth.
         float tap_z;
         float3 tap_color;

         if (color_lod == 0.0) {
            float4 tap_sample = prepared.sample(g_linear_sampler, sample_uv);
            tap_z = tap_sample.a;
            tap_color = tap_sample.rgb;
         } else {
            tap_z = ssr_depth_linear(gi_depth, sample_uv);
            tap_color = prepared.sample(g_trilinear_sampler, sample_uv, level(color_lod)).rgb;
         }

         bool tap_is_sky = tap_z >= far_plane * 0.999;

         if (tap_is_sky) {
            float2 sky_ndc = sample_uv * 2.0 - 1.0;
            sky_ndc.y = -sky_ndc.y;
            float3 sky_direction = normalize(float3(sky_ndc * proj_scale, 1.0));

            sky_light += tap_color * saturate(dot(sky_direction, normal)) * sky_amount;

            continue;
         }

         float3 sample_position = ao_view_position(sample_uv, tap_z, proj_scale);
         float3 to_sample = sample_position - center;
         float distance_squared = dot(to_sample, to_sample);
         float distance = sqrt(max(distance_squared, 1e-6));

         float cosine = saturate(dot(to_sample / distance, normal) - 0.05);
         float range = saturate(1.0 - distance_squared / ring_radius_squared);
         float thin = saturate((thin_reach - distance) * thin_scale);

         bounce += tap_color * (cosine * pow(range, falloff_power) * thin);
      }
   }

   float inverse_taps = 1.0 / float(max(tap_total, 1));
   float sky_energy = luminance(sky_light);
   float bounce_energy = luminance(bounce);

   float3 gathered = (bounce + sky_light) * inverse_taps * max(p.giAmount, 0.0) * fade;

   // The response curve reshapes magnitude only, so pushing it does not drag
   // the gathered hue toward white or black.
   float gathered_luma = luminance(gathered);

   if (gathered_luma > 1e-5) {
      float curved = pow(gathered_luma, max(p.giPower, 0.05));
      gathered *= curved / gathered_luma;
   }

   float3 grade_luma = float3(luminance(gathered));
   gathered = max(mix(grade_luma, gathered, max(p.giSaturation, 0.0)), 0.0);

   float sky_fraction = sky_energy / max(sky_energy + bounce_energy, 1e-5);

   return float4(gathered, sky_fraction);
}

static inline float4 gi_bilateral_blur(texture2d<float> gi_tex, texture2d<float> gi_depth,
                                       float2 uv, float2 direction, constant PSParams &p) {
   float2 target_size = float2(gi_tex.get_width(), gi_tex.get_height());
   float2 texel = 1.0 / max(target_size, float2(1.0));

   int radius = clamp(int(round(p.giBlurRadius)), 0, 6);

   if (radius == 0) {
      return gi_tex.sample(g_linear_sampler, uv);
   }

   float center_z = ssr_depth_linear(gi_depth, uv);
   // Capped as in the AO blur, so a huge typed value cannot overflow into NaN.
   float sharpness = min(max(p.giBlurSharp, 0.0), 1.0e4) * 8.0 / max(center_z, 1.0);
   float sigma = max(float(radius) * 0.5, 0.5);

   float4 accum = gi_tex.sample(g_linear_sampler, uv);
   float weight_sum = 1.0;

   for (int step = 1; step <= radius; step++) {
      for (int side = -1; side <= 1; side += 2) {
         float2 tap_uv = saturate(uv + direction * texel * float(step * side));

         float tap_z = ssr_depth_linear(gi_depth, tap_uv);
         float depth_delta = abs(tap_z - center_z) * sharpness;

         float spatial = exp(-float(step * step) / (2.0 * sigma * sigma));
         float range = exp(-depth_delta * depth_delta);
         float weight = spatial * range;

         accum += gi_tex.sample(g_linear_sampler, tap_uv) * weight;
         weight_sum += weight;
      }
   }

   return accum / max(weight_sum, 1e-4);
}

fragment float4 prismshade_gi_blur_h(VertexOut in [[stage_in]],
                                  texture2d<float> gi_tex [[texture(0)]],
                                  texture2d<float> gi_depth [[texture(1)]],
                                  constant PSParams &p [[buffer(0)]]) {
   return gi_bilateral_blur(gi_tex, gi_depth, in.uv, float2(1.0, 0.0), p);
}

fragment float4 prismshade_gi_blur_v(VertexOut in [[stage_in]],
                                  texture2d<float> gi_tex [[texture(0)]],
                                  texture2d<float> gi_depth [[texture(1)]],
                                  constant PSParams &p [[buffer(0)]]) {
   return gi_bilateral_blur(gi_tex, gi_depth, in.uv, float2(0.0, 1.0), p);
}
