static inline float3 srgb_encode(float3 color) {
   float3 clamped = saturate(color);

   return select(clamped * 12.92,
                 1.055 * pow(clamped, float3(1.0 / 2.4)) - 0.055,
                 clamped > 0.0031308);
}

static inline float3 srgb_decode(float3 color) {
   float3 clamped = saturate(color);

   return select(clamped / 12.92,
                 pow((clamped + 0.055) / 1.055, float3(2.4)),
                 clamped > 0.04045);
}

constexpr sampler g_lut_sampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

// Half-texel inset: a table addressed edge-to-edge loses half a cell at each
// end, which reads as washed shadows and clipped whites.
static inline float3 lut_coord(float3 value, float size) {
   float scale = (size - 1.0) / size;
   float offset = 0.5 / size;

   return saturate(value) * scale + offset;
}

static inline float3 lut_fetch(texture3d<float> table, float3 value) {
   return table.sample(g_lut_sampler, lut_coord(value, float(table.get_width()))).rgb;
}

static inline float3 lut_pair(texture3d<float> table_a, texture3d<float> table_b,
                              float3 value, float blend) {
   float3 graded = lut_fetch(table_a, value);

   if (blend > 0.001) {
      graded = mix(graded, lut_fetch(table_b, value), saturate(blend));
   }

   return graded;
}

// Mix, protection masks and the saturation trim, all keyed in the space the
// table works in so a threshold actually engages.
static inline float3 lut_blend(float3 graded, float3 original, constant PSParams &p,
                               bool perceptual) {
   // Scene-referred linear keeps most geometry below luma 0.3, where a
   // display-referred threshold never engages, so the log stage keys on
   // perceptual luma instead.
   float original_luma = luminance(original);
   float source_luma = perceptual ? sqrt(max(original_luma, 0.0)) : original_luma;

   // The restore ratio is a ratio of two luminances and has to stay in one
   // space; source_luma is perceptual only so the thresholds below engage.
   if (p.lutPreserveLuma > 0.0) {
      float graded_luma = max(luminance(graded), 1e-4);
      float3 restored = graded * (max(original_luma, 0.0) / graded_luma);

      graded = mix(graded, restored, saturate(p.lutPreserveLuma));
   }

   if (p.lutSaturation != 1.0) {
      float grade_luma = luminance(graded);
      graded = max(mix(float3(grade_luma), graded, max(p.lutSaturation, 0.0)), 0.0);
   }

   float weight = saturate(p.lutMix);

   if (p.lutHighlightProtect > 0.0) {
      float highlight = smoothstep(0.55, 1.0, source_luma);
      weight *= mix(1.0, 1.0 - highlight, saturate(p.lutHighlightProtect));
   }

   if (p.lutShadowProtect > 0.0) {
      float shadow = 1.0 - smoothstep(0.0, 0.35, source_luma);
      weight *= mix(1.0, 1.0 - shadow, saturate(p.lutShadowProtect));
   }

   return mix(original, graded, weight);
}

// Auto exposure metering. The pass runs pre-grade off the intermediate copy of
// the scene, so adaptation never feeds back on its own output. Output is
// rgb.x = weighted log2 luma, rgb.y = the weight, and the CPU divides the two
// after the mip chain has reduced the 64x64 target to a single texel.
static inline float ae_meter_weight(float2 uv, float mode) {
   int meter_mode = int(round(mode));

   if (meter_mode == 1) {
      float radial = length(uv - 0.5) * 2.0;
      return smoothstep(0.9, 0.25, radial) + 0.05;
   }

   if (meter_mode == 2) {
      float radial = length(uv - 0.5);
      return smoothstep(0.22, 0.10, radial) + 0.02;
   }

   return 1.0;
}

static inline float ae_metered_luma(float3 sampled, constant PSParams &p) {
   float3 linear_color = decode_to_linear(sampled, p.sqrtEncoded);
   float floor_value = max(p.aeLumFloor, 1e-6);
   float ceil_value = max(p.aeLumCeil, floor_value + 1e-4);

   return clamp(luminance(linear_color), floor_value, ceil_value);
}

fragment float4 prismshade_ae_meter(VertexOut in [[stage_in]],
                                 texture2d<float> source [[texture(0)]],
                                 constant PSParams &p [[buffer(0)]]) {
   // Each of the 64x64 meter texels covers hundreds of source pixels, so a
   // single tap sees ~1/500 of the frame and the metered luma wanders as those
   // sparse points move under motion. Four taps spread across the texel's
   // footprint quadruple the coverage and settle the reading.
   float2 offset = 0.25 / float2(64.0, 64.0);

   float luma = ae_metered_luma(source.sample(g_linear_sampler, in.uv + offset * float2(-1.0, -1.0)).rgb, p);
   luma += ae_metered_luma(source.sample(g_linear_sampler, in.uv + offset * float2( 1.0, -1.0)).rgb, p);
   luma += ae_metered_luma(source.sample(g_linear_sampler, in.uv + offset * float2(-1.0,  1.0)).rgb, p);
   luma += ae_metered_luma(source.sample(g_linear_sampler, in.uv + offset * float2( 1.0,  1.0)).rgb, p);
   luma *= 0.25;

   float weight = ae_meter_weight(in.uv, p.aeMeterMode);

   return float4(log2(luma) * weight, weight, 0.0, 1.0);
}

