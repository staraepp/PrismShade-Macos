constant float kRimTau = 6.28318530718;

static inline float rim_wrapped(float value, float wrap) {
   return saturate((value + wrap) / (1.0 + wrap));
}

static inline float2 rim_light_screen_dir(float3 light_view) {
   float2 flat_dir = float2(light_view.x, -light_view.y);
   float length_sq = dot(flat_dir, flat_dir);

   return length_sq > 1e-6 ? flat_dir * rsqrt(length_sq) : float2(0.0, -1.0);
}

// Depth taps are point sampled on purpose. A bilinear fetch across a silhouette
// returns a depth that belongs to neither surface, which is precisely the
// discontinuity this term exists to find.
static inline float rim_contour_term(depth2d<float> depth_tex, float2 uv, float linear_z,
                                     float2 radius_uv, float2 light_dir, int taps,
                                     float phase, float threshold, float directionality,
                                     float wrap, float near_plane, float far_plane) {
   float break_near = max(threshold * linear_z, 1e-3);
   float break_far = break_near * 3.0;
   float step_angle = kRimTau / float(taps);

   float accumulated = 0.0;
   float weight_total = 0.0;

   for (int index = 0; index < taps; ++index) {
      float angle = phase + (float(index) + 0.5) * step_angle;
      float2 tap_dir = float2(cos(angle), sin(angle));
      float2 tap_uv = saturate(uv + tap_dir * radius_uv);

      float tap_raw = depth_tex.sample(g_point_sampler, tap_uv);
      float tap_z = linearize_depth(tap_raw, near_plane, far_plane);

      float is_behind = smoothstep(break_near, break_far, tap_z - linear_z);
      float lit = rim_wrapped(dot(tap_dir, light_dir), wrap);
      float weight = mix(1.0, lit, directionality);

      accumulated += is_behind * weight;
      weight_total += weight;
   }

   return accumulated / max(weight_total, 1e-4);
}

// God rays. The sun position is MEASURED, never projected: this hook has no
// verified camera matrix, so the prepare pass writes a second attachment
// holding (w * u, w * v, w, brightness) and the mip chain reduces it to a
// luminance-weighted centroid. Mip averaging divides every channel by the same
// factor, so the ratio survives the reduction exactly and the 1x1 top mip still
// answers "where is the sun".
struct GodrayPrepareOut {
   float4 pack [[color(0)]];
   float4 meter [[color(1)]];
};

typedef struct {
   float reach;
   float lodSpan;
   float phase;
   float pass;
} PSGodrayMarchArgs;

// The emitter is the sky. Roblox paints the sun into the skybox and reversed-Z
// sky reads exactly 0, so the split between emitter and occluder is one depth
// compare rather than a per-object tag.
static inline float godray_emitter_mask(float raw_depth, float linear_z,
                                        float far_plane, constant PSParams &p) {
   if (p.godraySkyOnly < 0.5) {
      return 1.0;
   }

   float softness = mix(1e-4, 0.02, saturate(p.godrayMaskSoftness));
   float sky = 1.0 - smoothstep(0.0, softness, raw_depth);

   float distant = 0.0;

   if (p.godrayDepthClamp > 0.0) {
      float edge = saturate(p.godrayDepthClamp) * far_plane;
      distant = smoothstep(edge * 0.75, edge, linear_z);
   }

   return saturate(max(sky, distant));
}

static inline float godray_soft_threshold(float3 color, float threshold) {
   float knee = 0.5;
   float brightness = max(max(color.r, color.g), color.b);
   float soft = clamp(brightness - threshold + knee, 0.0, 2.0 * knee);

   soft = soft * soft / (4.0 * knee + 1e-4);

   return max(soft, brightness - threshold) / max(brightness, 1e-4);
}

