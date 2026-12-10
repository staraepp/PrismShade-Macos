#include "PSSRPanel.h"

#include <cmath>

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "imgui.h"

static void ssr_reset_defaults(void);

// A preset describes what the reflections look like, not what they cost, so the render scale
// the devs are on survives it. It is read before the reset and restored after.
static void ssr_apply_preset(float intensity, float roughness, int steps,
                             float history_weight, float thickness,
                             float fresnel, float gloss_luma,
                             float gloss_thresh, float spatial_strength) {
   float render_scale = ps_engine_get_param(PS_SLOT_SSR_RENDER_SCALE);

   ssr_reset_defaults();
   ps_engine_set_param(PS_SLOT_SSR_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_INTENSITY, intensity);
   ps_engine_set_param(PS_SLOT_SSR_ROUGHNESS, roughness);
   ps_engine_set_param(PS_SLOT_SSR_FRESNEL, fresnel);
   ps_engine_set_param(PS_SLOT_SSR_GLOSS_LUMA, gloss_luma);
   ps_engine_set_param(PS_SLOT_SSR_GLOSS_THRESH, gloss_thresh);
   ps_engine_set_param(PS_SLOT_SSR_STEPS, (float)steps);
   ps_engine_set_param(PS_SLOT_SSR_RENDER_SCALE, render_scale);
   ps_engine_set_param(PS_SLOT_SSR_THICKNESS, thickness);
   ps_engine_set_param(PS_SLOT_SSR_THICKNESS_SLOPE, 0.008f);
   ps_engine_set_param(PS_SLOT_SSR_THICKNESS_MAX, fmaxf(thickness * 2.0f, 1.0f));
   ps_engine_set_param(PS_SLOT_SSR_GLOSS_SOFTNESS, 0.20f);
   ps_engine_set_param(PS_SLOT_SSR_TRAVERSAL_MODE, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_MISS_FADE, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_ORIGIN_BIAS, 0.04f);
   ps_engine_set_param(PS_SLOT_SSR_ORIGIN_SCALE, 0.003f);
   ps_engine_set_param(PS_SLOT_SSR_CONFIDENCE_FLOOR, 0.03f);
   ps_engine_set_param(PS_SLOT_SSR_TEMPORAL, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_HISTORY_WEIGHT, history_weight);
   ps_engine_set_param(PS_SLOT_SSR_DEPTH_REJECT, 8.0f);
   ps_engine_set_param(PS_SLOT_SSR_CLAMP_SIZE, 0.75f);
   ps_engine_set_param(PS_SLOT_SSR_JITTER_FRAMES, 8.0f);
   ps_engine_set_param(PS_SLOT_SSR_VARIANCE_BLUR, 0.75f);
   ps_engine_set_param(PS_SLOT_SSR_RADIANCE_REJECT, 0.18f);
   ps_engine_set_param(PS_SLOT_SSR_NORMAL_REJECT, 0.12f);
   ps_engine_set_param(PS_SLOT_SSR_HIT_REJECT, 0.12f);
   ps_engine_set_param(PS_SLOT_SSR_REACTIVE, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_HISTORY_FRAMES, 12.0f);
   ps_engine_set_param(PS_SLOT_SSR_SPATIAL_STRENGTH, spatial_strength);
   ps_engine_set_param(PS_SLOT_SSR_FIREFLY_CLAMP, 4.0f);
   ps_engine_set_param(PS_SLOT_SSR_DENOISE_DEPTH, 8.0f);
   ps_engine_set_param(PS_SLOT_SSR_DENOISE_NORMAL, 24.0f);
   ps_engine_set_param(PS_SLOT_SSR_HOLE_FILL, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_HOLE_RADIUS, 6.0f);
   ps_engine_set_param(PS_SLOT_SSR_CONTACT_HARDENING, 1.0f);
   ps_engine_set_param(PS_SLOT_SSR_CONTACT_FALLOFF, 6.0f);
}

