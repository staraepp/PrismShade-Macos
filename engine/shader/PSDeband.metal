constant float g_deband_lsb = 1.0 / 1023.0;

constant float g_deband_bayer[64] = {
    0.0, 32.0,  8.0, 40.0,  2.0, 34.0, 10.0, 42.0,
   48.0, 16.0, 56.0, 24.0, 50.0, 18.0, 58.0, 26.0,
   12.0, 44.0,  4.0, 36.0, 14.0, 46.0,  6.0, 38.0,
   60.0, 28.0, 52.0, 20.0, 62.0, 30.0, 54.0, 22.0,
    3.0, 35.0, 11.0, 43.0,  1.0, 33.0,  9.0, 41.0,
   51.0, 19.0, 59.0, 27.0, 49.0, 17.0, 57.0, 25.0,
   15.0, 47.0,  7.0, 39.0, 13.0, 45.0,  5.0, 37.0,
   63.0, 31.0, 55.0, 23.0, 61.0, 29.0, 53.0, 21.0
};

// An integer hash rather than fract(sin(...)): the sine argument reaches ~1.6e5
// at a 4K drawable, where float32 resolves it to about 0.008 rad and the fast
// sine's argument reduction is looser still, so the tap rotation degenerated
// toward the bottom right of the frame - exactly where structure in the tap
// direction would show.
static inline float deband_hash(uint2 pixel, uint seed) {
   uint h = pixel.x * 73856093u ^ pixel.y * 19349663u ^ seed * 83492791u;

   h ^= h >> 13;
   h *= 0x5bd1e995u;
   h ^= h >> 15;

   return float(h & 0x00FFFFFFu) / float(0x01000000u);
}

// Interleaved gradient noise scatters far better than a plain hash at the one
// code amplitude this pass works at. It is a SINGLE sample construction - its
// low discrepancy comes from this exact expression, so summing two shifted
// copies of it to force a triangular distribution destroys the spatial ordering
// that made it worth using. The triangular pair below takes one IGN sample and
// one independent hash instead, which keeps the shaping and still lands a TPDF
// amplitude.
static inline float deband_ign(float2 px) {
   return fract(52.9829189 * fract(dot(px, float2(0.06711056, 0.00583715))));
}

// Linear, with no constant term, which is what lets the curvature test below
// transform a difference of samples rather than transforming each sample.
static inline float3 deband_ycc(float3 c) {
   float y = dot(c, float3(0.25, 0.5, 0.25));

   return float3(y, c.r - c.b, c.g - 0.5 * (c.r + c.b));
}

// Debug view 5 replaces the scene with a banded gradient and debands that
// instead of the scene, which is the one reading that does not depend on the
// scene being redrawn this frame. It is a pure function of uv, so the taps below
// land on it too. The steps sit two codes apart, which is what a graded sky
// actually bands at and, more to the point, is inside the default luma
// threshold: a test pattern coarser than the shipped detection would only ever
// measure the detector refusing to engage. Sixty four steps across the frame
// puts the bands around twenty pixels wide, which is both what a real sky bands
// at and wide enough that the probe's block average cannot smooth the staircase
// away before the measurement sees it.
static inline float3 deband_fetch(texture2d<float> source, float2 uv, bool ramp) {
   if (ramp) {
      float step_index = floor(clamp(uv.x, 0.0, 1.0) * 64.0);

      return float3(step_index * 2.0 * g_deband_lsb);
   }

   return source.sample(g_point_sampler, uv).rgb;
}

