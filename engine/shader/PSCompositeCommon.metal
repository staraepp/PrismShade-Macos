static inline float3 ao_apply(float3 color, float visibility, float3 indirect, int mode, float multi_bounce) {
   float3 shaded = ao_multi_bounce(visibility, saturate(color), multi_bounce);

   // The mode masks work in perceptual space: linear HDR luma keeps most
   // geometry below 0.3, where display-referred thresholds never engage and
   // every mode degenerates to plain multiply.
   float perceptual_luma = sqrt(max(luminance(color), 0.0));

   if (mode == 1) {
      // Lighting aware: bright surfaces are already lit, so pull the occlusion
      // back on them instead of dirtying highlights.
      float protect = smoothstep(0.45, 0.95, perceptual_luma);
      shaded = mix(shaded, float3(1.0), protect * 0.85);
   } else if (mode == 2) {
      // Ambient only: strongest where the scene is dark, which is where the
      // engine's flat ambient term dominates.
      float ambient_weight = 1.0 - smoothstep(0.2, 0.75, perceptual_luma);
      shaded = mix(float3(1.0), shaded, saturate(0.2 + 0.8 * ambient_weight));
   } else if (mode == 3) {
      // Darken only: full-strength occlusion in shadow, released across the
      // midtones so lit surfaces keep their contrast.
      float release = smoothstep(0.3, 0.85, perceptual_luma);
      shaded = mix(shaded, min(shaded * 1.5, float3(1.0)), release);
   }

   float3 occluded = color * shaded;

   // Bounce light lands mostly in creases, which are dark - modulating it by
   // the surface color there cancels it out. Keep a mild albedo tint only.
   float3 bounce_tint = mix(float3(1.0), saturate(color) * 2.0, 0.35);

   return occluded + indirect * bounce_tint;
}

// Bilinear upsample of the AO chain weighted by how close each tap's prepared
// depth is to the full-res pixel depth, so AO does not bleed across silhouettes
// when the AO passes run at Half or Quarter render scale.
static inline float4 ao_upsample(texture2d<float> ao_tex,
                                 texture2d<float> ao_prepared,
                                 float2 uv,
                                 float pixel_depth) {
   float2 ao_size = float2(ao_tex.get_width(), ao_tex.get_height());
   float2 ao_texel = 1.0 / max(ao_size, float2(1.0));

   float2 tap_grid = uv * ao_size - 0.5;
   float2 base_texel = floor(tap_grid);
   float2 lerp_fraction = tap_grid - base_texel;

   float depth_falloff = 6.0 / max(pixel_depth, 1e-3);

   float4 accumulated = float4(0.0);
   float total_weight = 0.0;

   for (int tap = 0; tap < 4; tap++) {
      float2 corner = float2(float(tap & 1), float((tap >> 1) & 1));
      float2 tap_uv = (base_texel + corner + 0.5) * ao_texel;

      float2 blend = mix(1.0 - lerp_fraction, lerp_fraction, corner);
      float bilinear_weight = blend.x * blend.y;

      float tap_depth = ao_prepared.sample(g_point_sampler, tap_uv).a;
      float depth_affinity = exp(-abs(tap_depth - pixel_depth) * depth_falloff);

      float weight = bilinear_weight * depth_affinity + 1e-5;

      accumulated += ao_tex.sample(g_point_sampler, tap_uv) * weight;
      total_weight += weight;
   }

   return accumulated / max(total_weight, 1e-5);
}

// SSR variant of the upsample above: identical kernel, tap depths from the
// SSR depth pyramid instead of a pack alpha - one channel instead of four.
static inline float4 ssr_upsample(texture2d<float> ao_tex,
                                  texture2d<float> ssr_depth,
                                 float2 uv,
                                 float pixel_depth) {
   float2 ao_size = float2(ao_tex.get_width(), ao_tex.get_height());
   float2 ao_texel = 1.0 / max(ao_size, float2(1.0));

   float2 tap_grid = uv * ao_size - 0.5;
   float2 base_texel = floor(tap_grid);
   float2 lerp_fraction = tap_grid - base_texel;

   float depth_falloff = 6.0 / max(pixel_depth, 1e-3);

   float4 accumulated = float4(0.0);
   float total_weight = 0.0;

   for (int tap = 0; tap < 4; tap++) {
      float2 corner = float2(float(tap & 1), float((tap >> 1) & 1));
      float2 tap_uv = (base_texel + corner + 0.5) * ao_texel;

      float2 blend = mix(1.0 - lerp_fraction, lerp_fraction, corner);
      float bilinear_weight = blend.x * blend.y;

      float tap_depth = ssr_depth.sample(g_point_sampler, tap_uv).r;
      float depth_affinity = exp(-abs(tap_depth - pixel_depth) * depth_falloff);

      float weight = bilinear_weight * depth_affinity;

      accumulated += ao_tex.sample(g_point_sampler, tap_uv) * weight;
      total_weight += weight;
   }

   if (total_weight < 1e-4) {
      return float4(0.0);
   }

   return accumulated / total_weight;
}

