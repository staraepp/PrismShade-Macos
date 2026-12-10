struct FlareStreakArgs {
   float4 direction_stride;
   float4 shape;
};

static inline float flare_max3(float3 value) {
   return max(max(value.r, value.g), value.b);
}

// The knee has to scale with the threshold. A constant 0.5 against a linear
// range whose ceiling is 1.0 makes over half the dial knee, so "sources
// brighter than the threshold" quietly became "sources brighter than half of it".
static inline float flare_soft_knee(float brightness, float threshold) {
   float knee = max(threshold * 0.5, 0.02);
   float soft = clamp(brightness - threshold + knee, 0.0, 2.0 * knee);
   soft = soft * soft / (4.0 * knee + 1e-4);

   return max(soft, brightness - threshold) / max(brightness, 1e-4);
}

// Angular profile of an n-sided aperture, normalised so a circle returns 1.
// Ghosts are gathered rather than scattered, so this shapes their falloff into
// facets instead of producing a true polygonal bokeh - it is what an aperture
// costs when the source position is not known per pixel.
static inline float flare_aperture_profile(float angle, float blades, float rotation) {
   if (blades < 2.5) {
      return 1.0;
   }

   float sides = floor(blades);
   float wedge = 6.2831853 / sides;
   float local = fmod(angle - rotation + 6.2831853 * 4.0, wedge) - wedge * 0.5;

   return cos(wedge * 0.5) / max(cos(local), 1e-3);
}

static inline float2 flare_barrel(float2 uv, float amount) {
   float2 centered = uv - 0.5;
   float radius_sq = dot(centered, centered);

   return 0.5 + centered * (1.0 + amount * radius_sq);
}

static inline float flare_border_fade(float2 uv, float fade) {
   if (fade <= 0.0) {
      return 1.0;
   }

   float2 centered = abs(uv - 0.5) * 2.0;
   float edge = max(centered.x, centered.y);

   return 1.0 - saturate((edge - (1.0 - fade)) / max(fade, 1e-3));
}

fragment float4 prismshade_flare_prepare(VertexOut in [[stage_in]],
                                      texture2d<float> source [[texture(0)]],
                                      depth2d<float> depth_tex [[texture(1)]],
                                      constant PSParams &p [[buffer(0)]]) {
   float2 texel = 1.0 / float2(source.get_width(), source.get_height());

   // The box footprint is the first line of defence against flare shimmer: a
   // single tap on a small specular hit pops in and out between frames.
   float3 accum = float3(0.0);
   accum += sample_linear(source, g_linear_sampler, in.uv + float2(-1.0, -1.0) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2( 1.0, -1.0) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2(-1.0,  1.0) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2( 1.0,  1.0) * texel, p.sqrtEncoded) * 0.25;

   accum *= exp2(p.aeCurrentEV);

   float source_luma = luminance(accum);
   accum = max(mix(float3(source_luma), accum, p.flareSaturation), 0.0);

   float brightness = flare_max3(accum);
   float3 bright = accum * flare_soft_knee(brightness, max(p.flareThreshold, 0.0));

   float peak = flare_max3(bright);
   float ceiling = max(p.flareClampMax, 0.01);

   if (peak > ceiling) {
      bright *= ceiling / peak;
   }

   float mask = 1.0;

   if (p.depthValid > 0.5 && p.flareDepthMask > 0.5) {
      // Point-sampled: a bilinear depth fetch into a downscaled target averages
      // across silhouettes and describes a surface that does not exist.
      float raw_depth = depth_tex.sample(g_point_sampler, in.uv);
      float near_plane = max(p.depthNear, 1e-3);
      float far_plane = max(p.depthFar, near_plane + 1.0);
      float linear_z = linearize_depth(raw_depth, near_plane, far_plane);

      float is_sky = raw_depth <= 1e-6 ? 1.0 : 0.0;
      mask *= mix(1.0, 1.0 - is_sky, saturate(p.flareSkyMask));

      if (p.flareDepthFade > 0.0) {
         float distance_weight = saturate(linear_z / max(far_plane * 0.5, 1.0));
         mask *= mix(1.0, 1.0 - distance_weight, saturate(p.flareDepthFade));
      }
   }

   float radius = length(in.uv - 0.5) * 1.4142136;
   float localization = clamp(p.flareLocalization, -1.0, 1.0);

   if (localization > 0.0) {
      mask *= mix(1.0, 1.0 - saturate(radius), localization);
   } else if (localization < 0.0) {
      mask *= mix(1.0, saturate(radius), -localization);
   }

   return float4(bright * mask, mask);
}

