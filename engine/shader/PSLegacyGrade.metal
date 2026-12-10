static inline float3 white_balance(float3 color, float temperature, float tint) {
   float warm = temperature * 0.18;
   float3 temp_gain = float3(1.0 + warm, 1.0, 1.0 - warm);

   float green_magenta = tint * 0.14;
   float3 tint_gain = float3(1.0 + green_magenta * 0.5, 1.0 - green_magenta, 1.0 + green_magenta * 0.5);

   return color * temp_gain * tint_gain;
}

static inline float3 apply_cdl(float3 color, float3 gain, float3 lift, float3 gamma_power) {
   float3 slope_offset = max(color * gain + lift, 0.0);
   float3 safe_gamma = max(gamma_power, float3(1e-3));
   return pow(slope_offset, 1.0 / safe_gamma);
}

static inline float3 tonemap_aces(float3 x) {
   float a = 2.51;
   float b = 0.03;
   float c = 2.43;
   float d = 0.59;
   float e = 0.14;
   return saturate((x * (a * x + b)) / (x * (c * x + d) + e));
}

static inline float3 tonemap_agx(float3 x) {
   float3 v = max(x, 0.0);
   v = pow(v, float3(1.0 / 1.35));

   float3 numerator = v * (v * 0.9036 + 0.018);
   float3 denominator = v * (v * 0.8060 + 0.347) + 0.0468;
   float3 mapped = numerator / denominator;

   return saturate(pow(max(mapped, 0.0), float3(1.35)));
}

static inline float3 tonemap_reinhard_extended(float3 x) {
   float white = 4.0;
   float3 numerator = x * (1.0 + x / (white * white));
   return saturate(numerator / (1.0 + x));
}

static inline float3 tonemap_hejl(float3 x) {
   float3 v = max(x - 0.004, 0.0);
   float3 mapped = (v * (6.2 * v + 0.5)) / (v * (6.2 * v + 1.7) + 0.06);
   return pow(saturate(mapped), float3(2.2));
}

static inline float3 apply_tonemap(float3 color, int mode) {
   if (mode == 1) {
      return tonemap_aces(color);
   }

   if (mode == 2) {
      return tonemap_agx(color);
   }

   if (mode == 3) {
      return tonemap_reinhard_extended(color);
   }

   if (mode == 4) {
      return tonemap_hejl(color);
   }

   return saturate(color);
}

static inline float hash_noise(float2 p) {
   float3 seed = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
   seed += dot(seed, seed.yzx + 33.33);
   return fract((seed.x + seed.y) * seed.z);
}

static inline float compute_ssao(depth2d<float> depth_tex, float2 uv, float center_z,
                                 float radius, float intensity, float near_plane, float far_plane) {
   if (intensity < 0.01) {
      return 1.0;
   }

   float occlusion = 0.0;
   float bias = 0.5;

   for (int tap = 0; tap < 8; tap++) {
      float angle = (float(tap) / 8.0) * 6.2831853;
      float ring = radius * (0.4 + 0.6 * fract(float(tap) * 0.61803));
      float2 offset = float2(cos(angle), sin(angle)) * ring;

      float sample_d = depth_tex.sample(g_depth_sampler, uv + offset);
      float sample_z = linearize_depth(sample_d, near_plane, far_plane);

      float delta = center_z - sample_z;
      float range_check = smoothstep(0.0, 1.0, radius * 40.0 / max(abs(delta), 1e-3));

      if (delta > bias) {
         occlusion += range_check;
      }
   }

   occlusion = occlusion / 8.0;
   return saturate(1.0 - occlusion * intensity);
}


// Ambient occlusion + indirect lighting. View-space hemisphere sampling against
// depth-reconstructed normals, written to a half or full res RGBA16Float target
// as rgb = bounce color, a = visibility, then bilaterally blurred before the
// composite reads it.


// One prepared texture feeds the whole AO chain: rgb = linear scene color for
// the bounce gather, a = linearized view depth. Every hemisphere tap then costs
// a single fetch from a small RGBA16Float target instead of two scattered
// full-resolution reads plus a per-tap linearize.