// Closer-neighbour normal reconstruction straight from the raw depth buffer,
// for the passes that run at full resolution and have no prepared pack.
static inline float3 scene_normal_from_depth(depth2d<float> depth_tex, float2 uv,
                                             float2 proj_scale, float near_plane, float far_plane) {
   float2 depth_size = float2(depth_tex.get_width(), depth_tex.get_height());
   float2 depth_texel = 1.0 / max(depth_size, float2(1.0));

   float center_z = linearize_depth(depth_tex.sample(g_point_sampler, uv), near_plane, far_plane);
   float3 center = ao_view_position(uv, center_z, proj_scale);

   float left_z = linearize_depth(depth_tex.sample(g_point_sampler, uv - float2(depth_texel.x, 0.0)), near_plane, far_plane);
   float right_z = linearize_depth(depth_tex.sample(g_point_sampler, uv + float2(depth_texel.x, 0.0)), near_plane, far_plane);
   float up_z = linearize_depth(depth_tex.sample(g_point_sampler, uv - float2(0.0, depth_texel.y)), near_plane, far_plane);
   float down_z = linearize_depth(depth_tex.sample(g_point_sampler, uv + float2(0.0, depth_texel.y)), near_plane, far_plane);

   float3 left = ao_view_position(uv - float2(depth_texel.x, 0.0), left_z, proj_scale);
   float3 right = ao_view_position(uv + float2(depth_texel.x, 0.0), right_z, proj_scale);
   float3 up = ao_view_position(uv - float2(0.0, depth_texel.y), up_z, proj_scale);
   float3 down = ao_view_position(uv + float2(0.0, depth_texel.y), down_z, proj_scale);

   float max_edge = max(center_z * 0.15, 0.3);
   float3 horizontal = abs(left_z - center_z) < abs(right_z - center_z) ? center - left : right - center;
   if (min(abs(left_z - center_z), abs(right_z - center_z)) > max_edge) {
      horizontal = float3(proj_scale.x * center_z * depth_texel.x * 2.0, 0.0, 0.0);
   }

   float3 vertical = abs(up_z - center_z) < abs(down_z - center_z) ? center - up : down - center;
   if (min(abs(up_z - center_z), abs(down_z - center_z)) > max_edge) {
      vertical = float3(0.0, proj_scale.y * center_z * depth_texel.y * 2.0, 0.0);
   }

   return normalize(cross(horizontal, vertical));
}


// ---------------------------------------------------------------------------
// Color grading suite. The creative chain runs in a log-encoded working space:
// the scene is linear HDR here, where most geometry sits below luma 0.3 and a
// display-referred threshold never engages. Every stage sits behind a flag bit
// the CPU resolves once per frame, so a neutral stage costs one uniform compare
// instead of its arithmetic, and a fully neutral grade returns the input
// untouched rather than surviving a lossy log round trip.
// ---------------------------------------------------------------------------

constant float kCgLogMin = -10.0;
constant float kCgLogMax = 6.5;

constant uint kCgFlagMatrix     = 1u << 0;
constant uint kCgFlagWheels     = 1u << 1;
constant uint kCgFlagCurve      = 1u << 2;
constant uint kCgFlagLevels     = 1u << 3;
constant uint kCgFlagHsl        = 1u << 4;
constant uint kCgFlagSaturation = 1u << 5;
constant uint kCgFlagSplitTone  = 1u << 6;

constant uint kCgFlagLogStages = kCgFlagWheels | kCgFlagCurve | kCgFlagLevels
   | kCgFlagHsl | kCgFlagSaturation | kCgFlagSplitTone;

static inline bool cg_flag(constant PSParams &p, uint bit) {
   return (uint(p.cgFlags) & bit) != 0u;
}

static inline float3 cg_matrix_apply(float3 color, constant PSParams &p) {
   return float3(dot(p.cgMatrixRow0.xyz, color) + p.cgMatrixRow0.w,
                 dot(p.cgMatrixRow1.xyz, color) + p.cgMatrixRow1.w,
                 dot(p.cgMatrixRow2.xyz, color) + p.cgMatrixRow2.w);
}

static inline float3 cg_log_encode(float3 color, float pivot) {
   float3 ratio = max(color, 1e-7) / pivot;
   return (log2(ratio) - kCgLogMin) / (kCgLogMax - kCgLogMin);
}