fragment float4 prismshade_flare_streak(VertexOut in [[stage_in]],
                                     texture2d<float> source [[texture(0)]],
                                     constant PSParams &p [[buffer(0)]],
                                     constant FlareStreakArgs &args [[buffer(1)]]) {
   float2 direction = args.direction_stride.xy;
   float stride = args.direction_stride.z;
   float attenuation = args.direction_stride.w;

   float dispersion = args.shape.x;
   float lod = args.shape.y;
   float symmetric = args.shape.z;
   float energy = args.shape.w;

   bool disperse = dispersion > 0.001;

   float3 accum = float3(0.0);
   float weight_total = 0.0;

   for (int tap = 0; tap < 4; tap++) {
      float weight = pow(attenuation, float(tap));
      float2 offset = direction * (stride * float(tap));

      for (int side = 0; side < 2; side++) {
         if (side == 1 && symmetric > 0.5) {
            continue;
         }

         float2 signed_offset = side == 0 ? offset : -offset;
         float2 uv = in.uv + signed_offset;
         float3 tap_color;

         if (disperse) {
            // Hue drifts along the streak because the three channels sample
            // from different distances. The tint alone reads as a coloured
            // smear; this is what reads as a lens.
            tap_color.r = source.sample(g_trilinear_sampler, in.uv + signed_offset * (1.0 + dispersion), level(lod)).r;
            tap_color.g = source.sample(g_trilinear_sampler, uv, level(lod)).g;
            tap_color.b = source.sample(g_trilinear_sampler, in.uv + signed_offset * (1.0 - dispersion), level(lod)).b;
         } else {
            tap_color = source.sample(g_trilinear_sampler, uv, level(lod)).rgb;
         }

         accum += tap_color * weight;
         weight_total += weight;
      }
   }

   if (weight_total > 0.0) {
      accum *= energy / weight_total;
   }

   return float4(accum, 1.0);
}

fragment float4 prismshade_flare_ghosts(VertexOut in [[stage_in]],
                                     texture2d<float> prepared [[texture(0)]],
                                     constant PSParams &p [[buffer(0)]]) {
   float2 uv = in.uv;
   float2 ghost_vector = (0.5 - uv) * max(p.ghostDispersal, 0.0);

   float3 tint_inner = float3(p.ghostTintInR, p.ghostTintInG, p.ghostTintInB);
   float3 tint_outer = float3(p.ghostTintOutR, p.ghostTintOutG, p.ghostTintOutB);

   float ca = max(p.ghostCA, 0.0);
   bool disperse = ca > 0.001;

   // The pack carries its full chain so the engine can read a 1x1 average of the
   // bright source back, but the ghosts only want the first levels of it.
   float mip_span = clamp(float(prepared.get_num_mip_levels()) - 1.0, 0.0, (float)(PS_FLARE_GHOST_MIPS - 1));
   float base_lod = saturate(p.ghostSize) * mip_span * 0.6;
   float falloff_lod = saturate(p.ghostSizeFalloff) * mip_span * 0.25;

   int count = int(clamp(round(p.ghostCount), 0.0, 12.0));

   float3 accum = float3(0.0);

   if (p.ghostEnabled > 0.5) {
      for (int index = 1; index <= count; index++) {
         float step = float(index);
         float2 offset = ghost_vector * step;
         float2 sample_uv = flare_barrel(uv + offset, p.ghostDistortion);

         float lod = clamp(base_lod + falloff_lod * (step - 1.0), 0.0, mip_span);

         float3 tap;

         if (disperse) {
            tap.r = prepared.sample(g_trilinear_sampler, flare_barrel(uv + offset * (1.0 + ca), p.ghostDistortion), level(lod)).r;
            tap.g = prepared.sample(g_trilinear_sampler, sample_uv, level(lod)).g;
            tap.b = prepared.sample(g_trilinear_sampler, flare_barrel(uv + offset * (1.0 - ca), p.ghostDistortion), level(lod)).b;
         } else {
            tap = prepared.sample(g_trilinear_sampler, sample_uv, level(lod)).rgb;
         }

         float2 centered = sample_uv - 0.5;
         float radial = saturate(1.0 - length(centered) * 1.4142136);
         float angle = atan2(centered.y, centered.x);
         float facet = mix(1.0, flare_aperture_profile(angle, p.ghostBlades, 0.0), 0.35);

         float ramp = saturate((step - 1.0) / max(float(count) - 1.0, 1.0));
         float3 tint = mix(tint_inner, tint_outer, ramp);

         float softness = mix(1.0, radial, saturate(p.ghostSoftness));

         accum += tap * tint * (pow(radial, 2.0) * facet * softness * max(p.ghostAmount, 0.0));
      }
   }

   if (p.haloEnabled > 0.5 && p.haloAmount > 0.0) {
      float2 centered = uv - 0.5;
      float distance_to_center = length(centered);
      float2 direction = distance_to_center > 1e-5 ? centered / distance_to_center : float2(0.0, 1.0);

      float radius = max(p.haloRadius, 0.01);
      float thickness = max(p.haloThickness, 0.01);
      float ring = 1.0 - saturate(abs(distance_to_center - radius) / thickness);
      ring = pow(ring, mix(1.0, 3.0, saturate(p.haloSoftness)));

      if (ring > 0.001) {
         float halo_ca = max(p.haloCA, 0.0);
         float2 base_uv = flare_barrel(uv - direction * radius, p.haloDistortion);

         float3 halo;
         halo.r = prepared.sample(g_trilinear_sampler, flare_barrel(uv - direction * radius * (1.0 + halo_ca), p.haloDistortion), level(mip_span * 0.4)).r;
         halo.g = prepared.sample(g_trilinear_sampler, base_uv, level(mip_span * 0.4)).g;
         halo.b = prepared.sample(g_trilinear_sampler, flare_barrel(uv - direction * radius * (1.0 - halo_ca), p.haloDistortion), level(mip_span * 0.4)).b;

         float shift = clamp(p.haloTintShift, -1.0, 1.0);
         float3 halo_tint = mix(tint_outer, tint_inner, saturate(shift * 0.5 + 0.5));

         accum += halo * halo_tint * (ring * p.haloAmount);
      }
   }

   return float4(accum, 1.0);
}

