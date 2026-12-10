#include "PSGIPanel.h"

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "imgui.h"

static void gi_reset_defaults(void);

static void gi_apply_preset(float amount, float radius, float sky, float saturation,
                            int samples, int rings, float render_scale) {
   gi_reset_defaults();
   ps_engine_set_param(PS_SLOT_GI_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_GI_AMOUNT, amount);
   ps_engine_set_param(PS_SLOT_GI_RADIUS, radius);
   ps_engine_set_param(PS_SLOT_GI_SKY_AMOUNT, sky);
   ps_engine_set_param(PS_SLOT_GI_SATURATION, saturation);
   ps_engine_set_param(PS_SLOT_GI_SAMPLES, (float)samples);
   ps_engine_set_param(PS_SLOT_GI_RINGS, (float)rings);
   ps_engine_set_param(PS_SLOT_GI_RENDER_SCALE, render_scale);
}

static void gi_reset_defaults(void) {
   for (int slot = PS_SLOT_GI_ENABLED; slot <= PS_SLOT_GI_LUMA_PROTECT; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static void ps_overlay_window_gi(bool *open) {
   if (!begin_advanced_window("Global illum advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("gi_advanced")) {
      if (ImGui::BeginTabItem("Quality##gi")) {
         slot_slider_int("Samples per ring##gi", PS_SLOT_GI_SAMPLES, 8, 48);
         slot_slider_int("Rings##gi", PS_SLOT_GI_RINGS, 1, 4);
         slot_render_scale_combo("Render scale##gi", PS_SLOT_GI_RENDER_SCALE);
         slot_slider("Falloff##gi", PS_SLOT_GI_FALLOFF, 0.25f, 4.0f, "%.2f");
         slot_slider("Thickness##gi", PS_SLOT_GI_THICKNESS, 0.05f, 4.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Filtering##gi")) {
         slot_slider_int("Blur radius##gi", PS_SLOT_GI_BLUR_RADIUS, 0, 6);
         slot_slider("Blur sharpness##gi", PS_SLOT_GI_BLUR_SHARP, 0.0f, 4.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Fades##gi")) {
         slot_slider("Fade start##gi", PS_SLOT_GI_FADE_START, 0.0f, 1.0f, "%.3f");
         slot_slider("Fade end##gi", PS_SLOT_GI_FADE_END, 0.0f, 1.0f, "%.3f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##gi")) {
         static const char *debug_views[] = {"Off", "GI only", "Sky light only", "Normals", "Depth"};
         slot_combo("Debug view##gi", PS_SLOT_GI_DEBUG_VIEW, debug_views, 5);
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_gi_draw(void) {
   static bool advanced_open = false;

   bool gi_on = feature_header_row("Global illumination", PS_SLOT_GI_ENABLED,
                                   "Global illum advanced", &advanced_open, gi_reset_defaults);

   ps_overlay_window_gi(&advanced_open);

   if (!gi_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##gi")) {
      static const char *presets[] = {"Subtle", "Balanced", "Vivid", "Dramatic"};
      int preset = preset_row("gi_presets", presets, 4);

      if (preset == 0) {
         gi_apply_preset(0.6f, 16.0f, 0.6f, 1.1f, 12, 2, 0.25f);
      } else if (preset == 1) {
         gi_apply_preset(1.0f, 24.0f, 1.0f, 1.3f, 16, 3, 0.25f);
      } else if (preset == 2) {
         gi_apply_preset(1.5f, 32.0f, 1.4f, 1.7f, 20, 3, 0.25f);
      } else if (preset == 3) {
         gi_apply_preset(2.0f, 48.0f, 1.8f, 2.0f, 24, 4, 0.25f);
      }
   }

   if (section_header("Light##gi")) {
      slot_slider("Amount##gi", PS_SLOT_GI_AMOUNT, 0.0f, 4.0f, "%.2f");
      slot_slider("Radius##gi", PS_SLOT_GI_RADIUS, 4.0f, 80.0f, "%.1f");
      slot_slider("Sky light##gi", PS_SLOT_GI_SKY_AMOUNT, 0.0f, 3.0f, "%.2f");
      slot_slider("Saturation##gi", PS_SLOT_GI_SATURATION, 0.0f, 3.0f, "%.2f");
      slot_slider("Response##gi", PS_SLOT_GI_POWER, 0.25f, 4.0f, "%.2f");
   }

   if (section_header("Blending##gi")) {
      slot_slider("Albedo tint##gi", PS_SLOT_GI_ALBEDO_TINT, 0.0f, 1.0f, "%.2f");
      slot_slider("Fill occluded##gi", PS_SLOT_GI_AO_WEIGHT, 0.0f, 1.0f, "%.2f");
      slot_slider("Highlight protect##gi", PS_SLOT_GI_LUMA_PROTECT, 0.0f, 1.0f, "%.2f");
   }

   if (!gi_on) {
      ImGui::EndDisabled();
   }
}
