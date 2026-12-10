constant float2 g_sharp_ring[8] = {
   float2( 1.0,  0.0), float2(-1.0,  0.0), float2( 0.0,  1.0), float2( 0.0, -1.0),
   float2( 0.7071,  0.7071), float2(-0.7071,  0.7071),
   float2( 0.7071, -0.7071), float2(-0.7071, -0.7071)
};

constant float g_sharp_ring_weight[8] = {
   0.16667, 0.16667, 0.16667, 0.16667,
   0.08333, 0.08333, 0.08333, 0.08333
};

static inline float sharp_apply_blend(float base, float detail, int blend_mode) {
   if (blend_mode == 1) {
      float layer = saturate(0.5 + detail);

      return base < 0.5 ? 2.0 * base * layer : 1.0 - 2.0 * (1.0 - base) * (1.0 - layer);
   }

   if (blend_mode == 2) {
      float layer = saturate(0.5 + detail);

      return (1.0 - 2.0 * layer) * base * base + 2.0 * layer * base;
   }

   return base + detail;
}

// Clarity needs a wide blurred reference. The horizontal half reads the full-res
// composite output and writes the reduced target, so the downsample and the blur
// are one pass rather than two. Radii are a fraction of screen height, never
// pixels, so a window resize keeps the look.
static inline float3 clarity_blur(texture2d<float> source, float2 uv, float2 direction, float radius) {
   float3 total = float3(0.0);
   float weight_total = 0.0;

   for (int index = -4; index <= 4; index++) {
      float step = float(index) * 0.25;
      float weight = exp(-0.5 * step * step * 4.0);

      total += source.sample(g_linear_sampler, uv + direction * step * radius).rgb * weight;
      weight_total += weight;
   }

   return total / max(weight_total, 1e-4);
}

fragment float4 prismshade_clarity_blur_h(VertexOut in [[stage_in]],
                                       texture2d<float> source [[texture(0)]],
                                       constant PSParams &p [[buffer(0)]]) {
   float aspect = float(source.get_width()) / max(float(source.get_height()), 1.0);
   float radius = max(p.clarityRadius, 1.0) / 1080.0;

   return float4(clarity_blur(source, in.uv, float2(1.0 / max(aspect, 1e-3), 0.0), radius), 1.0);
}

fragment float4 prismshade_clarity_blur_v(VertexOut in [[stage_in]],
                                       texture2d<float> source [[texture(0)]],
                                       constant PSParams &p [[buffer(0)]]) {
   float radius = max(p.clarityRadius, 1.0) / 1080.0;

   return float4(clarity_blur(source, in.uv, float2(0.0, 1.0), radius), 1.0);
}