static inline float flare_hash(float2 position) {
   return fract(sin(dot(position, float2(127.1, 311.7))) * 43758.5453);
}

static inline float flare_value_noise(float2 position) {
   float2 cell = floor(position);
   float2 local = fract(position);
   float2 weight = local * local * (3.0 - 2.0 * local);

   float a = flare_hash(cell);
   float b = flare_hash(cell + float2(1.0, 0.0));
   float c = flare_hash(cell + float2(0.0, 1.0));
   float d = flare_hash(cell + float2(1.0, 1.0));

   return mix(mix(a, b, weight.x), mix(c, d, weight.x), weight.y);
}

// Three patterns rather than one: real lens grime is smudge, wipe streaks or
// dust, and they modulate a flare in visibly different ways.
static inline float flare_dirt_mask(float2 uv, float aspect, constant PSParams &p) {
   float angle = p.dirtRotation * 0.0174533;
   float2 centered = (uv - 0.5) * float2(aspect, 1.0);
   float2 rotated = float2(centered.x * cos(angle) - centered.y * sin(angle),
                           centered.x * sin(angle) + centered.y * cos(angle));

   float scale = max(p.dirtScale, 0.1);
   int style = int(round(clamp(p.dirtSource, 0.0, 2.0)));

   float mask = 0.0;

   if (style == 1) {
      float2 stretched = rotated * float2(scale * 0.35, scale * 3.0);
      mask = flare_value_noise(stretched) * 0.65 + flare_value_noise(stretched * 2.3) * 0.35;
   } else if (style == 2) {
      float2 dense = rotated * scale * 6.0;
      float speck = flare_value_noise(dense);
      mask = saturate((speck - 0.72) / 0.28);
      mask += flare_value_noise(dense * 0.4) * 0.25;
   } else {
      float2 base = rotated * scale;
      mask = flare_value_noise(base) * 0.55
           + flare_value_noise(base * 2.1) * 0.30
           + flare_value_noise(base * 4.7) * 0.15;
   }

   mask = saturate(mask);

   float softness = saturate(p.dirtSoftness);
   float contrast = max(p.dirtContrast, 0.01);

   mask = pow(mask, contrast);
   mask = mix(smoothstep(0.15, 0.85, mask), mask, softness);

   return mask;
}