fragment GodrayPrepareOut prismshade_godray_prepare(VertexOut in [[stage_in]],
                                                 texture2d<float> source [[texture(0)]],
                                                 depth2d<float> depth_tex [[texture(1)]],
                                                 constant PSParams &p [[buffer(0)]]) {
   float2 texel = 1.0 / float2(source.get_width(), source.get_height());

   float3 accum = float3(0.0);
   accum += sample_linear(source, g_linear_sampler, in.uv + float2(-0.5, -0.5) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2( 0.5, -0.5) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2(-0.5,  0.5) * texel, p.sqrtEncoded) * 0.25;
   accum += sample_linear(source, g_linear_sampler, in.uv + float2( 0.5,  0.5) * texel, p.sqrtEncoded) * 0.25;

   accum *= exp2(p.aeCurrentEV);

   // Nearest-camera of the four covered texels wins. Filtering depth into a
   // downscaled pack manufactures surfaces that do not exist, and here the cost
   // of that is a thin occluder averaged into a hole the shafts leak through.
   float2 depth_texel = texel * 0.5;
   float raw_depth = depth_tex.sample(g_point_sampler, in.uv + float2(-0.5, -0.5) * depth_texel);
   raw_depth = max(raw_depth, depth_tex.sample(g_point_sampler, in.uv + float2( 0.5, -0.5) * depth_texel));
   raw_depth = max(raw_depth, depth_tex.sample(g_point_sampler, in.uv + float2(-0.5,  0.5) * depth_texel));
   raw_depth = max(raw_depth, depth_tex.sample(g_point_sampler, in.uv + float2( 0.5,  0.5) * depth_texel));

   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);
   float linear_z = linearize_depth(raw_depth, near_plane, far_plane);

   float mask = p.depthValid > 0.5 ? godray_emitter_mask(raw_depth, linear_z, far_plane, p) : 1.0;

   float3 bright = accum * godray_soft_threshold(accum, max(p.godrayThreshold, 0.0));

   float bright_luma = luminance(bright);
   bright = max(mix(float3(bright_luma), bright, max(p.godraySaturation, 0.0)), 0.0);
   bright *= float3(p.godrayTintR, p.godrayTintG, p.godrayTintB);

   // The core is lifted so the origin reads as a source rather than the flat
   // plateau a threshold alone produces.
   if (p.godrayDiscBoost > 0.0) {
      float aspect = float(source.get_width()) / max(float(source.get_height()), 1.0);
      float2 to_sun = (in.uv - float2(p.godrayCurrentX, p.godrayCurrentY)) * float2(aspect, 1.0);

      bright *= 1.0 + p.godrayDiscBoost * exp(-dot(to_sun, to_sun) * 400.0);
   }

   float3 emitted = bright * mask;
   float weight = luminance(emitted);

   GodrayPrepareOut out;
   out.pack = float4(emitted, mask);
   out.meter = float4(weight * in.uv.x, weight * in.uv.y, weight, luminance(bright));

   return out;
}

static inline float godray_noise(float2 position, float phase) {
   float3 magic = float3(0.06711056, 0.00583715, 52.9829189);
   return fract(magic.z * fract(dot(position + phase * 5.588238, magic.xy)));
}

// A line from the sun to a pixel in uv is the same line in screen space, so the
// march needs no aspect correction - only the circular measures (disc, edge)
// do. The step walks TOWARD the sun and the running average is normalised by
// its own weight sum, which is what keeps brightness independent of sample
// count and quality mode: changing quality must not change the look.
fragment float4 prismshade_godray_march(VertexOut in [[stage_in]],
                                     texture2d<float> source [[texture(0)]],
                                     constant PSParams &p [[buffer(0)]],
                                     constant PSGodrayMarchArgs &args [[buffer(1)]]) {
   float2 sun = float2(p.godrayCurrentX, p.godrayCurrentY);
   float2 delta = in.uv - sun;

   delta.x *= 1.0 + max(p.godrayAnamorphic, 0.0);

   int samples = clamp(int(round(p.godraySamples)), 4, 96);
   float2 march_step = delta * (max(p.godrayDensity, 0.0) * args.reach) / float(samples);

   float decay = clamp(p.godrayDecay, 0.5, 1.0);
   float falloff = max(p.godrayFalloff, 0.0);
   bool linear_falloff = abs(falloff - 1.0) < 0.01;
   float decay_influence = saturate(p.godrayWeight);
   float dispersion = max(p.godrayDispersion, 0.0);
   float guard = clamp(p.godrayShimmerGuard, 0.0, 1.0);
   float ceiling_scale = mix(64.0, 1.5, guard);

   float2 uv = in.uv - march_step * (godray_noise(in.position.xy, args.phase) * saturate(p.godrayJitter));

   float3 accum = float3(0.0);
   float weight_sum = 0.0;
   float luma_sum = 0.0;
   float illumination = 1.0;

   for (int index = 0; index < samples; index++) {
      uv -= march_step;

      float t = float(index) / float(samples);
      float lod = args.lodSpan * t * saturate(p.godrayMipBias);

      float3 tap = source.sample(g_trilinear_sampler, uv, level(lod)).rgb;

      if (dispersion > 0.0) {
         float2 offset = march_step * dispersion;

         tap.r = source.sample(g_trilinear_sampler, uv + offset, level(lod)).r;
         tap.b = source.sample(g_trilinear_sampler, uv - offset, level(lod)).b;
      }

      // One runaway specular hit must not own the whole shaft. The ceiling is
      // relative to what this ray has already seen, so it suppresses an outlier
      // against its own neighbours rather than against an absolute level.
      if (index > 0) {
         float mean = luma_sum / float(index);
         float tap_luma = luminance(tap);
         float ceiling = mean * ceiling_scale + 1e-4;

         if (tap_luma > ceiling) {
            tap *= ceiling / max(tap_luma, 1e-4);
         }
      }

      luma_sum += luminance(tap);

      float shape = linear_falloff ? (1.0 - t) : pow(1.0 - t, falloff);
      float weight = shape * mix(1.0, illumination, decay_influence);

      accum += tap * weight;
      weight_sum += weight;
      illumination *= decay;
   }

   return float4(accum / max(weight_sum, 1e-4), 1.0);
}