fragment float4 prismshade_brightpass(VertexOut in [[stage_in]],
                                   texture2d<float> source [[texture(0)]],
                                   constant PSParams &p [[buffer(0)]]) {
   float2 texel = 1.0 / float2(source.get_width(), source.get_height());

   float3 accum = float3(0.0);
   accum += sample_linear(source, g_linear_sampler, in.uv + float2(-1.0, -1.0) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2( 1.0, -1.0) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2(-1.0,  1.0) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2( 1.0,  1.0) * texel, p.sqrtEncoded) * 0.25;

   // Bloom keys off the adapted image, so the brightpass sees the same
   // exposure the composite will apply rather than the raw scene.
   accum *= exp2(p.aeCurrentEV);

   float threshold = max(p.bloomThreshold, 0.0);
   float knee = 0.5;

   float brightness = max(max(accum.r, accum.g), accum.b);
   float soft = brightness - threshold + knee;
   soft = clamp(soft, 0.0, 2.0 * knee);
   soft = soft * soft / (4.0 * knee + 1e-4);
   float contribution = max(soft, brightness - threshold) / max(brightness, 1e-4);

   float3 bright = accum * contribution;

   return float4(bright, 1.0);
}

fragment float4 prismshade_downsample(VertexOut in [[stage_in]],
                                   texture2d<float> source [[texture(0)]]) {
   float2 texel = 1.0 / float2(source.get_width(), source.get_height());
   float2 uv = in.uv;

   float3 a = source.sample(g_linear_sampler, uv + texel * float2(-2.0,  2.0)).rgb;
   float3 b = source.sample(g_linear_sampler, uv + texel * float2( 0.0,  2.0)).rgb;
   float3 c = source.sample(g_linear_sampler, uv + texel * float2( 2.0,  2.0)).rgb;
   float3 d = source.sample(g_linear_sampler, uv + texel * float2(-2.0,  0.0)).rgb;
   float3 e = source.sample(g_linear_sampler, uv).rgb;
   float3 f = source.sample(g_linear_sampler, uv + texel * float2( 2.0,  0.0)).rgb;
   float3 g = source.sample(g_linear_sampler, uv + texel * float2(-2.0, -2.0)).rgb;
   float3 h = source.sample(g_linear_sampler, uv + texel * float2( 0.0, -2.0)).rgb;
   float3 i = source.sample(g_linear_sampler, uv + texel * float2( 2.0, -2.0)).rgb;
   float3 j = source.sample(g_linear_sampler, uv + texel * float2(-1.0,  1.0)).rgb;
   float3 k = source.sample(g_linear_sampler, uv + texel * float2( 1.0,  1.0)).rgb;
   float3 l = source.sample(g_linear_sampler, uv + texel * float2(-1.0, -1.0)).rgb;
   float3 m = source.sample(g_linear_sampler, uv + texel * float2( 1.0, -1.0)).rgb;

   float3 result = e * 0.125;
   result += (a + c + g + i) * 0.03125;
   result += (b + d + f + h) * 0.0625;
   result += (j + k + l + m) * 0.125;

   return float4(result, 1.0);
}

fragment float4 prismshade_upsample(VertexOut in [[stage_in]],
                                 texture2d<float> source [[texture(0)]]) {
   float2 texel = 1.0 / float2(source.get_width(), source.get_height());
   float2 uv = in.uv;
   float radius = 1.0;

   float3 result = source.sample(g_linear_sampler, uv + texel * float2(-1.0,  1.0) * radius).rgb * 1.0;
   result += source.sample(g_linear_sampler, uv + texel * float2( 0.0,  1.0) * radius).rgb * 2.0;
   result += source.sample(g_linear_sampler, uv + texel * float2( 1.0,  1.0) * radius).rgb * 1.0;
   result += source.sample(g_linear_sampler, uv + texel * float2(-1.0,  0.0) * radius).rgb * 2.0;
   result += source.sample(g_linear_sampler, uv).rgb * 4.0;
   result += source.sample(g_linear_sampler, uv + texel * float2( 1.0,  0.0) * radius).rgb * 2.0;
   result += source.sample(g_linear_sampler, uv + texel * float2(-1.0, -1.0) * radius).rgb * 1.0;
   result += source.sample(g_linear_sampler, uv + texel * float2( 0.0, -1.0) * radius).rgb * 2.0;
   result += source.sample(g_linear_sampler, uv + texel * float2( 1.0, -1.0) * radius).rgb * 1.0;

   result *= (1.0 / 16.0);

   return float4(result, 1.0);
}