// One symmetric pair of taps, accumulated without ever landing in an array. The
// offsets used to live in a float2[8] indexed by the loop counter, and because
// both loop bounds are runtime parameters the compiler could neither unroll nor
// promote it: the LLVM IR carried an alloca and a dynamically addressed load per
// tap, so the pass paid private memory traffic against four texture fetches.
//
// The statistic is the SECOND difference, |t+ + t- - 2*reference|, not the first.
// A first difference on a smooth ramp reads slope times radius, so it grows with
// the legitimate gradient and the detector refuses exactly the steep gradients
// that band worst - at the shipped defaults anything past 0.15 codes per pixel
// was rejected outright. The second difference is identically zero for a linear
// ramp of ANY slope and only responds to a step or a corner, which is the
// property that separates a staircase from an edge. The first difference is kept
// as a much looser hard reject so a genuine high contrast edge that happens to
// be locally linear is still protected.
struct DebandTap {
   float3 sum;
   float curvature_luma;
   float curvature_chroma;
   float edge_spread;
};

static inline DebandTap deband_pair(texture2d<float> source,
                                    float2 uv,
                                    float2 offset,
                                    float2 scale,
                                    bool ramp,
                                    float3 reference) {
   float3 plus = deband_fetch(source, uv + offset * scale, ramp);
   float3 minus = deband_fetch(source, uv - offset * scale, ramp);

   float3 curvature = deband_ycc(plus + minus - 2.0 * reference);
   float edge_plus = deband_ycc(plus - reference).x;
   float edge_minus = deband_ycc(minus - reference).x;

   DebandTap tap;

   tap.sum = plus + minus;
   tap.curvature_luma = abs(curvature.x);
   tap.curvature_chroma = max(abs(curvature.y), abs(curvature.z));
   tap.edge_spread = max(abs(edge_plus), abs(edge_minus));

   return tap;
}

static inline void deband_accumulate(DebandTap tap,
                                     thread float3 &mean_sum,
                                     thread float &curvature_luma,
                                     thread float &curvature_chroma,
                                     thread float &edge_spread) {
   mean_sum += tap.sum;
   curvature_luma = max(curvature_luma, tap.curvature_luma);
   curvature_chroma = max(curvature_chroma, tap.curvature_chroma);
   edge_spread = max(edge_spread, tap.edge_spread);
}