static inline float godray_dust(float2 uv, float2 sun, float aspect, constant PSParams &p) {
   float2 delta = (uv - sun) * float2(aspect, 1.0);
   float angle = atan2(delta.y, delta.x);
   float radius = length(delta);

   float scale = max(p.godrayDustScale, 0.1);

   // The angular lattice has to tile the whole revolution an INTEGER number of
   // times, or it does not meet itself across the atan2 branch cut at +-pi and a
   // dust seam runs straight out from the sun. Quantise to a whole cell count
   // and wrap the cell index so the columns either side of the cut hash alike.
   // The cell count keeps the old angle * scale * 2 frequency, so the look holds.
   float angular_cells = max(round(scale * 4.0 * 3.14159265), 1.0);
   float2 polar = float2((angle / 6.2831853 + 0.5) * angular_cells, radius * scale * 4.0);
   float2 cell = floor(polar);
   float2 frac_part = fract(polar);

   frac_part = frac_part * frac_part * (3.0 - 2.0 * frac_part);

   float2 cell_low = float2(fmod(cell.x + angular_cells, angular_cells), cell.y);
   float2 cell_high = float2(fmod(cell.x + 1.0, angular_cells), cell.y);

   float a = fract(sin(dot(cell_low, float2(12.9898, 78.233))) * 43758.5453);
   float b = fract(sin(dot(cell_high, float2(12.9898, 78.233))) * 43758.5453);
   float c = fract(sin(dot(cell_low + float2(0.0, 1.0), float2(12.9898, 78.233))) * 43758.5453);
   float d = fract(sin(dot(cell_high + float2(0.0, 1.0), float2(12.9898, 78.233))) * 43758.5453);

   float noise = mix(mix(a, b, frac_part.x), mix(c, d, frac_part.x), frac_part.y);

   return mix(1.0, noise * 1.6, saturate(p.godrayDustAmount));
}

fragment float4 prismshade_godray_resolve(VertexOut in [[stage_in]],
                                       texture2d<float> march [[texture(0)]],
                                       texture2d<float> history [[texture(1)]],
                                       texture2d<float> prepared [[texture(2)]],
                                       constant PSParams &p [[buffer(0)]]) {
   float3 rays = march.sample(g_linear_sampler, in.uv).rgb * max(p.godrayIntensity, 0.0);

   float aspect = float(march.get_width()) / max(float(march.get_height()), 1.0);
   float2 sun = float2(p.godrayCurrentX, p.godrayCurrentY);

   if (p.godrayDustAmount > 0.0) {
      rays *= godray_dust(in.uv, sun, aspect, p);
   }

   // A shaft that terminates on a hard screen edge reads as a rendering error,
   // so the frame border rolls it off.
   float fade = saturate(p.godrayEdgeFade);

   if (fade > 0.0) {
      float2 border = abs(in.uv - 0.5) * 2.0;
      rays *= 1.0 - smoothstep(1.0 - fade, 1.0, max(border.x, border.y));
   }

   // Confidence is the honest failure path: an occluded or off-screen sun
   // collapses the measured weight, and the effect fades instead of snapping.
   float floor_value = saturate(p.godrayMinConfidence);
   rays *= saturate((p.godrayCurrentConf - floor_value) / max(1.0 - floor_value, 1e-3));

   float weight = p.godrayTemporal > 0.5 ? saturate(p.godrayHistory) : 0.0;
   float3 resolved = rays;

   // History is undefined until its first write and can hold NaN, which mix()
   // carries through even at a zero weight, so it is only read once it takes
   // part in the blend.
   if (weight > 0.0) {
      float3 previous = history.sample(g_linear_sampler, in.uv).rgb;
      float change = abs(luminance(rays) - luminance(previous));

      weight *= 1.0 - smoothstep(0.0, max(p.godrayDenoise, 1e-3), change);
      resolved = mix(rays, previous, weight);
   }

   float mask = prepared.sample(g_linear_sampler, in.uv).a;

   return float4(resolved, mask);
}
