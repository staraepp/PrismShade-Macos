#include "PSCompositeBindings.h"

fragment float4 prismshade_fragment(VertexOut in [[stage_in]],
                                 texture2d<float> source [[texture(PS_COMPOSITE_TEXTURE_SOURCE)]],
                                 texture2d<float> bloom_tex [[texture(PS_COMPOSITE_TEXTURE_BLOOM)]],
                                 depth2d<float> depth_tex [[texture(PS_COMPOSITE_TEXTURE_DEPTH)]],
                                 texture2d<float> ao_tex [[texture(PS_COMPOSITE_TEXTURE_AO)]],
                                 texture2d<float> ao_prepared [[texture(PS_COMPOSITE_TEXTURE_AO_PREPARED)]],
                                 texture2d<float> ssr_tex [[texture(PS_COMPOSITE_TEXTURE_SSR)]],
                                 texture2d<float> ssr_depth [[texture(PS_COMPOSITE_TEXTURE_SSR_DEPTH)]],
                                 texture2d<float> gi_tex [[texture(PS_COMPOSITE_TEXTURE_GI)]],
                                 texture2d<float> gi_depth [[texture(PS_COMPOSITE_TEXTURE_GI_DEPTH)]],
                                 texture2d<float> dof_far_tex [[texture(PS_COMPOSITE_TEXTURE_DOF_FAR)]],
                                 texture2d<float> dof_near_tex [[texture(PS_COMPOSITE_TEXTURE_DOF_NEAR)]],
                                 texture2d<float> dof_pack [[texture(PS_COMPOSITE_TEXTURE_DOF_PACK)]],
                                 texture3d<float> lut_a [[texture(PS_COMPOSITE_TEXTURE_LUT_A)]],
                                 texture3d<float> lut_b [[texture(PS_COMPOSITE_TEXTURE_LUT_B)]],
                                 texture2d<float> ssr_metadata [[texture(PS_COMPOSITE_TEXTURE_SSR_METADATA)]],
                                 texture2d<float> flare_tex [[texture(PS_COMPOSITE_TEXTURE_FLARE)]],
                                 texture2d<float> godray_tex [[texture(PS_COMPOSITE_TEXTURE_GODRAY)]],
                                 texture2d<float> neural_tex [[texture(PS_COMPOSITE_TEXTURE_NEURAL)]],
                                 constant PSParams &p [[buffer(0)]]) {
   float3 raw_sample = source.sample(g_linear_sampler, in.uv).rgb;

   if (p.enabled < 0.5) {
      return float4(raw_sample, 1.0);
   }

   float2 texture_size = float2(source.get_width(), source.get_height());
   float2 texel = 1.0 / max(texture_size, float2(1.0));
   float2 center_offset = in.uv - 0.5;

   bool depth_available = p.depthValid > 0.5;
   float near_plane = max(p.depthNear, 1e-3);
   float far_plane = max(p.depthFar, near_plane + 1.0);

   float raw_depth = depth_available ? depth_tex.sample(g_depth_sampler, in.uv) : 1.0;
   float linear_z = linearize_depth(raw_depth, near_plane, far_plane);

   // Sky reads exactly 0 in reversed-Z, and every screen-space lighting term
   // resolves to identity there - AO leaves ao.a=1, GI gathers 0, reflections
   // mask to 0. A single point fetch lets the AO/GI/SSR block and its normal
   // reconstruction skip those upsamples on sky rather than pay for taps that
   // change nothing. Debug views still run there so their probes stay reachable.
   bool is_geometry = depth_available && depth_tex.sample(g_point_sampler, in.uv) > 0.0;

   // Depth of field resolves after the lighting terms, but its coverage is
   // needed before them: AO, GI, reflections and sharpening all have to fade
   // out where the image goes soft, or their detail stays pin-sharp on top of
   // defocused geometry. The CoC is a pure function of depth, so recomputing
   // it here is cheaper than sampling the pack for it.
   bool dof_active = p.dofEnabled > 0.5 && depth_available
      && (p.dofAmount > 0.0 || p.dofDebugView > 0.5);

   float scene_aspect = texture_size.x / max(texture_size.y, 1.0);
   float dof_coc = dof_active ? dof_signed_coc(linear_z, max(p.dofCurrentFocus, 1e-3), scene_aspect, p) : 0.0;
   float dof_softness = dof_active ? dof_coverage(dof_coc) : 0.0;
   float detail_retained = 1.0 - dof_softness;

   float3 linear_color = decode_to_linear(raw_sample, p.sqrtEncoded);

   int ae_debug = int(round(p.aeDebugView));
   bool ae_active = p.aeEnabled > 0.5;
   bool ae_split_reference = ae_active && ae_debug == 3 && in.uv.x > 0.5;
   float adaptation_ev = ae_split_reference ? 0.0 : p.aeCurrentEV;

   // exp2 overflows to infinity from 128 EV, and infinity turns the grade into
   // NaN, which the final saturate writes as black. Every value above the cap is
   // already pure white.
   float exposure_gain = exp2(min(p.exposure + adaptation_ev, 64.0));

   linear_color *= exposure_gain;

   if (ae_active && ae_debug > 0 && ae_debug < 3) {
      float3 debug_color = float3(ae_metered_luma(raw_sample, p));

      if (ae_debug == 2) {
         debug_color = float3(ae_meter_weight(in.uv, p.aeMeterMode));
      }

      return float4(sqrt(saturate(debug_color)), 1.0);
   }

   if (p.ssaoIntensity > 0.0 && depth_available) {
      float ao = compute_ssao(depth_tex, in.uv, linear_z, max(p.ssaoRadius, 1e-3), p.ssaoIntensity, near_plane, far_plane);
      linear_color *= ao;
   }

   bool ao_active = p.aoEnabled > 0.5 && depth_available && (is_geometry || p.aoDebugView > 0.5);
   float4 ao_sample = ao_active ? ao_upsample(ao_tex, ao_prepared, in.uv, linear_z) : float4(0.0, 0.0, 0.0, 1.0);

   if (ao_active) {
      float3 indirect = p.ilEnabled > 0.5 ? ao_sample.rgb : float3(0.0);
      float occlusion = mix(1.0, ao_sample.a, detail_retained);
      linear_color = ao_apply(linear_color, occlusion, indirect * detail_retained, int(round(p.aoBlendMode)), p.aoMultiBounce);
      linear_color = max(linear_color, 0.0);
   }

   int debug_view = int(round(p.aoDebugView));

   if (ao_active && debug_view > 0) {
      float3 debug_color = float3(ao_sample.a);

      if (debug_view == 2) {
         debug_color = ao_sample.rgb;
      } else if (debug_view == 3) {
         float2 debug_size = float2(depth_tex.get_width(), depth_tex.get_height());
         float2 proj_scale = ao_projection_scale(p.aoFov, debug_size.x / max(debug_size.y, 1.0));
         float3 normal = scene_normal_from_depth(depth_tex, in.uv, proj_scale, near_plane, far_plane);
         debug_color = normal * 0.5 + 0.5;
      } else if (debug_view == 4) {
         debug_color = float3(saturate(linear_z / far_plane));
      }

      return float4(sqrt(saturate(debug_color)), 1.0);
   }

   bool gi_active = p.giEnabled > 0.5 && depth_available
      && (p.giAmount > 0.0 || p.giDebugView > 0.5)
      && (is_geometry || p.giDebugView > 0.5);

   if (gi_active) {
      float4 gi_sample = ssr_upsample(gi_tex, gi_depth, in.uv, linear_z);

      // Bounce light belongs in the places direct light does not reach, so the
      // occluded fraction of the AO term scales it up rather than down.
      float visibility = ao_active ? ao_sample.a : 1.0;
      float fill = mix(1.0, 2.0 - visibility, saturate(p.giAoWeight));

      // Perceptual space: linear HDR luma keeps most geometry below 0.3, where
      // a display-referred threshold never engages.
      float protect = 1.0 - smoothstep(0.5, 0.95, sqrt(max(luminance(linear_color), 0.0)));

      // Mild albedo tint only - a full multiply cancels the light exactly in
      // the dark creases where it lands.
      float3 tint = mix(float3(1.0), saturate(linear_color) * 2.0, saturate(p.giAlbedoTint));

      float3 contribution = gi_sample.rgb * fill * mix(1.0, protect, saturate(p.giLumaProtect)) * tint * detail_retained;

      linear_color += contribution;
      linear_color = max(linear_color, 0.0);

      int gi_debug = int(round(p.giDebugView));

      if (gi_debug > 0) {
         float3 gi_debug_color = contribution;

         if (gi_debug == 2) {
            gi_debug_color = gi_sample.rgb * gi_sample.a;
         } else if (gi_debug == 3) {
            float2 debug_size = float2(depth_tex.get_width(), depth_tex.get_height());
            float2 gi_proj_scale = ao_projection_scale(p.aoFov, debug_size.x / max(debug_size.y, 1.0));
            float3 gi_normal = scene_normal_from_depth(depth_tex, in.uv, gi_proj_scale, near_plane, far_plane);
            gi_debug_color = gi_normal * 0.5 + 0.5;
         } else if (gi_debug == 4) {
            gi_debug_color = float3(saturate(linear_z / far_plane));
         }

         return float4(sqrt(saturate(gi_debug_color)), 1.0);
      }
   }

   bool neural_requested = p.neuralEnabled > 0.5;
   bool neural_sample_ready = neural_requested && depth_available;
   bool neural_active = neural_sample_ready && is_geometry;
   bool neural_strict = p.neuralStrictRange > 0.5;
   float4 neural_sample = neural_sample_ready
      ? (neural_strict ? neural_tex.sample(g_point_sampler, in.uv)
                       : neural_tex.sample(g_linear_sampler, in.uv))
      : float4(0.0);
   float neural_strength = clamp(max(p.neuralStrength, 0.0), 0.0, 2.0);
   float3 neural_correction = neural_sample.rgb * neural_strength * neural_sample.a;
   float neural_limit = clamp(max(p.neuralMaxCorrection, 0.0), 0.0, 1.0);
   neural_correction = clamp(neural_correction, float3(-neural_limit), float3(neural_limit));
   int neural_debug = int(round(p.neuralDebugView));

   if (neural_requested && neural_debug == 1) {
      return float4(sqrt(saturate(neural_correction * 2.0 + 0.5)), 1.0);
   }

   if (neural_requested && neural_debug == 3) {
      return float4(float3(neural_sample.a), 1.0);
   }

   bool neural_split = neural_debug == 2 && in.uv.x < 0.5;

   if (neural_active && !neural_split && neural_sample.a > 0.001) {
      linear_color = max(linear_color + neural_correction, 0.0);
   }

   bool ssr_active = p.ssrEnabled > 0.5 && depth_available && (is_geometry || p.ssrDebugView > 0.5);
   bool rim_active = p.rimEnabled > 0.5 && p.rimIntensity > 0.0 && depth_available;

   int rim_debug = int(round(p.rimDebugView));

   // The sky classification is the point depth test taken above: a filtered
   // fetch on the sky side of a silhouette returns a blend of the two surfaces,
   // which reads as geometry, carries a phantom depth and lets the fresnel term
   // fringe a pixel out onto the sky.
   bool rim_geometry = rim_active && is_geometry;

   // Reflections and the rim both want the view normal and the view ray, and
   // reconstructing them costs four depth taps. Build them once here so turning
   // the rim on beside SSR costs arithmetic rather than a second reconstruction.
   float2 view_proj_scale = float2(1.0);
   float3 view_normal = float3(0.0, 0.0, 1.0);
   float3 view_ray = float3(0.0, 0.0, -1.0);
   float view_facing = 1.0;

   if (ssr_active || rim_geometry || (rim_active && rim_debug >= 3)) {
      view_proj_scale = ao_projection_scale(p.aoFov, texture_size.x / max(texture_size.y, 1.0));
      view_normal = scene_normal_from_depth(depth_tex, in.uv, view_proj_scale, near_plane, far_plane);
      view_ray = normalize(ao_view_position(in.uv, linear_z, view_proj_scale));
      view_facing = saturate(dot(-view_ray, view_normal));
   }

   if (ssr_active) {
      float3 normal = view_normal;
      float facing = view_facing;

      float4 ssr_sample = ssr_upsample(ssr_tex, ssr_depth, in.uv, linear_z);

      float fresnel_curve = 0.05 + 0.95 * pow(1.0 - facing, 5.0);
      float fresnel_mask = mix(1.0, fresnel_curve, saturate(p.ssrFresnel));

      float luma_mask = ssr_gloss_mask(linear_color, p);
      float floor_bias = max(p.ssrFloorBias, 0.25);
      float floor_mask = pow(saturate(1.0 - facing), floor_bias);
      float material_mask = max(luma_mask, floor_mask * saturate(p.ssrFresnel));

      float horizon_start = clamp(p.ssrDepthFade, 0.05, 0.99) * far_plane;
      float horizon_fade = 1.0 - smoothstep(horizon_start, far_plane, linear_z);

      float gloss_mask = fresnel_mask * material_mask * horizon_fade;

      float3 reflection = white_balance(ssr_sample.rgb, p.ssrTint, 0.0);
      float reflection_luma = luminance(reflection);
      reflection = max(mix(float3(reflection_luma), reflection, max(p.ssrSaturation, 0.0)), 0.0);

      float blend = saturate(gloss_mask * ssr_sample.a * max(p.ssrIntensity, 0.0)) * detail_retained;

      linear_color = mix(linear_color, reflection, blend);

      int ssr_debug = int(round(p.ssrDebugView));

      if (ssr_debug > 0) {
         float3 ssr_debug_color = float3(ssr_sample.a);

         if (ssr_debug == 2) {
            ssr_debug_color = float3(gloss_mask);
         } else if (ssr_debug == 3) {
            ssr_debug_color = ssr_tex.sample(g_point_sampler, in.uv).rgb;
         } else if (ssr_debug == 4) {
            ssr_debug_color = normal * 0.5 + 0.5;
         } else if (ssr_debug == 5) {
            float hit_z = ssr_metadata.sample(g_point_sampler, in.uv).z;
            ssr_debug_color = float3(saturate(hit_z / far_plane));
         } else if (ssr_debug == 6) {
            float history_age = ssr_metadata.sample(g_point_sampler, in.uv).w;
            ssr_debug_color = float3(saturate(history_age / max(p.ssrHistoryFrames, 1.0)));
         }

         return float4(sqrt(saturate(ssr_debug_color)), 1.0);
      }
   }

   if (rim_active) {
      float split_edge = clamp(p.rimSplitPos, 0.0, 1.0);
      bool rim_reference = rim_debug == 5 && in.uv.x > split_edge;

      float azimuth = p.rimLightAzimuth * (kRimTau / 360.0);
      float elevation = clamp(p.rimLightElevation, -89.0, 89.0) * (kRimTau / 360.0);
      float3 light_view = float3(cos(elevation) * sin(azimuth),
                                 sin(elevation),
                                 -cos(elevation) * cos(azimuth));
      float2 light_screen = rim_light_screen_dir(light_view);

      float wrap = max(p.rimWrap, 0.0);

      // A light on the view axis - the pure backlight this feature exists for -
      // has no screen-space direction at all, and a directional weight built on
      // it would snap to an arbitrary axis. Fade directionality out as that
      // happens, so the rim becomes omnidirectional instead of wrong.
      float axis_presence = saturate(length(float2(light_view.x, light_view.y)) / 0.30);
      float directionality = saturate(p.rimDirectionality) * axis_presence;
      float softness = saturate(p.rimSoftness);
      float lit_response = rim_wrapped(dot(view_normal, light_view), wrap);
      float direction_weight = mix(1.0, lit_response, directionality);

      int rim_mode = clamp(int(round(p.rimMode)), 0, 2);

      float fade_start = clamp(p.rimFadeStart, 0.0, 0.99) * far_plane;
      float fade_end = max(clamp(p.rimFadeEnd, 0.0, 1.0) * far_plane, fade_start + 1e-3);
      float distance_fade = 1.0 - smoothstep(fade_start, fade_end, linear_z);
      float near_fade = smoothstep(0.0, max(p.rimNearFade, 1e-5) * far_plane, linear_z);

      // Everything above is a pure function of depth, and every one of these can
      // zero the result on its own. Resolving them BEFORE the tap ring is what
      // stops the frame paying full-resolution scattered depth fetches - the most
      // expensive pattern in this engine - for pixels that were always going to
      // come out at zero. Beyond the fade end that is most of an outdoor frame.
      float depth_gate = rim_geometry ? distance_fade * near_fade : 0.0;
      bool rim_worth_tapping = depth_gate > (1.0 / 255.0);

      float fresnel_term = 0.0;

      if (rim_worth_tapping && rim_mode != 1) {
         float turning = saturate(1.0 - view_facing);
         float shaped = pow(turning, max(p.rimPower, 0.25));
         float fresnel_cut = mix(0.55, 0.0, softness);

         fresnel_term = smoothstep(fresnel_cut, 1.0, shaped) * direction_weight;
      }

      // The contour ring is measured against screen HEIGHT so a window resize
      // keeps the look, and the offset is aspect-corrected on x rather than
      // inflated on y - the disk has to stay a disk in world terms.
      float scene_aspect_rim = texture_size.x / max(texture_size.y, 1.0);
      float reference_z = max(clamp(p.rimFadeStart, 0.0, 1.0) * far_plane, near_plane * 4.0);
      float perspective = mix(1.0, clamp(reference_z / max(linear_z, 1e-3), 0.25, 4.0),
                              saturate(p.rimPerspective));
      float radius_height = max(p.rimWidth, 0.0) * perspective;
      float2 radius_uv = float2(radius_height / max(scene_aspect_rim, 1e-3), radius_height);

      float contour_term = 0.0;

      if (rim_worth_tapping && rim_mode != 0) {
         int taps = clamp(int(round(p.rimTaps)), 4, 16);
         float phase = saturate(p.rimDither) * ao_interleaved_noise(in.uv * texture_size) * kRimTau;
         float2 ring_centre = in.uv + light_screen * radius_uv * clamp(p.rimEdgeBias, -1.0, 1.0);

         float raw_contour = rim_contour_term(depth_tex, ring_centre, linear_z, radius_uv,
                                              light_screen, taps, phase, max(p.rimThreshold, 1e-4),
                                              directionality, wrap, near_plane, far_plane);

         float contour_cut = mix(0.5, 0.0, softness);

         contour_term = smoothstep(contour_cut, 1.0, raw_contour);
      }

      // Both takes the union of the two terms rather than a crossfade: a plain
      // mix at the default balance hands back a WEAKER fresnel than Fresnel mode
      // does, which reads as a broken control. The balance still reaches either
      // term exactly at its ends.
      float contour_balance = saturate(p.rimContourMix);
      float union_term = max(fresnel_term * min(1.0, 2.0 * (1.0 - contour_balance)),
                             contour_term * min(1.0, 2.0 * contour_balance));

      float rim_term = rim_mode == 0 ? fresnel_term
                     : rim_mode == 1 ? contour_term
                                     : union_term;

      // Masks key on sqrt luma: the working space is linear HDR, where most
      // geometry sits below 0.3 and a display-referred threshold never engages.
      float perceptual_luma = sqrt(saturate(luminance(linear_color)));
      float highlight_mask = 1.0 - saturate(p.rimHighlightProtect) * smoothstep(0.55, 1.0, perceptual_luma);
      float shadow_mask = mix(1.0, 1.0 - smoothstep(0.0, 0.75, perceptual_luma), saturate(p.rimShadowMask));

      float rim_mask = depth_gate * highlight_mask * shadow_mask * detail_retained;

      float3 rim_tint = float3(p.rimColorR, p.rimColorG, p.rimColorB);

      if (p.rimEnvTint > 0.0) {
         float2 env_uv = saturate(in.uv + light_screen * radius_uv * 2.0);
         float3 environment = sample_linear(source, g_linear_sampler, env_uv, p.sqrtEncoded);
         float environment_luma = max(luminance(environment), 1e-4);

         // Take the environment's hue, not its brightness - a rim that dims in
         // a dark surrounding is the one thing this must not do.
         // Per-channel luma normalisation preserves luma only against grey - a
         // saturated background would otherwise multiply one channel by an
         // unbounded factor and turn a tint into a light source.
         float3 environment_hue = min(environment / environment_luma, 4.0);

         rim_tint = mix(rim_tint, rim_tint * environment_hue, saturate(p.rimEnvTint));
      }

      float rim_strength = saturate(rim_term) * rim_mask;
      float3 rim_color = max(rim_tint, 0.0) * (rim_strength * max(p.rimIntensity, 0.0));

      if (rim_debug > 0 && rim_debug < 5) {
         float3 rim_debug_color = rim_color;

         if (rim_debug == 2) {
            rim_debug_color = float3(saturate(rim_term));
         } else if (rim_debug == 3) {
            rim_debug_color = view_normal * 0.5 + 0.5;
         } else if (rim_debug == 4) {
            rim_debug_color = float3(lit_response);
         }

         return float4(sqrt(saturate(rim_debug_color)), 1.0);
      }

      if (!rim_reference) {
         int blend_mode = clamp(int(round(p.rimBlendMode)), 0, 2);

         if (blend_mode == 1) {
            // Screen only behaves as screen below 1. Above it the classic form
            // subtracts more than it adds, so a bright subject came out DARKER
            // for having a rim. Add into the headroom that is actually left.
            linear_color += rim_color * saturate(1.0 - linear_color);
         } else if (blend_mode == 2) {
            linear_color += rim_color * (1.0 - saturate(perceptual_luma));
         } else {
            linear_color += rim_color;
         }

         linear_color = max(linear_color, 0.0);
      }
   }

   // God rays land here, after the lighting block and before the grade: light
   // scattered toward the camera is scene light, so the grade has to see it.
   // The upsample is plain bilinear on purpose - shafts deliberately cross
   // silhouettes, and a depth-aware filter would carve geometry edges into
   // them.
   if (p.godrays > 0.5) {
      float4 shafts_sample = godray_tex.sample(g_linear_sampler, in.uv);
      float3 shafts = shafts_sample.rgb * exp2(min(p.godrayExposure, 64.0));

      // A shaft is a volume between the camera and the geometry, not detail
      // painted onto it, so it does not fade by coverage the way AO, GI, SSR
      // and sharpening must. The control exists because that is a look choice.
      shafts *= mix(1.0, detail_retained, saturate(p.godrayDofFade));

      int godray_debug = int(round(p.godrayDebugView));
      float godray_split = clamp(p.godraySplitPos, 0.0, 1.0);
      bool godray_reference = godray_debug == 5 && in.uv.x > godray_split;

      if (!godray_reference) {
         int blend_mode = int(round(p.godrayBlendMode));

         if (blend_mode == 1) {
            // Screen only behaves as screen below 1. Above it the classic form
            // subtracts more than it adds and darkens an HDR pixel for having a
            // shaft, so add into the headroom that is actually left instead.
            linear_color += shafts * saturate(1.0 - linear_color);
         } else if (blend_mode == 2) {
            linear_color += shafts / (1.0 + shafts);
         } else {
            linear_color += shafts;
         }
      }

      if (godray_debug > 0 && godray_debug < 5) {
         float3 godray_debug_color = shafts;

         if (godray_debug == 2) {
            godray_debug_color = float3(shafts_sample.a);
         } else if (godray_debug == 3) {
            float2 to_sun = abs(in.uv - float2(p.godrayCurrentX, p.godrayCurrentY));
            float crosshair = (to_sun.x < texel.x * 1.5 || to_sun.y < texel.y * 1.5) ? 1.0 : 0.0;

            godray_debug_color = shafts + float3(crosshair);
         } else if (godray_debug == 4) {
            godray_debug_color = float3(p.godrayCurrentConf);
         }

         return float4(sqrt(saturate(godray_debug_color)), 1.0);
      }

      if (godray_debug == 5 && abs(in.uv.x - godray_split) < texel.x * 1.5) {
         return float4(1.0, 1.0, 1.0, 1.0);
      }
   }

   float3 ungraded = linear_color;

   bool cg_active = p.cgEnabled > 0.5;
   float split_position = clamp(p.cgSplitPos, 0.0, 1.0);
   bool split_reference = cg_active && p.cgSplitView > 0.5 && in.uv.x > split_position;

   if (split_reference) {
      cg_active = false;
   }

   if (cg_active) {
      linear_color = cg_grade(linear_color, p);
   } else {
      linear_color = white_balance(linear_color, p.temperature, p.tint);
      linear_color = apply_cdl(linear_color, p.gain.xyz, p.lift.xyz, p.gamma.xyz);
   }

   if (dof_active) {
      float coc_norm = dof_coc / max(p.dofMaxCoC, 1e-4);

      DofFields fields = dof_upsample_pair(dof_far_tex, dof_near_tex, dof_pack, in.uv, coc_norm);
      float4 far_field = fields.far_field;
      float4 near_field = fields.near_field;

      // The gather ran on the pre-grade copy, so the fields have to be carried
      // through the same exposure and color transform the sharp image already
      // took, or the blur lands at a different brightness than what it replaces.
      // That transform is cg_grade when the grading suite is on, and the legacy
      // white-balance + CDL otherwise - the same branch the sharp image took.
      float3 far_color;
      float3 near_color;

      if (cg_active) {
         far_color = cg_grade(far_field.rgb * exposure_gain, p);
         near_color = cg_grade(near_field.rgb * exposure_gain, p);
      } else {
         far_color = apply_cdl(white_balance(far_field.rgb * exposure_gain, p.temperature, p.tint),
                               p.gain.xyz, p.lift.xyz, p.gamma.xyz);
         near_color = apply_cdl(white_balance(near_field.rgb * exposure_gain, p.temperature, p.tint),
                                p.gain.xyz, p.lift.xyz, p.gamma.xyz);
      }

      linear_color = mix(linear_color, far_color, saturate(far_field.a));
      linear_color = mix(linear_color, near_color, saturate(near_field.a));
      linear_color = max(linear_color, 0.0);

      int dof_debug = int(round(p.dofDebugView));

      if (dof_debug > 0) {
         float limit = max(p.dofMaxCoC, 1e-4);
         float3 dof_debug_color = float3(saturate(dof_coc / limit), saturate(-dof_coc / limit), 0.0);

         if (dof_debug == 2) {
            dof_debug_color = float3(dof_softness);
         } else if (dof_debug == 3) {
            dof_debug_color = far_field.rgb * exposure_gain;
         } else if (dof_debug == 4) {
            dof_debug_color = near_field.rgb * exposure_gain;
         } else if (dof_debug == 5) {
            // Focus plane: lit where the pixel sits inside the sharp band, so
            // the focus distance can be placed without guessing at it.
            float band = 1.0 - saturate(abs(dof_coc) / (2.0 * kDofPixel));
            dof_debug_color = float3(0.0, band, 0.0);
         } else if (dof_debug == 6) {
            bool reference_half = in.uv.x > 0.5;
            dof_debug_color = reference_half
               ? sample_linear(source, g_linear_sampler, in.uv, p.sqrtEncoded) * exposure_gain
               : linear_color;
         }

         return float4(sqrt(saturate(dof_debug_color)), 1.0);
      }
   }

   float3 pivot = float3(max(p.cgContrastPivot, 1e-3));
   linear_color = (linear_color - pivot) * p.contrast + pivot;
   linear_color = max(linear_color, 0.0);

   float gray = luminance(linear_color);
   linear_color = mix(float3(gray), linear_color, p.saturation);
   linear_color = max(linear_color, 0.0);

   int cg_debug = int(round(p.cgDebugView));

   if (p.cgEnabled > 0.5 && cg_debug > 0) {
      float3 cg_debug_color = linear_color;

      if (cg_debug == 1) {
         float low = min(min(linear_color.r, linear_color.g), linear_color.b);
         float high = max(max(linear_color.r, linear_color.g), linear_color.b);
         cg_debug_color = float3(luminance(linear_color) * 0.35);

         if (high > 0.998) {
            cg_debug_color = float3(1.0, 0.0, 0.0);
         } else if (low < 0.002) {
            cg_debug_color = float3(0.0, 0.3, 1.0);
         }
      } else if (cg_debug == 2) {
         cg_debug_color = saturate(cg_log_encode(linear_color, max(p.cgLogPivot, 1e-3)));
      } else if (cg_debug == 3) {
         float3 encoded = cg_log_encode(linear_color, max(p.cgLogPivot, 1e-3));
         cg_debug_color = cg_range_weights(dot(encoded, luma_weights), p.cgRangeShadow, p.cgRangeHighlight);
      } else if (cg_debug == 4) {
         cg_debug_color = abs(linear_color - ungraded) * 4.0;
      }

      return float4(sqrt(saturate(cg_debug_color)), 1.0);
   }

   if (cg_active && p.cgHighlightRoll > 0.0) {
      linear_color = mix(linear_color, linear_color / (1.0 + linear_color), saturate(p.cgHighlightRoll));
   }

   if (p.bloomIntensity > 0.0) {
      float3 bloom_color = bloom_tex.sample(g_linear_sampler, in.uv).rgb;
      linear_color += bloom_color * p.bloomIntensity;
   }

   // Lens flare. The resolve pass already combined streak, ghosts, halo and
   // dirt, so this is one bilinear fetch. Added in linear space ahead of the
   // tonemap because the artifact happens at the lens, in front of the sensor:
   // letting the curve roll it off is what stops it clipping to flat white.
   bool flare_active = p.flareEnabled > 0.5 && p.flareIntensity > 0.0;
   int flare_debug = int(round(clamp(p.flareDebugView, 0.0, 7.0)));
   bool flare_split_right = flare_debug == 7 && in.uv.x > clamp(p.flareSplitPos, 0.0, 1.0);
   float3 flare_color = float3(0.0);

   if (flare_active) {
      flare_color = max(flare_tex.sample(g_linear_sampler, in.uv).rgb, 0.0);

      if (flare_debug >= 1 && flare_debug <= 6) {
         return float4(sqrt(max(flare_color, 0.0)), 1.0);
      }

      if (p.flareStage < 0.5 && !flare_split_right) {
         linear_color += flare_color;
      }
   }

   if (p.chroma > 0.0) {
      float edge_falloff = dot(center_offset, center_offset);
      float2 aberration = center_offset * p.chroma * 0.02 * edge_falloff;

      // The shifted taps read the raw scene, so lift them by the exposure the
      // graded image already carries or the fringe reads dim against it.
      float3 shifted_r = sample_linear(source, g_linear_sampler, in.uv + aberration, p.sqrtEncoded) * exposure_gain;
      float3 shifted_b = sample_linear(source, g_linear_sampler, in.uv - aberration, p.sqrtEncoded) * exposure_gain;

      // The split rides the same radial falloff as the offset - zero at the
      // optical centre, strongest at the edge - so the centre stays graded and
      // only the periphery fringes rather than reverting to the ungraded image.
      float fringe = saturate(edge_falloff * p.chroma * 1.7);

      linear_color.r = mix(linear_color.r, shifted_r.r, fringe);
      linear_color.b = mix(linear_color.b, shifted_b.b, fringe);
   }

   // An unselected slot binds the 2x2x2 identity, whose single lerp spans the
   // whole range: skipping it entirely is both cheaper and exact.
   bool lut_has_table = p.lutSizeA > 0.5 || p.lutSizeB > 0.5;
   bool lut_active = p.lut > 0.5 && lut_has_table
      && (p.lutMix > 0.0 || p.lutDebugView > 0.5);
   bool lut_split = lut_active && int(round(p.lutDebugView)) == 1
      && in.uv.x < clamp(p.lutSplitPos, 0.0, 1.0);
   float3 lut_before = linear_color;

   // Scene-referred stage: tables authored against a log curve need the HDR
   // value shaped into 0-1 before the lookup, and unshaped after it.
   if (lut_active && !lut_split && p.lutStage > 0.5) {
      float low = min(p.lutShaperMin, p.lutShaperMax - 1.0);
      float high = max(p.lutShaperMax, low + 1.0);
      float3 shaped = saturate((log2(max(linear_color, 1e-5)) - low) / (high - low));
      float3 graded = lut_pair(lut_a, lut_b, shaped, p.lutBlend);

      // exp2 of the window floor is not zero, so decoding straight back lifts
      // pure black to 2^low. Subtract the floor and renormalise.
      float shaper_floor = exp2(low);
      float3 decoded = exp2(mix(low, high, graded));

      linear_color = max(decoded - shaper_floor, 0.0) / max(1.0 - shaper_floor, 1e-6);
      linear_color = lut_blend(linear_color, lut_before, p, true);
   }

   int tonemap_mode = int(round(p.tonemap));
   float3 tonemapped = apply_tonemap(linear_color, tonemap_mode);

   // Per-channel tonemappers skew hue as they compress. Blending toward a
   // luminance-only map restores it without giving up the curve.
   if (cg_active && p.cgHueRestore > 0.0) {
      float scene_luma = max(luminance(linear_color), 1e-4);
      float mapped_luma = apply_tonemap(float3(scene_luma), tonemap_mode).x;
      tonemapped = mix(tonemapped, linear_color * (mapped_luma / scene_luma), saturate(p.cgHueRestore));
   }

   linear_color = tonemapped;

   // Stage 1 is the punchier ReShade rendition: the flare lands on the mapped
   // image and screens rather than adds, so it keeps its own highlights.
   if (flare_active && p.flareStage >= 0.5 && !flare_split_right) {
      float3 mapped_flare = saturate(flare_color);
      linear_color = 1.0 - (1.0 - saturate(linear_color)) * (1.0 - mapped_flare);
   }

   if (flare_active && flare_debug == 7) {
      float split_edge = clamp(p.flareSplitPos, 0.0, 1.0);

      if (abs(in.uv.x - split_edge) < texel.x * 1.5) {
         return float4(1.0, 1.0, 1.0, 1.0);
      }
   }

   if (cg_active && p.cgFade > 0.0) {
      linear_color = mix(linear_color, linear_color * 0.85 + 0.08, saturate(p.cgFade));
   }

   if (cg_active && p.cgGamutClip > 0.5) {
      float peak = max(max(linear_color.r, linear_color.g), linear_color.b);

      if (peak > 1.0) {
         linear_color = mix(float3(1.0), linear_color / peak, 1.0 / peak);
      }
   }

   // Display-referred stage: ReShade-style tables are authored against the
   // encoded backbuffer, so the lookup happens on the encoded value and the
   // result is decoded straight back.
   if (lut_active && !lut_split && p.lutStage < 0.5) {
      // The difference view has to compare against what this stage received,
      // not against the pre-tonemap value, or it reports the tonemap.
      lut_before = linear_color;

      float3 encoded = srgb_encode(linear_color);
      float3 graded = lut_pair(lut_a, lut_b, encoded, p.lutBlend);

      graded = lut_blend(graded, encoded, p, false);
      linear_color = srgb_decode(graded);
   }

   int lut_debug = int(round(p.lutDebugView));

   if (lut_active && lut_debug > 1) {
      float3 lut_debug_color = abs(linear_color - lut_before) * 4.0;

      if (lut_debug == 2) {
         // The ramp reads the table itself rather than the scene, so it stays
         // valid where the scene carries nothing to grade.
         float3 ramp = float3(in.uv.x);

         if (in.uv.y > 0.5) {
            ramp = float3(in.uv.x, 1.0 - in.uv.x, abs(0.5 - in.uv.x) * 2.0);
         }

         lut_debug_color = lut_pair(lut_a, lut_b, ramp, p.lutBlend);

         return float4(lut_debug_color, 1.0);
      }

      return float4(sqrt(saturate(lut_debug_color)), 1.0);
   }

   if (lut_active && lut_debug == 1) {
      float divider = abs(in.uv.x - clamp(p.lutSplitPos, 0.0, 1.0));

      if (divider < texel.x) {
         linear_color = float3(1.0);
      }
   }

   if (p.vignette > 0.0) {
      float radius = max(p.vignetteRadius, 1e-3);
      float dist = length(center_offset) / radius;
      float falloff = smoothstep(1.0, 0.4, dist);
      float vignette_factor = mix(1.0, falloff, p.vignette);
      linear_color *= vignette_factor;
   }

   if (p.grain > 0.0) {
      // Wrap the temporal phase: p.time grows without bound over a session, and
      // an unbounded hash argument loses precision and develops visible
      // structure. The wrap still steps the offset every frame, so grain moves.
      float temporal_phase = fmod(p.time * 137.0, 1024.0);
      float2 grain_uv = in.uv * texture_size + temporal_phase;
      float noise = hash_noise(grain_uv) - 0.5;

      float grain_luma = luminance(linear_color);
      float highlight_mask = 1.0 - smoothstep(0.4, 1.0, grain_luma);

      linear_color += noise * p.grain * 0.08 * highlight_mask;
      linear_color = max(linear_color, 0.0);
   }

   float3 result;

   if (p.sqrtEncoded > 0.5) {
      result = sqrt(saturate(linear_color));
   } else {
      result = pow(saturate(linear_color), float3(1.0 / 2.2));
   }

   // The scene target is RGB10A2Unorm, so a graded gradient bands visibly.
   // Triangular-PDF noise at one LSB costs nothing and removes it.
   if (p.cgEnabled > 0.5 && p.cgDither > 0.5) {
      float2 dither_uv = in.uv * texture_size;
      float noise = hash_noise(dither_uv) + hash_noise(dither_uv + 17.13) - 1.0;
      result = saturate(result + noise * (1.0 / 1023.0));
   }

   if (p.cgEnabled > 0.5 && p.cgSplitView > 0.5) {
      float divider = abs(in.uv.x - clamp(p.cgSplitPos, 0.0, 1.0));

      if (divider < texel.x) {
         result = float3(1.0);
      }
   }

   return float4(result, 1.0);
}

// Sharpening runs as its own pass after the composite, so it works on the image
// that is actually presented: exposure, tonemap, bloom and every lighting term
// are resolved by then. The values it reads are still sqrt-encoded, which is
// already a perceptual space, so the whole operator stays in that domain and
// never pays for a decode/encode round trip.