static inline float3 cg_log_decode(float3 value, float pivot) {
   return pivot * exp2(value * (kCgLogMax - kCgLogMin) + kCgLogMin);
}

static inline float3 cg_range_weights(float value, float shadow_end, float highlight_start) {
   float shadow = 1.0 - smoothstep(0.0, max(shadow_end, 1e-3), value);
   float highlight = smoothstep(min(highlight_start, 0.999), 1.0, value);
   float mid = saturate(1.0 - shadow - highlight);

   return float3(shadow, mid, highlight);
}

static inline float3 cg_wheels(float3 value, constant PSParams &p) {
   float3 lift = (p.lift.xyz + p.lift.w) * p.cgWheelStrength;
   float3 gamma_power = max(p.gamma.xyz + p.gamma.w, 1e-3);
   float3 gain = p.gain.xyz + p.gain.w;

   if (int(round(p.cgWheelMode)) == 0) {
      float3 slope = max(value * gain + lift, 0.0);
      return pow(slope, 1.0 / gamma_power);
   }

   float3 weights = cg_range_weights(dot(value, luma_weights), p.cgRangeShadow, p.cgRangeHighlight);

   float3 shadowed = value + lift * weights.x;
   float3 gammaed = mix(shadowed, pow(max(shadowed, 0.0), 1.0 / gamma_power), weights.y);

   return mix(gammaed, gammaed * mix(float3(1.0), gain, p.cgWheelStrength), weights.z);
}

static inline float cg_tone_curve(float value, constant PSParams &p) {
   float shaped = (value - 0.5) * p.cgContrast + 0.5;

   float low = saturate(1.0 - shaped * 2.0);
   float high = saturate(shaped * 2.0 - 1.0);

   shaped -= p.cgToe * low * low * 0.5;
   shaped -= p.cgShoulder * high * high * 0.5;
   shaped += p.cgShadowLift * low * 0.5;

   return shaped;
}

static inline float3 cg_levels(float3 value, constant PSParams &p) {
   float span = max(p.cgLevelsWhiteIn - p.cgLevelsBlackIn, 1e-4);
   float3 normalized = (value - p.cgLevelsBlackIn) / span;
   float3 shaped = pow(max(normalized, 0.0), 1.0 / max(p.cgLevelsGamma, 1e-3));

   return p.cgLevelsBlackOut + shaped * (p.cgLevelsWhiteOut - p.cgLevelsBlackOut);
}

static inline float3 cg_rgb_to_hsv(float3 color) {
   float peak = max(max(color.r, color.g), color.b);
   float base = min(min(color.r, color.g), color.b);
   float span = peak - base;

   float hue = 0.0;

   if (span > 1e-6) {
      if (peak == color.r) {
         hue = fract((color.g - color.b) / span / 6.0);
      } else if (peak == color.g) {
         hue = ((color.b - color.r) / span + 2.0) / 6.0;
      } else {
         hue = ((color.r - color.g) / span + 4.0) / 6.0;
      }
   }

   float saturation = peak > 1e-6 ? span / peak : 0.0;

   return float3(hue, saturation, peak);
}