static void ssr_reset_defaults(void) {
   for (int slot = PS_SLOT_SSR_ENABLED; slot <= PS_SLOT_SSR_PRESET; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }

   for (int slot = PS_SLOT_SSR_TEMPORAL; slot <= PS_SLOT_SSR_VARIANCE_BLUR; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }

   for (int slot = PS_SLOT_SSR_TRAVERSAL_MODE; slot <= PS_SLOT_SSR_GLOSS_SOFTNESS; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }

   for (int slot = PS_SLOT_SSR_HOLE_FILL; slot <= PS_SLOT_SSR_CONTACT_FALLOFF; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }

   for (int slot = PS_SLOT_RT_MODE; slot <= PS_SLOT_RT_GHOST_FILTER; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static void ps_overlay_window_ssr(bool *open) {
   if (!begin_advanced_window("Reflections advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("ssr_advanced")) {
      if (ImGui::BeginTabItem("Tracing")) {
         static const char *traversal_modes[] = {"Off", "On"};
         slot_combo("Hi-Z empty space skip", PS_SLOT_SSR_TRAVERSAL_MODE, traversal_modes, 2);
         slot_slider_int("March steps", PS_SLOT_SSR_STEPS, 4, 96);
         slot_slider("Max distance", PS_SLOT_SSR_DISTANCE, 5.0f, 300.0f, "%.0f");
         slot_slider("Base thickness", PS_SLOT_SSR_THICKNESS, 0.05f, 3.0f, "%.2f");
         slot_slider("Thickness growth", PS_SLOT_SSR_THICKNESS_SLOPE, 0.0f, 0.03f, "%.3f");
         slot_slider("Maximum thickness", PS_SLOT_SSR_THICKNESS_MAX, 0.10f, 4.0f, "%.2f");
         slot_slider("Origin bias", PS_SLOT_SSR_ORIGIN_BIAS, 0.0f, 0.20f, "%.3f");
         slot_slider("Origin depth scale", PS_SLOT_SSR_ORIGIN_SCALE, 0.0f, 0.01f, "%.4f");
         slot_slider("Confidence floor", PS_SLOT_SSR_CONFIDENCE_FLOOR, 0.0f, 0.25f, "%.3f");
         slot_slider("Partial coverage", PS_SLOT_SSR_MISS_FADE, 0.0f, 1.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Quality##ssr")) {
         slot_render_scale_combo("Render scale##ssr", PS_SLOT_SSR_RENDER_SCALE);
         slot_slider("Spatial denoise", PS_SLOT_SSR_SPATIAL_STRENGTH, 0.0f, 2.0f, "%.2f");
         slot_slider("Firefly clamp", PS_SLOT_SSR_FIREFLY_CLAMP, 1.0f, 12.0f, "%.1f");
         slot_slider("Depth preservation", PS_SLOT_SSR_DENOISE_DEPTH, 0.0f, 32.0f, "%.1f");
         slot_slider("Normal preservation", PS_SLOT_SSR_DENOISE_NORMAL, 0.0f, 64.0f, "%.1f");
         slot_slider("Contact hardening", PS_SLOT_SSR_CONTACT_HARDENING, 0.0f, 1.0f, "%.2f");
         slot_slider("Contact distance", PS_SLOT_SSR_CONTACT_FALLOFF, 0.5f, 40.0f, "%.1f");
         slot_slider("Hole fill", PS_SLOT_SSR_HOLE_FILL, 0.0f, 1.0f, "%.2f");
         slot_slider("Hole fill radius", PS_SLOT_SSR_HOLE_RADIUS, 0.0f, 8.0f, "%.1f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Ray tracing##ssr")) {
         static const char *surfaces[] = {"Floors only", "All surfaces"};
         static const char *ray_debug_views[] = {"Off", "Who answered", "Ray color", "Ray distance"};

         slot_slider("Max ray distance", PS_SLOT_RT_MAX_DISTANCE, 20.0f, 1000.0f, "%.0f");
         slot_slider("Lighting", PS_SLOT_RT_LIGHTING, 0.0f, 3.0f, "%.2f");
         slot_combo("Reflecting surfaces", PS_SLOT_RT_SURFACES, surfaces, 2);
         slot_slider("Resolution (0 = automatic)", PS_SLOT_RT_RESOLUTION, 0.0f, 1.0f, "%.2f");
         slot_slider("On-screen match tolerance", PS_SLOT_RT_VISIBLE_TOLERANCE, 0.005f, 0.25f, "%.3f");
         slot_checkbox("Set aside parts the game hides", PS_SLOT_RT_GHOST_FILTER);
         slot_combo("Debug view##rt", PS_SLOT_RT_DEBUG_VIEW, ray_debug_views, 4);

         if ((int)roundf(slot_value(PS_SLOT_RT_DEBUG_VIEW)) > 0) {
            ImGui::TextWrapped("Shown over the reflected pixels. Pick Raw reflection under Debug to see it without filtering.");
         }

         ImGui::TextWrapped("Automatic resolution traces as many rays as fit a small GPU time budget. "
                            "A fixed value keeps the same ray count whatever the cost.");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Fades##ssr")) {
         slot_slider("Edge fade##ssr", PS_SLOT_SSR_EDGE_FADE, 0.01f, 0.5f, "%.2f");
         slot_slider("Horizon fade##ssr", PS_SLOT_SSR_DEPTH_FADE, 0.05f, 0.99f, "%.2f");
         slot_checkbox("Mask sky hits", PS_SLOT_SSR_SKY_MASK);
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##ssr")) {
         static const char *debug_views[] = {
            "Off", "Confidence", "Gloss mask", "Raw reflection", "Normals", "Hit depth", "History age"
         };
         slot_combo("Debug view##ssr", PS_SLOT_SSR_DEBUG_VIEW, debug_views, 7);
         if ((int)roundf(slot_value(PS_SLOT_SSR_DEBUG_VIEW)) == 3) {
            ImGui::TextWrapped("Unmasked trace hits before fades, filtering and blend. Black means no accepted hit.");
         }
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_ssr_draw(void) {
   static bool advanced_open = false;

   bool ssr_on = feature_header_row("Reflections", PS_SLOT_SSR_ENABLED,
                                    "Reflections advanced", &advanced_open, ssr_reset_defaults);

   ps_overlay_window_ssr(&advanced_open);

   if (!ssr_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets")) {
      static const char *presets[] = {"Subtle", "Glossy", "Very Glossy", "Mirror"};
      int preset = preset_row("ssr_presets", presets, 4);

      if (preset == 0) {
         ssr_apply_preset(0.32f, 0.58f, 32, 0.74f, 0.55f, 1.0f, 0.72f, 0.46f, 1.10f);
      } else if (preset == 1) {
         ssr_apply_preset(0.75f, 0.34f, 48, 0.70f, 0.62f, 1.0f, 0.56f, 0.54f, 1.00f);
      } else if (preset == 2) {
         ssr_apply_preset(0.92f, 0.20f, 56, 0.66f, 0.52f, 0.85f, 0.42f, 0.60f, 0.85f);
      } else if (preset == 3) {
         ssr_apply_preset(1.0f, 0.06f, 72, 0.58f, 0.35f, 0.55f, 0.22f, 0.68f, 0.55f);
      }
   }

   if (section_header("Appearance")) {
      slot_slider("Intensity##ssr", PS_SLOT_SSR_INTENSITY, 0.0f, 2.0f, "%.2f");
      slot_slider("Roughness##ssr", PS_SLOT_SSR_ROUGHNESS, 0.0f, 1.0f, "%.2f");
      slot_slider("Tint##ssr", PS_SLOT_SSR_TINT, -1.0f, 1.0f, "%.2f");
      slot_slider("Saturation##ssr", PS_SLOT_SSR_SATURATION, 0.0f, 2.0f, "%.2f");
   }

   if (section_header("Ray tracing")) {
      static const char *ray_modes[] = {"Off", "Hybrid", "Full"};

      slot_combo("Mode##rt", PS_SLOT_RT_MODE, ray_modes, 3);

      ImGui::TextWrapped("Hybrid traces the scene only where the screen cannot answer, such as a reflection "
                         "of something behind you. Full lets traced hits replace nearer-looking screen hits. "
                         "Needs the ray traced reflections switch in the launcher's Game settings and a "
                         "restart of the game.");
   }

   if (section_header("Material masking")) {
      slot_slider("Fresnel##ssr", PS_SLOT_SSR_FRESNEL, 0.0f, 1.0f, "%.2f");
      slot_slider("Floor bias##ssr", PS_SLOT_SSR_FLOOR_BIAS, 0.25f, 6.0f, "%.2f");
      slot_slider("Gloss keying##ssr", PS_SLOT_SSR_GLOSS_LUMA, 0.0f, 1.0f, "%.2f");
      slot_slider("Gloss threshold##ssr", PS_SLOT_SSR_GLOSS_THRESH, 0.05f, 1.0f, "%.2f");
      slot_slider("Gloss softness##ssr", PS_SLOT_SSR_GLOSS_SOFTNESS, 0.01f, 0.5f, "%.2f");

      ImGui::TextWrapped("Gloss keying uses brightness, not material data. Set it to zero to include bright surfaces.");
   }

   if (section_header("Stability")) {
      slot_checkbox("Temporal accumulation", PS_SLOT_SSR_TEMPORAL);

      bool temporal_on = slot_flag(PS_SLOT_SSR_TEMPORAL);

      if (!temporal_on) {
         ImGui::BeginDisabled();
      }

      slot_slider("History weight##ssr", PS_SLOT_SSR_HISTORY_WEIGHT, 0.0f, 0.97f, "%.2f");
      slot_slider_int("History frames##ssr", PS_SLOT_SSR_HISTORY_FRAMES, 1, 32);
      slot_slider("Depth rejection##ssr", PS_SLOT_SSR_DEPTH_REJECT, 0.0f, 16.0f, "%.1f");
      slot_slider("Radiance rejection##ssr", PS_SLOT_SSR_RADIANCE_REJECT, 0.01f, 1.0f, "%.2f");
      slot_slider("Normal rejection##ssr", PS_SLOT_SSR_NORMAL_REJECT, 0.01f, 1.0f, "%.2f");
      slot_slider("Hit-depth rejection##ssr", PS_SLOT_SSR_HIT_REJECT, 0.01f, 1.0f, "%.2f");
      slot_slider("Motion response##ssr", PS_SLOT_SSR_REACTIVE, 0.0f, 2.0f, "%.2f");
      slot_slider("Clamp box##ssr", PS_SLOT_SSR_CLAMP_SIZE, 0.25f, 3.0f, "%.2f");
      slot_slider("Variance blur##ssr", PS_SLOT_SSR_VARIANCE_BLUR, 0.0f, 1.0f, "%.2f");

      if (!temporal_on) {
         ImGui::EndDisabled();
      }
   }

   float thickness = slot_value(PS_SLOT_SSR_THICKNESS);
   float thickness_max = slot_value(PS_SLOT_SSR_THICKNESS_MAX);
   bool unsafe_thickness = thickness > 2.0f || thickness_max > 3.0f;

   if (unsafe_thickness) {
      ImGui::TextColored(ImVec4(1.0f, 0.60f, 0.20f, 1.0f),
                         "Large thickness can accept unrelated geometry behind a hit");
   }

   if (!ssr_on) {
      ImGui::EndDisabled();
   }
}
