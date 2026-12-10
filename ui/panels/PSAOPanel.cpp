#include "PSAOPanel.h"

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "imgui.h"

static void reset_defaults(void) {
   for (int slot = PS_SLOT_AO_ENABLED; slot <= PS_SLOT_IL_FALLOFF; slot += 1) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static void apply_preset(float amount, float radius, int samples, float power,
                         float blur_radius, float indirect_amount, float render_scale) {
   reset_defaults();
   ps_engine_set_param(PS_SLOT_AO_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_AO_AMOUNT, amount);
   ps_engine_set_param(PS_SLOT_AO_RADIUS, radius);
   ps_engine_set_param(PS_SLOT_AO_SAMPLES, static_cast<float>(samples));
   ps_engine_set_param(PS_SLOT_AO_POWER, power);
   ps_engine_set_param(PS_SLOT_AO_BLUR_RADIUS, blur_radius);
   ps_engine_set_param(PS_SLOT_IL_ENABLED, indirect_amount > 0.0f ? 1.0f : 0.0f);
   ps_engine_set_param(PS_SLOT_IL_AMOUNT, indirect_amount);
   ps_engine_set_param(PS_SLOT_AO_RENDER_SCALE, render_scale);
}

static void draw_advanced_window(bool *open) {
   if (!begin_advanced_window("Occlusion advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("ao_advanced")) {
      if (ImGui::BeginTabItem("Quality")) {
         slot_slider_int("Samples", PS_SLOT_AO_SAMPLES, 4, 64);
         slot_render_scale_combo("Render scale", PS_SLOT_AO_RENDER_SCALE);
         slot_slider("Camera FOV", PS_SLOT_AO_FOV, 40.0f, 110.0f, "%.0f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Filtering")) {
         slot_slider_int("Blur radius", PS_SLOT_AO_BLUR_RADIUS, 0, 6);
         slot_slider("Blur sharpness", PS_SLOT_AO_BLUR_SHARP, 0.0f, 4.0f, "%.2f");
         slot_slider("Normal bias", PS_SLOT_AO_NORMAL_BIAS, 0.0f, 0.9f, "%.2f");
         slot_slider("Thickness", PS_SLOT_AO_THICKNESS, 0.05f, 4.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Fades")) {
         slot_slider("Fade start", PS_SLOT_AO_FADE_START, 0.0f, 1.0f, "%.3f");
         slot_slider("Fade end", PS_SLOT_AO_FADE_END, 0.0f, 1.0f, "%.3f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug")) {
         static const char *debug_views[] = {"Off", "Occlusion", "Bounce light", "Normals", "Depth"};
         slot_combo("Debug view", PS_SLOT_AO_DEBUG_VIEW, debug_views, 5);
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_ao_draw(void) {
   static bool advanced_open = false;

   bool enabled = feature_header_row("Occlusion", PS_SLOT_AO_ENABLED,
                                     "Occlusion advanced", &advanced_open, reset_defaults);
   draw_advanced_window(&advanced_open);

   if (!enabled) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets")) {
      static const char *presets[] = {"Subtle", "Balanced", "Cinematic", "Ultra"};
      int preset = preset_row("ao_presets", presets, 4);

      if (preset == 0) {
         apply_preset(0.7f, 1.6f, 12, 1.2f, 2.0f, 0.0f, 0.25f);
      } else if (preset == 1) {
         apply_preset(1.2f, 2.5f, 20, 1.4f, 2.0f, 0.0f, 0.25f);
      } else if (preset == 2) {
         apply_preset(1.8f, 4.0f, 32, 1.6f, 3.0f, 1.0f, 0.25f);
      } else if (preset == 3) {
         apply_preset(2.2f, 5.5f, 48, 1.7f, 3.0f, 1.4f, 0.25f);
      }
   }

   if (section_header("Shape")) {
      slot_slider("Amount", PS_SLOT_AO_AMOUNT, 0.0f, 4.0f, "%.2f");
      slot_slider("Radius", PS_SLOT_AO_RADIUS, 0.1f, 20.0f, "%.2f");
      slot_slider("Contrast", PS_SLOT_AO_POWER, 0.25f, 4.0f, "%.2f");
      slot_slider("Multi bounce", PS_SLOT_AO_MULTI_BOUNCE, 0.0f, 1.0f, "%.2f");

      static const char *blend_modes[] = {
         "Multiply", "Lighting aware", "Ambient only", "Darken only",
      };
      slot_combo("Blend mode", PS_SLOT_AO_BLEND_MODE, blend_modes, 4);
   }

   if (section_header("Bounce light")) {
      slot_checkbox("Enable bounce light", PS_SLOT_IL_ENABLED);
      bool indirect_enabled = slot_flag(PS_SLOT_IL_ENABLED);

      if (!indirect_enabled) {
         ImGui::BeginDisabled();
      }

      slot_slider("Amount##il", PS_SLOT_IL_AMOUNT, 0.0f, 4.0f, "%.2f");
      slot_slider("Saturation##il", PS_SLOT_IL_SATURATION, 0.0f, 3.0f, "%.2f");
      slot_slider("Falloff##il", PS_SLOT_IL_FALLOFF, 0.0f, 4.0f, "%.2f");

      if (!indirect_enabled) {
         ImGui::EndDisabled();
      }
   }

   if (!enabled) {
      ImGui::EndDisabled();
   }
}