static inline float3 cg_hsv_to_rgb(float3 hsv) {
   float3 offsets = fract(hsv.x + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0;
   float3 shaped = saturate(abs(offsets - 3.0) - 1.0);

   return hsv.z * mix(float3(1.0), shaped, hsv.y);
}

static inline float3 cg_hue_bands(float3 color, constant PSParams &p) {
   float3 hsv = cg_rgb_to_hsv(max(color, 0.0));

   float centres[8] = {0.0, 30.0, 60.0, 120.0, 180.0, 240.0, 270.0, 300.0};
   float shifts[8] = {p.cgHueShiftRed, p.cgHueShiftOrange, p.cgHueShiftYellow, p.cgHueShiftGreen,
                      p.cgHueShiftCyan, p.cgHueShiftBlue, p.cgHueShiftViolet, p.cgHueShiftMagenta};
   float sats[8] = {p.cgHueSatRed, p.cgHueSatOrange, p.cgHueSatYellow, p.cgHueSatGreen,
                    p.cgHueSatCyan, p.cgHueSatBlue, p.cgHueSatViolet, p.cgHueSatMagenta};
   float lums[8] = {p.cgHueLumRed, p.cgHueLumOrange, p.cgHueLumYellow, p.cgHueLumGreen,
                    p.cgHueLumCyan, p.cgHueLumBlue, p.cgHueLumViolet, p.cgHueLumMagenta};

   float degrees = hsv.x * 360.0;

   float shift_sum = 0.0;
   float sat_sum = 0.0;
   float lum_sum = 0.0;
   float weight_sum = 0.0;

   for (int band = 0; band < 8; band++) {
      float distance = abs(degrees - centres[band]);
      distance = min(distance, 360.0 - distance);

      float weight = max(0.0, 1.0 - distance / 45.0);

      shift_sum += shifts[band] * weight;
      sat_sum += sats[band] * weight;
      lum_sum += lums[band] * weight;
      weight_sum += weight;
   }

   float inverse = weight_sum > 1e-4 ? 1.0 / weight_sum : 0.0;
   float shift = shift_sum * inverse;
   float saturation = weight_sum > 1e-4 ? sat_sum * inverse : 1.0;
   float luma_scale = lum_sum * inverse;

   hsv.x = fract(hsv.x + (shift + p.cgHueShiftGlobal) / 360.0);
   hsv.y = saturate(hsv.y * saturation);
   hsv.z = max(hsv.z * (1.0 + luma_scale), 0.0);

   return cg_hsv_to_rgb(hsv);
}

static inline float3 cg_saturation(float3 color, constant PSParams &p, float3 weights) {
   float gray = dot(color, luma_weights);

   float peak = max(max(color.r, color.g), color.b);
   float base = min(min(color.r, color.g), color.b);
   float chroma = saturate(peak - base);

   float ranged = p.cgSatShadows * weights.x + p.cgSatMidtones * weights.y + p.cgSatHighlights * weights.z;
   float vibrance = 1.0 + p.cgVibrance * (1.0 - chroma);

   return mix(float3(gray), color, max(ranged * vibrance, 0.0));
}

static inline float3 cg_split_tone(float3 color, constant PSParams &p) {
   float key = saturate(dot(color, luma_weights) + p.cgSplitBalance);

   float3 shadow_tint = (float3(p.cgSplitShadowR, p.cgSplitShadowG, p.cgSplitShadowB) - 0.5) * 2.0;
   float3 highlight_tint = (float3(p.cgSplitHighR, p.cgSplitHighG, p.cgSplitHighB) - 0.5) * 2.0;

   return color + mix(shadow_tint, highlight_tint, key) * p.cgSplitStrength * 0.25;
}

static inline float3 cg_grade(float3 linear_color, constant PSParams &p) {
   float3 graded = linear_color;

   if (cg_flag(p, kCgFlagMatrix)) {
      graded = max(cg_matrix_apply(graded, p), 0.0);
   }

   bool wants_log = (uint(p.cgFlags) & kCgFlagLogStages) != 0u
      || p.cgPreserveLuma > 0.0
      || p.cgAmount < 1.0;

   if (!wants_log) {
      return graded;
   }

   float pivot = max(p.cgLogPivot, 1e-3);
   float3 encoded = cg_log_encode(graded, pivot);
   float3 original = encoded;
   // Grade amount fades the whole grade, the white balance, mixer and offset
   // matrix included, so it blends toward the color from before the matrix.
   float3 ungraded = cg_log_encode(linear_color, pivot);

   if (cg_flag(p, kCgFlagWheels)) {
      encoded = cg_wheels(encoded, p);
   }

   if (cg_flag(p, kCgFlagCurve)) {
      encoded = float3(cg_tone_curve(encoded.r, p),
                       cg_tone_curve(encoded.g, p),
                       cg_tone_curve(encoded.b, p));
   }

   if (cg_flag(p, kCgFlagLevels)) {
      encoded = cg_levels(encoded, p);
   }

   if (cg_flag(p, kCgFlagHsl)) {
      encoded = cg_hue_bands(encoded, p);
   }

   if (cg_flag(p, kCgFlagSaturation)) {
      float3 weights = cg_range_weights(dot(encoded, luma_weights), p.cgRangeShadow, p.cgRangeHighlight);
      encoded = cg_saturation(encoded, p, weights);
   }

   if (cg_flag(p, kCgFlagSplitTone)) {
      encoded = cg_split_tone(encoded, p);
   }

   if (p.cgPreserveLuma > 0.0) {
      float before = max(dot(original, luma_weights), 1e-4);
      float after = max(dot(encoded, luma_weights), 1e-4);
      encoded = mix(encoded, encoded * (before / after), saturate(p.cgPreserveLuma));
   }

   encoded = mix(ungraded, encoded, saturate(p.cgAmount));

   return max(cg_log_decode(encoded, pivot), 0.0);
}

// Depth of field. Blur radii are carried as a fraction of screen HEIGHT rather
// than in pixels, so a window resize keeps the look instead of rescaling it,
// and the gather never needs to know the full-res dimensions it no longer has.
