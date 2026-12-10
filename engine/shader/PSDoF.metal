constant float kDofPixel = 1.0 / 1080.0;
constant float kDofGolden = 2.39996323;

// Signed circle of confusion, in screen-height fractions. Negative is the near
// field (in front of focus), positive the far field; the sign is what lets the
// gather separate the two from a single packed channel.
static inline float dof_signed_coc(float linear_z, float focus, float aspect, constant PSParams &p) {
   float radius = 0.0;

   if (p.dofPhysical > 0.5) {
      // Thin lens. Roblox studs are ~0.28 m, and the lens quantities are mm.
      float stud_mm = 280.0;
      float focal = max(p.dofFocalLength, 1.0);
      float subject = max(focus * stud_mm, focal + 1.0);
      float sample_z = max(linear_z * stud_mm, 1.0);
      float aperture = max(p.dofAperture, 0.5);

      float coc_mm = (focal * focal / (aperture * (subject - focal)))
         * abs(sample_z - subject) / sample_z;

      // coc_mm / sensor width is a fraction of screen WIDTH; the gather works
      // in height fractions, so carry the aspect across here once.
      radius = (coc_mm / max(p.dofSensorSize, 1.0)) * aspect;
      radius = linear_z < subject / stud_mm ? -radius : radius;
   } else {
      float half_band = max(p.dofFocusRange, 0.0) * 0.5;
      float near_edge = focus - half_band;
      float far_edge = focus + half_band;

      if (linear_z < near_edge) {
         float ramp = saturate((near_edge - linear_z) / max(p.dofNearTransition, 1e-3));
         radius = -ramp * max(p.dofNearBlur, 0.0);
      } else if (linear_z > far_edge) {
         float ramp = saturate((linear_z - far_edge) / max(p.dofFarTransition, 1e-3));
         radius = ramp * max(p.dofFarBlur, 0.0);
      }
   }

   radius *= max(p.dofAmount, 0.0);

   float limit = max(p.dofMaxCoC, 1e-4);

   return clamp(radius, -limit, limit);
}

// How much this pixel has left the sharp image behind. Keyed on an absolute
// ~2px CoC rather than a fraction of the max, so raising the max radius makes
// the blur bigger without also making everything defocus sooner.
static inline float dof_coverage(float coc) {
   return saturate(abs(coc) / (2.0 * kDofPixel));
}

// Aperture outline at one angle, normalised so the blade vertices sit on the
// unit circle. Curvature eases the straight-edged polygon back toward a circle,
// which is what curved iris blades actually do as they open.
static inline float dof_aperture_radius(float angle, constant PSParams &p) {
   float blades = round(p.dofBladeCount);

   if (blades < 3.0) {
      return 1.0;
   }

   float segment = 6.2831853 / blades;
   float rotated = angle + p.dofBladeRotation * (3.14159265 / 180.0);
   float phase = rotated - segment * floor(rotated / segment) - segment * 0.5;
   float polygon = cos(segment * 0.5) / max(cos(phase), 1e-3);

   return mix(polygon, 1.0, saturate(p.dofBladeCurvature));
}

fragment float4 prismshade_dof_coc(VertexOut in [[stage_in]],
                                texture2d<float> source [[texture(0)]],
                                depth2d<float> depth_tex [[texture(1)]],
                                constant PSParams &p [[buffer(0)]]) {
   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);

   float raw = depth_tex.sample(g_depth_sampler, in.uv);
   float linear_z = linearize_depth(raw, near_plane, far_plane);

   float2 size = float2(source.get_width(), source.get_height());
   float aspect = size.x / max(size.y, 1.0);

   float coc = dof_signed_coc(linear_z, max(p.dofCurrentFocus, 1e-3), aspect, p);

   float3 color = sample_linear(source, g_linear_sampler, in.uv, p.sqrtEncoded);

   // Highlight boost is what turns a blurred bright pixel into a bokeh disc
   // rather than a grey smear. Keyed in perceptual space: linear HDR keeps
   // most geometry under 0.3, where a display-referred threshold never fires.
   float perceptual = sqrt(max(luminance(color), 0.0));
   float threshold = saturate(p.dofBokehThreshold);
   float highlight = smoothstep(threshold, threshold + 0.15, perceptual);

   color *= 1.0 + max(p.dofBokehBoost, 0.0) * highlight;

   return float4(color, coc / max(p.dofMaxCoC, 1e-4));
}

struct DofGatherOut {
   float4 far [[color(0)]];
   float4 near [[color(1)]];
};

