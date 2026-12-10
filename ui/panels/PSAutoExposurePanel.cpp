#include "PSAutoExposurePanel.h"

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSRenderState.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"

#include <cmath>

static void ae_reset_defaults(void);

static void ae_apply_preset(float target_luma, float min_ev, float max_ev,
                            float speed_up, float speed_down, int meter_mode) {
   ae_reset_defaults();
   ps_engine_set_param(PS_SLOT_AE_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_AE_TARGET_LUMA, target_luma);
   ps_engine_set_param(PS_SLOT_AE_MIN_EV, min_ev);
   ps_engine_set_param(PS_SLOT_AE_MAX_EV, max_ev);
   ps_engine_set_param(PS_SLOT_AE_SPEED_UP, speed_up);
   ps_engine_set_param(PS_SLOT_AE_SPEED_DOWN, speed_down);
   ps_engine_set_param(PS_SLOT_AE_METER_MODE, (float)meter_mode);
}

static void ae_reset_defaults(void) {
   for (int slot = PS_SLOT_AE_ENABLED; slot <= PS_SLOT_AE_LUM_CEIL; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

// Darkening is expressed as a positive stop count in the panel, while the
// param carries the signed EV floor the adaptation clamps against.
static void slot_slider_negated(const char *label, int slot, float low, float high, const char *format) {
   float value = -slot_value(slot);

   ImGui::PushID(label);
   if (ps_md_slider_float("##v", &value, low, high, format)) {
      ps_engine_set_param(slot, -value);
   }
   ImGui::PopID();

   slot_label_right(label);
}

static void ps_overlay_window_ae(bool *open) {
   if (!begin_advanced_window("Auto exposure advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("ae_advanced")) {
      if (ImGui::BeginTabItem("Metering##ae")) {
         static const char *meter_modes[] = {"Average", "Center weighted", "Spot"};
         slot_combo("Metering##ae", PS_SLOT_AE_METER_MODE, meter_modes, 3);
         slot_slider("Luma floor##ae", PS_SLOT_AE_LUM_FLOOR, 0.0001f, 0.01f, "%.4f");
         slot_slider("Luma ceiling##ae", PS_SLOT_AE_LUM_CEIL, 1.0f, 32.0f, "%.1f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##ae")) {
         static const char *debug_views[] = {"Off", "Metered luma", "Meter weight", "Split A/B"};
         slot_combo("Debug view##ae", PS_SLOT_AE_DEBUG_VIEW, debug_views, 4);
         ImGui::TextDisabled("Split A/B adapts the left half and leaves the right at 0 EV");
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_auto_exposure_draw(void) {
   static bool advanced_open = false;

   bool ae_on = feature_header_row("Auto exposure", PS_SLOT_AE_ENABLED,
                                   "Auto exposure advanced", &advanced_open, ae_reset_defaults);

   ps_overlay_window_ae(&advanced_open);

   if (!ae_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##ae")) {
      static const char *presets[] = {"Subtle", "Cinematic", "Responsive", "Interior"};
      int preset = preset_row("ae_presets", presets, 4);

      if (preset == 0) {
         ae_apply_preset(0.18f, -1.5f, 1.5f, 2.0f, 0.7f, 1);
      } else if (preset == 1) {
         ae_apply_preset(0.16f, -2.5f, 2.5f, 3.0f, 0.8f, 1);
      } else if (preset == 2) {
         ae_apply_preset(0.18f, -3.0f, 3.0f, 6.0f, 3.0f, 1);
      } else if (preset == 3) {
         ae_apply_preset(0.22f, -1.0f, 3.5f, 3.0f, 1.0f, 1);
      }
   }

   if (section_header("Response##ae")) {
      slot_slider("Target brightness##ae", PS_SLOT_AE_TARGET_LUMA, 0.05f, 0.50f, "%.3f");
      slot_slider("Adapt speed bright##ae", PS_SLOT_AE_SPEED_UP, 0.25f, 8.0f, "%.2f EV/s");
      slot_slider("Adapt speed dark##ae", PS_SLOT_AE_SPEED_DOWN, 0.25f, 8.0f, "%.2f EV/s");
      slot_slider("Compensation##ae", PS_SLOT_AE_COMPENSATION, -2.0f, 2.0f, "%.2f EV");
   }

   if (section_header("Range##ae")) {
      slot_slider("Max brighten##ae", PS_SLOT_AE_MAX_EV, 0.0f, 4.0f, "%.2f EV");
      slot_slider_negated("Max darken##ae", PS_SLOT_AE_MIN_EV, 0.0f, 4.0f, "%.2f EV");
   }

   if (section_header("Adaptation##ae")) {
      float current_ev = 0.0f;
      float average_luma = 0.0f;

      ps_render_ae_state(&current_ev, &average_luma);

      stat_row_fmt("Current EV", NULL, "%+.3f", current_ev);
      stat_row_fmt("Scene luma", NULL, "%.5f", average_luma);
      stat_row_fmt("Gain applied", NULL, "%.3fx", powf(2.0f, current_ev));

      ImGui::TextDisabled("Metering runs pre-grade on a 64x64 reduction of the scene");
   }

   if (!ae_on) {
      ImGui::EndDisabled();
   }
}