fragment float4 prismshade_flare_resolve(VertexOut in [[stage_in]],
                                      texture2d<float> streak_tex [[texture(0)]],
                                      texture2d<float> ghost_tex [[texture(1)]],
                                      texture2d<float> history_tex [[texture(2)]],
                                      texture2d<float> prepared [[texture(3)]],
                                      constant PSParams &p [[buffer(0)]]) {
   float3 streak = float3(0.0);
   float3 ghosts = float3(0.0);

   if (p.streakEnabled > 0.5 && p.streakAmount > 0.0) {
      float3 raw = streak_tex.sample(g_linear_sampler, in.uv).rgb;
      float3 tint = float3(p.streakColorR, p.streakColorG, p.streakColorB);

      raw = pow(max(raw, 0.0), max(p.streakCurve, 0.1));
      streak = raw * tint * p.streakAmount;
   }

   if (p.ghostEnabled > 0.5 || p.haloEnabled > 0.5) {
      // ghostAmount is applied inside the ghost loop, not here: the halo shares
      // this texture, and weighting the pair would let the ghost slider mute it.
      ghosts = ghost_tex.sample(g_linear_sampler, in.uv).rgb;
   }

   float3 flare = (streak + ghosts) * flare_border_fade(in.uv, saturate(p.flareEdgeFade));

   float dirt = 0.0;

   if (p.dirtEnabled > 0.5) {
      float2 size = float2(streak_tex.get_width(), streak_tex.get_height());
      float aspect = size.x / max(size.y, 1.0);
      dirt = flare_dirt_mask(in.uv, aspect, p);

      float amount = saturate(p.dirtAmount);
      int mode = int(round(clamp(p.dirtBlendMode, 0.0, 2.0)));

      if (mode == 1) {
         flare += flare * dirt * amount * 2.0;
      } else if (mode == 2) {
         // Screen is only defined on 0-1. The flare is unbounded here, and
         // 1-(1-3)(1-1.5) lands on zero, punching black holes exactly at the
         // brightest points. Screen the saturated part, carry the excess.
         float3 base = saturate(flare);
         float3 excess = max(flare - 1.0, 0.0);

         flare = 1.0 - (1.0 - base) * (1.0 - saturate(base * dirt * amount)) + excess;
      } else {
         flare *= mix(1.0, dirt * 2.0, amount);
      }
   }

   flare = max(flare * max(p.flareIntensity, 0.0), 0.0);

   // History is only trustworthy once it has been resolved at least one frame.
   // A private texture's contents are undefined, so an unprimed blend is a
   // one-frame garbage flash, not a smooth start.
   float history_weight = clamp(p.flareTemporal, 0.0, 0.95);

   if (history_weight > 0.001) {
      float3 history = history_tex.sample(g_linear_sampler, in.uv).rgb;
      flare = mix(flare, history, history_weight);
   }

   int debug_view = int(round(clamp(p.flareDebugView, 0.0, 7.0)));

   if (debug_view == 2) {
      return float4(prepared.sample(g_trilinear_sampler, in.uv, level(0.0)).rgb, 1.0);
   }

   if (debug_view == 3) {
      return float4(streak, 1.0);
   }

   if (debug_view == 4) {
      return float4(ghosts, 1.0);
   }

   if (debug_view == 5) {
      return float4(float3(dirt), 1.0);
   }

   if (debug_view == 6) {
      return float4(float3(prepared.sample(g_trilinear_sampler, in.uv, level(0.0)).a), 1.0);
   }

   return float4(flare, 1.0);
}

// ---------------------------------------------------------------------------
// Rim light. Edge separation from the two signals this hook already has at full
// resolution: the reconstructed view normal and linear depth. It costs no pass
// and no texture - the fresnel term rides the normal SSR already reconstructs,
// and the contour term is a small ring of depth taps.
//
// The two terms answer different questions and both are wanted. Fresnel asks
// "how far is this surface turning away from me", which is smooth and beautiful
// on curvature but degenerates exactly at a silhouette, where the depth-cross
// reconstruction smears across the discontinuity and the normal stops meaning
// anything. Contour asks "how much of my lit-side neighbourhood is background",
// which is what actually separates a character from what is behind them and is
// immune to the reconstruction being wrong at that very pixel.
// ---------------------------------------------------------------------------