// Near and far share every tap position, so one pass fetches once and writes
// both attachments. Two separate gathers would double the fetch cost for an
// identical sample set.
fragment DofGatherOut prismshade_dof_gather(VertexOut in [[stage_in]],
                                         texture2d<float> pack [[texture(0)]],
                                         constant PSParams &p [[buffer(0)]]) {
   float2 size = float2(pack.get_width(), pack.get_height());
   float aspect = size.x / max(size.y, 1.0);
   float limit = max(p.dofMaxCoC, 1e-4);

   float4 center = pack.sample(g_point_sampler, in.uv);
   float center_coc = center.a * limit;

   DofGatherOut result;

   int rings = int(round(clamp(p.dofRings, 1.0, 6.0)));
   int per_ring = int(round(clamp(p.dofSamples, 3.0, 32.0)));

   // Nothing within reach of this pixel is defocused, so the whole gather is
   // dead weight. Most of a typical frame takes this path.
   bool in_focus = abs(center_coc) < 0.5 * kDofPixel;

   if (in_focus) {
      result.far = float4(center.rgb, 0.0);
      result.near = float4(center.rgb, 0.0);

      return result;
   }

   float2 edge = (in.uv - 0.5) * 2.0;
   float edge_length = length(edge);
   float2 edge_dir = edge_length > 1e-4 ? edge / edge_length : float2(0.0);
   float cat_shift = saturate(p.dofCatEye) * edge_length * edge_length;

   float2 anamorphic = float2(max(p.dofAnamorphic, 0.05), 1.0);
   float fringe = saturate(p.dofFringe);

   float3 far_sum = float3(0.0);
   float3 far_weight = float3(0.0);
   float3 near_sum = float3(0.0);
   float3 near_weight = float3(0.0);
   float near_reach = 0.0;
   float near_total = 0.0;

   int index = 0;

   for (int ring = 1; ring <= rings; ring++) {
      float ring_t = float(ring) / float(rings);

      for (int tap = 0; tap < per_ring; tap++) {
         float angle = kDofGolden * float(index);
         index++;

         float shape = dof_aperture_radius(angle, p);
         float radius = ring_t * shape;
         float2 direction = float2(cos(angle), sin(angle));

         // Optical vignetting: the aperture a corner pixel sees is the
         // intersection of the iris with a disc displaced toward frame centre,
         // which is where the cat-eye bokeh in real lenses comes from.
         float2 shifted = direction * radius + edge_dir * cat_shift;
         bool clipped = dot(shifted, shifted) > 1.0;

         near_total += 1.0;

         if (clipped) {
            continue;
         }

         float2 offset = direction * radius * limit * anamorphic;
         offset *= float2(1.0 / aspect, 1.0);

         float4 tap_sample = pack.sample(g_linear_sampler, saturate(in.uv + offset));
         float tap_coc = tap_sample.a * limit;
         float distance = radius * limit;

         // A tap only lands on this pixel if its own circle of confusion is
         // wide enough to cover the gap. Scattering-as-gathering, so the
         // energy has to be normalised by the disc area it spread over.
         float span = max(abs(tap_coc), 1e-5);
         float reach = saturate((span - distance) / (span * 0.3) + 0.5);

         if (reach <= 0.0) {
            continue;
         }

         float energy = reach / max(span * span, kDofPixel * kDofPixel);

         // Longitudinal fringing: red gathers slightly tighter than blue, so
         // the disc edge picks up color without costing extra fetches.
         float3 chroma = float3(1.0 - fringe * (ring_t - 0.5),
                                1.0,
                                1.0 + fringe * (ring_t - 0.5));
         float3 weight = max(energy * chroma, 0.0);

         if (tap_coc >= 0.0) {
            // Far field only accepts taps at or behind the focus plane, so a
            // sharp foreground cannot smear backwards over the background.
            far_sum += tap_sample.rgb * weight;
            far_weight += weight;
         } else {
            near_sum += tap_sample.rgb * weight;
            near_weight += weight;
            near_reach += reach;
         }
      }
   }

   float3 far_color = far_weight.g > 0.0 ? far_sum / max(far_weight, 1e-6) : center.rgb;
   float3 near_color = near_weight.g > 0.0 ? near_sum / max(near_weight, 1e-6) : center.rgb;

   float far_alpha = center_coc > 0.0 ? dof_coverage(center_coc) : 0.0;
   float near_alpha = saturate(near_reach / max(near_total, 1.0) * 2.0);

   result.far = float4(far_color, far_alpha);
   result.near = float4(near_color, near_alpha);

   return result;
}