fragment float4 prismshade_sharpen(VertexOut in [[stage_in]],
                                texture2d<float> source [[texture(0)]],
                                texture2d<float> clarity_tex [[texture(1)]],
                                depth2d<float> depth_tex [[texture(2)]],
                                constant PSParams &p [[buffer(0)]]) {
   float3 center = source.sample(g_linear_sampler, in.uv).rgb;

   float2 texture_size = float2(source.get_width(), source.get_height());
   float2 texel = 1.0 / max(texture_size, float2(1.0));

   int debug_view = int(round(p.sharpDebugView));
   float split_position = clamp(p.sharpSplitPos, 0.0, 1.0);

   if (debug_view == 4) {
      if (abs(in.uv.x - split_position) < texel.x * 1.5) {
         return float4(1.0, 1.0, 1.0, 1.0);
      }

      if (in.uv.x > split_position) {
         return float4(center, 1.0);
      }
   }

   float center_luma = luminance(center);

   float radius = max(p.sharpRadius, 0.25);
   float bias = saturate(p.sharpDetailBias);
   bool wants_coarse = bias > 0.01;

   float3 fine_sum = float3(0.0);
   float3 coarse_sum = float3(0.0);
   float ring_min = center_luma;
   float ring_max = center_luma;

   for (int index = 0; index < 8; index++) {
      float2 offset = g_sharp_ring[index] * texel * radius;
      float3 fine_tap = source.sample(g_linear_sampler, in.uv + offset).rgb;

      fine_sum += fine_tap * g_sharp_ring_weight[index];

      float tap_luma = luminance(fine_tap);

      ring_min = min(ring_min, tap_luma);
      ring_max = max(ring_max, tap_luma);

      if (wants_coarse) {
         coarse_sum += source.sample(g_linear_sampler, in.uv + offset * 2.0).rgb * g_sharp_ring_weight[index];
      }
   }

   float3 neighbour = wants_coarse ? mix(fine_sum, coarse_sum, bias) : fine_sum;
   float detail = center_luma - luminance(neighbour);

   float local_contrast = ring_max - ring_min;
   float adapt = mix(1.0, 1.0 - saturate(local_contrast * 4.0), saturate(p.sharpContrastAdapt));

   // The flat-area gate is what stops the operator amplifying sensor grain and
   // the banding a 10-bit target already carries.
   float threshold = max(p.sharpThreshold, 0.0);
   float threshold_gate = threshold > 0.0 ? smoothstep(threshold, threshold * 2.0 + 1e-5, abs(detail)) : 1.0;

   detail *= threshold_gate;

   int mode = int(round(p.sharpMode));
   float shaped = detail;

   if (mode == 0) {
      shaped = detail * adapt;
   } else if (mode == 2) {
      shaped = detail * mix(1.0, adapt, 0.35);
   } else if (mode == 3) {
      shaped = (tanh(detail * 4.0) * 0.25) * adapt;
   }

   bool depth_available = p.depthValid > 0.5;
   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   // Point-sample: the sky classify below is a strict compare on exactly 0, and
   // a bilinear fetch across a silhouette blends sky and geometry into a phantom
   // depth that carves a one-texel seam along the horizon.
   float raw_depth = depth_available ? depth_tex.sample(g_point_sampler, in.uv) : 1.0;
   float linear_z = linearize_depth(raw_depth, near_plane, far_plane);

   float depth_start = clamp(p.sharpDepthStart, 0.0, 1.0) * far_plane;
   float depth_end = max(clamp(p.sharpDepthEnd, 0.0, 1.0) * far_plane, depth_start + 1e-3);
   float depth_fade = depth_available ? 1.0 - smoothstep(depth_start, depth_end, linear_z) : 1.0;
   float near_boost = depth_available
      ? 1.0 + max(p.sharpDepthBoost, 0.0) * (1.0 - saturate(linear_z / max(depth_start, 1e-3)))
      : 1.0;

   // Reversed Z puts the sky at exactly zero, which is also the one region where
   // sharpening only ever finds compression noise.
   float sky_mask = (depth_available && raw_depth <= 0.0) ? 1.0 - saturate(p.sharpSkyMask) : 1.0;

   float highlight_protect = 1.0 - smoothstep(0.75, 1.0, center_luma) * saturate(p.sharpHighlightProtect);
   float shadow_protect = 1.0 - smoothstep(0.15, 0.0, center_luma) * saturate(p.sharpShadowProtect);

   // The coefficient of confusion is a pure function of depth, so recomputing it
   // here costs nothing and keeps detail from staying pin sharp on defocused
   // geometry - the same fade AO, GI and reflections take in the composite.
   bool dof_active = p.dofEnabled > 0.5 && depth_available && p.dofAmount > 0.0;
   float aspect = texture_size.x / max(texture_size.y, 1.0);
   float coc = dof_active ? dof_signed_coc(linear_z, max(p.dofCurrentFocus, 1e-3), aspect, p) : 0.0;
   float detail_retained = dof_active ? 1.0 - dof_coverage(coc) : 1.0;

   float gain = max(p.sharpAmount, 0.0) * highlight_protect * shadow_protect
      * depth_fade * near_boost * sky_mask * detail_retained;

   if (debug_view == 1) {
      return float4(saturate(float3(0.5 + shaped * gain * 6.0)), 1.0);
   }

   if (debug_view == 2) {
      return float4(saturate(float3(threshold_gate * adapt)), 1.0);
   }

   if (debug_view == 3) {
      return float4(saturate(float3(depth_fade * sky_mask * detail_retained)), 1.0);
   }

   float3 graded = center;

   if (p.clarityAmount > 0.0) {
      float3 blurred = clarity_tex.sample(g_linear_sampler, in.uv).rgb;
      float midtone_bell = 1.0 - pow(abs(2.0 * center_luma - 1.0), 2.0);
      float midtone_weight = mix(1.0, midtone_bell, saturate(p.clarityMidtone));

      graded += (center - blurred) * max(p.clarityAmount, 0.0) * midtone_weight * detail_retained;
      graded = max(graded, 0.0);
   }

   float graded_luma = luminance(graded);
   float sharpened_luma = sharp_apply_blend(graded_luma, shaped * gain, int(round(p.sharpBlendMode)));

   // Ringing control: the result may not leave the neighbourhood it came from by
   // more than the overshoot allowance, measured around the clarity-shifted base.
   float overshoot = max(p.sharpOvershoot, 0.0);
   float ring_shift = graded_luma - center_luma;
   float result_luma = clamp(sharpened_luma, ring_min + ring_shift - overshoot, ring_max + ring_shift + overshoot);

   float3 rgb_path = graded + (result_luma - graded_luma);
   float3 luma_path = graded * (result_luma / max(graded_luma, 1e-4));
   float3 result = mix(rgb_path, luma_path, saturate(p.sharpLumaOnly));

   return float4(saturate(result), 1.0);
}

// Deband. The scene target holds 1024 codes per channel, and the grade, the LUT
// and the tonemap all stretch tonal regions until the gaps between those codes
// become visible contours. Reconstructing the true value is only half of the
// job: an averaged value lands between two codes and the write snaps it straight
// back onto the code it came from, so the dither at the bottom of this pass is
// what lets the reconstruction survive quantisation as a spatial average.