fragment float4 prismshade_deband(VertexOut in [[stage_in]],
                               texture2d<float> source [[texture(0)]],
                               depth2d<float> depth_tex [[texture(1)]],
                               constant PSParams &p [[buffer(0)]]) {
   float2 texture_size = float2(source.get_width(), source.get_height());
   float2 texel = 1.0 / max(texture_size, float2(1.0));
   float2 pixel = in.uv * texture_size;

   int debug_view = int(round(p.debandDebugView));
   bool ramp_test = debug_view == 5;

   float3 center = deband_fetch(source, in.uv, ramp_test);

   float split_position = clamp(p.debandSplitPos, 0.0, 1.0);

   if (debug_view == 4) {
      if (abs(in.uv.x - split_position) < texel.x * 1.5) {
         return float4(1.0, 1.0, 1.0, 1.0);
      }

      if (in.uv.x > split_position) {
         return float4(center, 1.0);
      }
   }

   float aspect = texture_size.x / max(texture_size.y, 1.0);

   // Radii are a fraction of screen height and the offset is corrected with
   // 1/aspect on x, so the tap ring stays a circle in pixels and a resize keeps
   // the look instead of rescaling it.
   float2 radius_scale = float2(1.0 / max(aspect, 1e-3), 1.0);

   float strength = saturate(p.debandStrength);
   int iterations = clamp(int(round(p.debandIterations)), 1, 4);
   int sample_mode = clamp(int(round(p.debandSampleMode)), 0, 2);
   float range = max(p.debandRange, 1.0) / 1080.0;
   float guard = saturate(p.debandGradientGuard);
   float max_delta = max(p.debandMaxDelta, 0.0) * g_deband_lsb;

   float phase = p.debandAnimate > 0.5 ? fmod(p.ssrFrameIndex, 64.0) : 0.0;

   bool depth_available = p.depthValid > 0.5;
   float sky_boost = max(p.debandSkyBoost, 0.0);
   float shadow_boost = max(p.debandShadowBoost, 0.0);
   float depth_fade = saturate(p.debandDepthFade);

   // Only fetch depth when something downstream actually consumes it.
   bool depth_needed = depth_available && (sky_boost > 0.0 || depth_fade > 0.0);
   float raw_depth = depth_needed ? depth_tex.sample(g_point_sampler, in.uv) : 1.0;

   // Reversed Z puts the sky at exactly zero, and the test is a strict compare
   // on that value - so it has to be a point fetch. Sampling it through the
   // linear sampler interpolated across every sky/geometry silhouette and lost
   // the sky classification in a one texel seam along the horizon, which is
   // precisely where sky banding is worst.
   bool is_sky = depth_needed && raw_depth <= 0.0;

   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   float linear_z = linearize_depth(raw_depth, near_plane, far_plane);

   float distance_gain = depth_needed ? mix(1.0, saturate(linear_z / far_plane), depth_fade) : 1.0;

   float center_luma = luminance(center);
   float shadow_weight = 1.0 - smoothstep(0.0, 0.5, center_luma);
   float highlight_protect = 1.0 - smoothstep(0.75, 1.0, center_luma) * saturate(p.debandHighlightProtect);

   // The boosts widen DETECTION, they do not scale the blend. As a multiplier on
   // the blend weight they were dead controls: the weight is saturated, and at
   // the shipped strength anything past about 0.18 produced a bit identical
   // image, so two thirds of both sliders did nothing. Classifying more of the
   // frame as flat is the lever that actually matters in sky and in shadow.
   float detection_gain = 1.0 + sky_boost * (is_sky ? 1.0 : 0.0) + shadow_boost * shadow_weight;

   float threshold_y = max(p.debandThresholdY, 0.0) * g_deband_lsb * detection_gain;
   float threshold_c = max(p.debandThresholdC, 0.0) * g_deband_lsb * detection_gain;

   float mask_gain = saturate(strength * highlight_protect * distance_gain);

   // The composite applies film grain before this pass ever sees the image, and
   // grain looks exactly like the detail the flatness test is trying to protect.
   // Low passing the reference raises the noise floor of the test rather than
   // letting grain defeat it outright.
   float prefilter = saturate(p.debandPrefilter);
   float3 reference = center;

   if (prefilter > 0.0 && !ramp_test) {
      float3 neighbourhood = source.sample(g_linear_sampler, in.uv + float2(texel.x, 0.0)).rgb
         + source.sample(g_linear_sampler, in.uv - float2(texel.x, 0.0)).rgb
         + source.sample(g_linear_sampler, in.uv + float2(0.0, texel.y)).rgb
         + source.sample(g_linear_sampler, in.uv - float2(0.0, texel.y)).rgb;

      reference = mix(center, neighbourhood * 0.25, prefilter);
   }

   float3 result = center;
   float3 last_mean = center;
   float flat_peak = 0.0;

   uint2 pixel_id = uint2(pixel);

   // Radii grow across iterations. That ordering is what makes the early out
   // safe: a neighbourhood that is already broken at the tightest radius is
   // broken at every wider one, so there is nothing left to find.
   for (int iteration = 0; iteration < iterations; iteration++) {
      float radius = range * float(iteration + 1) / float(iterations);
      float angle = deband_hash(pixel_id, uint(phase) * 4u + uint(iteration)) * 6.2831853;

      float2 axis = float2(cos(angle), sin(angle)) * radius;
      float2 perpendicular = float2(-axis.y, axis.x);
      float2 diagonal_a = (axis + perpendicular) * 0.7071068;
      float2 diagonal_b = (axis - perpendicular) * 0.7071068;

      DebandTap first = deband_pair(source, in.uv, axis, radius_scale, ramp_test, reference);

      float3 mean_sum = first.sum;
      float curvature_luma = first.curvature_luma;
      float curvature_chroma = first.curvature_chroma;
      float edge_spread = first.edge_spread;
      int tap_count = 2;

      if (sample_mode >= 1) {
         deband_accumulate(deband_pair(source, in.uv, perpendicular, radius_scale, ramp_test, reference),
                           mean_sum, curvature_luma, curvature_chroma, edge_spread);
         tap_count += 2;
      }

      if (sample_mode >= 2) {
         deband_accumulate(deband_pair(source, in.uv, diagonal_a, radius_scale, ramp_test, reference),
                           mean_sum, curvature_luma, curvature_chroma, edge_spread);
         deband_accumulate(deband_pair(source, in.uv, diagonal_b, radius_scale, ramp_test, reference),
                           mean_sum, curvature_luma, curvature_chroma, edge_spread);
         tap_count += 4;
      }

      float3 mean = mean_sum / float(tap_count);

      last_mean = mean;

      // A soft knee instead of a binary compare, so the mask does not pop
      // between neighbouring pixels as the camera moves and turn debanding into
      // a crawling patchwork. A zero threshold means the test is disabled, and
      // it means that for BOTH channels - the luma side used to read zero as
      // "reject everything", which silently turned the whole feature off.
      float knee_luma = threshold_y * (1.0 + guard * 2.0) + 1e-6;
      float knee_chroma = threshold_c * (1.0 + guard * 2.0) + 1e-6;

      float flat_luma = threshold_y > 0.0 ? 1.0 - smoothstep(threshold_y, knee_luma, curvature_luma) : 1.0;
      float flat_chroma = threshold_c > 0.0 ? 1.0 - smoothstep(threshold_c, knee_chroma, curvature_chroma) : 1.0;

      float edge_limit = max(threshold_y, g_deband_lsb) * 8.0;
      float edge_gate = 1.0 - smoothstep(edge_limit, edge_limit * 1.5, edge_spread);

      float flat = flat_luma * flat_chroma * edge_gate;

      flat_peak = max(flat_peak, flat);

      result = mix(result, mean, saturate(flat * mask_gain));

      if (flat <= 0.001) {
         break;
      }
   }

   // The safety rail: a soft gradient that was misread as a band can only ever
   // be moved this far, so a detection mistake stays a small error instead of a
   // smear.
   result = center + clamp(result - center, -max_delta, max_delta);

   if (debug_view == 1) {
      return float4(saturate(0.5 + (center - last_mean) * 48.0), 1.0);
   }

   if (debug_view == 2) {
      return float4(float3(saturate(flat_peak)), 1.0);
   }

   if (debug_view == 3) {
      return float4(saturate(0.5 + (result - center) * 64.0), 1.0);
   }

   int dither_mode = clamp(int(round(p.debandDitherMode)), 0, 3);
   float dither_amount = max(p.debandDitherAmount, 0.0) * g_deband_lsb;
   float noise = 0.0;

   if (dither_mode == 1) {
      int bayer_x = int(pixel.x) & 7;
      int bayer_y = int(pixel.y) & 7;

      // One code peak to peak. This carried a factor of two, which is two codes
      // of rectangular noise on a ten bit target - visible screen door on flat sky.
      noise = (g_deband_bayer[bayer_y * 8 + bayer_x] + 0.5) / 64.0 - 0.5;
   } else if (dither_mode == 2) {
      noise = hash_noise(pixel + phase) + hash_noise(pixel + phase + 17.13) - 1.0;
   } else if (dither_mode == 3) {
      noise = deband_ign(pixel) + deband_hash(pixel_id, uint(phase) + 977u) - 1.0;
   }

   // Dither only where the pass actually classified something as flat. The grade
   // runs about 2.5 times per present and the phase is per present, so the same
   // noise field would otherwise be added two or three times COHERENTLY - the
   // amplitude scales with the count, not its square root. In flat regions the
   // next grade's own smoothing takes most of it back; in detailed regions
   // nothing removes it, and the count varies frame to frame, so the noise floor
   // there flickered between two and three codes. Detail does not need dither
   // anyway, which is what makes this the cheap correct answer.
   result += noise * dither_amount * saturate(flat_peak);

   return float4(saturate(result), 1.0);
}