// The near field has to spill past the silhouette it came from, or a blurred
// foreground reads as a cut-out pasted over a sharp background. Dilating
// coverage before the composite is what buys that spill.
fragment float4 prismshade_dof_near_fill(VertexOut in [[stage_in]],
                                      texture2d<float> near_tex [[texture(0)]],
                                      constant PSParams &p [[buffer(0)]]) {
   float2 size = float2(near_tex.get_width(), near_tex.get_height());
   float2 texel = 1.0 / max(size, float2(1.0));
   float spread = max(p.dofNearFill, 0.0) * 2.0;

   if (spread <= 0.0) {
      return near_tex.sample(g_point_sampler, in.uv);
   }

   float3 color_sum = float3(0.0);
   float weight_sum = 0.0;
   float widest = 0.0;

   for (int tap = 0; tap < 9; tap++) {
      float2 grid = float2(float(tap % 3) - 1.0, float(tap / 3) - 1.0);
      float2 offset = grid * texel * spread;

      float4 sampled = near_tex.sample(g_linear_sampler, saturate(in.uv + offset));

      widest = max(widest, sampled.a);
      color_sum += sampled.rgb * sampled.a;
      weight_sum += sampled.a;
   }

   float3 filled = weight_sum > 1e-4 ? color_sum / weight_sum
                                     : near_tex.sample(g_point_sampler, in.uv).rgb;

   return float4(filled, widest);
}

// Autofocus metering. Sky reads exactly 0 in reversed-Z and linearizes to the
// far plane, so it is given zero weight - without that the focus locks onto the
// horizon the moment any sky enters the metering region.
fragment float4 prismshade_dof_focus_meter(VertexOut in [[stage_in]],
                                        depth2d<float> depth_tex [[texture(0)]],
                                        constant PSParams &p [[buffer(0)]]) {
   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);

   // Point-sample: a bilinear fetch across a silhouette blends geometry with the
   // sky (exactly 0 in reversed-Z), which defeats the sky test below and lets the
   // focus rack toward the horizon.
   float raw = depth_tex.sample(g_point_sampler, in.uv);
   float linear_z = linearize_depth(raw, near_plane, far_plane);

   int mode = int(round(p.dofFocusMode));

   float2 target = float2(saturate(p.dofFocusPointX), saturate(p.dofFocusPointY));
   float2 delta = in.uv - target;
   delta.x *= 1.7778;

   float spread = mode == 2 ? 0.045 : 0.30;
   float weight = mode == 3 ? 1.0 : exp(-dot(delta, delta) / spread);

   bool is_sky = raw <= 1e-6;

   if (is_sky) {
      weight = 0.0;
   }

   return float4(linear_z * weight, weight, 0.0, 0.0);
}

// Upsampling keys on circle-of-confusion affinity rather than depth: for depth
// of field, two pixels with the same CoC belong to the same blur even when
// their depths differ, and the pack already carries CoC in alpha.
struct DofFields {
   float4 far_field;
   float4 near_field;
};

// The near and far fields share the same size, the same CoC pack and the same
// tap positions, so one traversal resolves both and the affinity weights and
// pack fetches are paid once rather than twice.
static inline DofFields dof_upsample_pair(texture2d<float> far_tex,
                                          texture2d<float> near_tex,
                                          texture2d<float> pack,
                                          float2 uv,
                                          float center_coc_norm) {
   float2 size = float2(far_tex.get_width(), far_tex.get_height());
   float2 texel = 1.0 / max(size, float2(1.0));

   float2 grid = uv * size - 0.5;
   float2 base = floor(grid);
   float2 fraction = grid - base;

   float4 far_accum = float4(0.0);
   float4 near_accum = float4(0.0);
   float total = 0.0;

   for (int tap = 0; tap < 4; tap++) {
      float2 corner = float2(float(tap & 1), float((tap >> 1) & 1));
      float2 tap_uv = (base + corner + 0.5) * texel;

      float2 blend = mix(1.0 - fraction, fraction, corner);
      float bilinear = blend.x * blend.y;

      float tap_coc = pack.sample(g_point_sampler, tap_uv).a;
      float affinity = exp(-abs(tap_coc - center_coc_norm) * 12.0);

      float weight = bilinear * affinity + 1e-5;

      far_accum += far_tex.sample(g_point_sampler, tap_uv) * weight;
      near_accum += near_tex.sample(g_point_sampler, tap_uv) * weight;
      total += weight;
   }

   float inv_total = 1.0 / max(total, 1e-5);

   return { far_accum * inv_total, near_accum * inv_total };
}

// ---------------------------------------------------------------------------
// Lens flare. Everything here runs at flareRenderScale on its own bright pass,
// keyed off a threshold independent of bloom's, and resolves into ONE texture
// so the composite gains a single binding rather than one per sub-effect.
//
// The chain reads the PRE-grade intermediate, never the scene: reading the
// scene closes a feedback loop on HOME, where the 3D scene is not redrawn every
// frame and the graded result would re-enter as the next source.
// ---------------------------------------------------------------------------

// Mirrors PSFlareStreakArgs in PSRenderPass.mm field-for-field. The streak chain
// needs per-pass values (direction, stride, decay) that are not in PSParams
// because they differ between blades and between passes of the same blade.
#define PS_FLARE_GHOST_MIPS 6
