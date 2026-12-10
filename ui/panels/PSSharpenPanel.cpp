#include "PSSharpenPanel.h"

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"

static void sharp_reset_defaults(void);

static void sharp_apply_preset(float amount, float radius, float bias, float threshold,
                               float overshoot, float adapt, int mode, int blend,
                               float clarity, int preset) {
   sharp_reset_defaults();
   ps_engine_set_param(PS_SLOT_SHARP_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_SHARP_AMOUNT, amount);
   ps_engine_set_param(PS_SLOT_SHARP_RADIUS, radius);
   ps_engine_set_param(PS_SLOT_SHARP_DETAIL_BIAS, bias);
   ps_engine_set_param(PS_SLOT_SHARP_THRESHOLD, threshold);
   ps_engine_set_param(PS_SLOT_SHARP_OVERSHOOT, overshoot);
   ps_engine_set_param(PS_SLOT_SHARP_ADAPT, adapt);
   ps_engine_set_param(PS_SLOT_SHARP_MODE, (float)mode);
   ps_engine_set_param(PS_SLOT_SHARP_BLEND_MODE, (float)blend);
   ps_engine_set_param(PS_SLOT_CLARITY_AMOUNT, clarity);
   ps_engine_set_param(PS_SLOT_SHARP_PRESET, (float)preset);
}

static void sharp_reset_defaults(void) {
   for (int slot = PS_SLOT_SHARP_ENABLED; slot <= PS_SLOT_SHARP_PRESET; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

// Sharpening is judged by comparison rather than in absolute terms, so the split
// wipe gets a control of its own rather than living only in the debug combo.
static void sharp_split_row(void) {
   bool split_on = slot_value(PS_SLOT_SHARP_DEBUG_VIEW) > 3.5f;

   if (ps_md_checkbox("Split preview", &split_on)) {
      ps_engine_set_param(PS_SLOT_SHARP_DEBUG_VIEW, split_on ? 4.0f : 0.0f);
   }

   if (!split_on) {
      ImGui::BeginDisabled();
   }

   slot_slider("Split position##sharp", PS_SLOT_SHARP_SPLIT_POS, 0.0f, 1.0f, "%.2f");

   if (!split_on) {
      ImGui::EndDisabled();
   }

   ImGui::TextDisabled("Left of the seam is sharpened, right is the untouched grade");
}

static void ps_overlay_window_sharp(bool *open) {
   if (!begin_advanced_window("Sharpening advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("sharp_advanced")) {
      if (ImGui::BeginTabItem("Response##sharp")) {
         slot_slider("Contrast adaptation##sharp", PS_SLOT_SHARP_ADAPT, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Pulls strength back where the neighbourhood is already high contrast");

         static const char *blends[] = {"Add", "Overlay", "Soft light"};
         slot_combo("Blend##sharp", PS_SLOT_SHARP_BLEND_MODE, blends, 3);
         slot_slider("Luma only##sharp", PS_SLOT_SHARP_LUMA_ONLY, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("At 1 chroma rides the sharpened luma, which keeps colour fringes off edges");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Depth##sharp")) {
         bool depth_ready = slot_value(PS_SLOT_DEPTH_VALID) > 0.5f;

         if (!depth_ready) {
            ImGui::TextDisabled("Depth is unavailable here, so these apply once you are in a game");
            ImGui::BeginDisabled();
         }

         slot_slider("Sky mask##sharp", PS_SLOT_SHARP_SKY_MASK, 0.0f, 1.0f, "%.2f");
         slot_slider("Fade start##sharp", PS_SLOT_SHARP_DEPTH_START, 0.0f, 1.0f, "%.3f");
         slot_slider("Fade end##sharp", PS_SLOT_SHARP_DEPTH_END, 0.0f, 1.0f, "%.3f");
         slot_slider("Near boost##sharp", PS_SLOT_SHARP_DEPTH_BOOST, 0.0f, 2.0f, "%.2f");

         if (!depth_ready) {
            ImGui::EndDisabled();
         }

         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Clarity##sharp")) {
         slot_render_scale_combo("Blur scale##sharp", PS_SLOT_CLARITY_SCALE);
         ImGui::TextDisabled("Clarity is low frequency, so a quarter-res reference costs least and looks the same");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##sharp")) {
         static const char *debug_views[] = {"Off", "Detail signal", "Edge mask", "Depth fade", "Split screen"};
         slot_combo("Debug view##sharp", PS_SLOT_SHARP_DEBUG_VIEW, debug_views, 5);
         slot_slider("Split position##sharpdbg", PS_SLOT_SHARP_SPLIT_POS, 0.0f, 1.0f, "%.2f");
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_sharpen_draw(void) {
   static bool advanced_open = false;

   bool sharp_on = feature_header_row("Sharpening", PS_SLOT_SHARP_ENABLED,
                                      "Sharpening advanced", &advanced_open, sharp_reset_defaults);

   ps_overlay_window_sharp(&advanced_open);

   if (!sharp_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##sharp")) {
      static const char *presets[] = {"Subtle", "Crisp", "Fine detail", "Clarity"};
      int preset = preset_row("sharp_presets", presets, 4);

      if (preset == 0) {
         sharp_apply_preset(0.35f, 1.0f, 0.15f, 0.03f, 0.25f, 0.7f, 0, 0, 0.0f, 1);
      } else if (preset == 1) {
         sharp_apply_preset(0.65f, 1.0f, 0.25f, 0.02f, 0.30f, 0.5f, 0, 0, 0.0f, 2);
      } else if (preset == 2) {
         sharp_apply_preset(0.80f, 0.8f, 0.55f, 0.015f, 0.35f, 0.35f, 2, 2, 0.0f, 3);
      } else if (preset == 3) {
         sharp_apply_preset(0.30f, 1.0f, 0.20f, 0.02f, 0.25f, 0.6f, 0, 0, 0.55f, 4);
      }
   }

   if (section_header("Detail##sharp")) {
      static const char *modes[] = {"Contrast adaptive", "Unsharp mask", "High pass", "Adaptive soft clip"};
      slot_combo("Mode##sharp", PS_SLOT_SHARP_MODE, modes, 4);
      slot_slider("Amount##sharp", PS_SLOT_SHARP_AMOUNT, 0.0f, 2.0f, "%.2f");
      slot_slider("Radius##sharp", PS_SLOT_SHARP_RADIUS, 0.25f, 3.0f, "%.2f");
      slot_slider("Coarse detail##sharp", PS_SLOT_SHARP_DETAIL_BIAS, 0.0f, 1.0f, "%.2f");
   }

   // Threshold and overshoot separate sharp from crunchy, so they stay in the
   // main panel rather than hiding behind the advanced window.
   if (section_header("Protection##sharp")) {
      slot_slider("Flat threshold##sharp", PS_SLOT_SHARP_THRESHOLD, 0.0f, 0.15f, "%.3f");
      slot_slider("Overshoot##sharp", PS_SLOT_SHARP_OVERSHOOT, 0.0f, 1.0f, "%.2f");
      slot_slider("Highlight protect##sharp", PS_SLOT_SHARP_HIGHLIGHT, 0.0f, 1.0f, "%.2f");
      slot_slider("Shadow protect##sharp", PS_SLOT_SHARP_SHADOW, 0.0f, 1.0f, "%.2f");
   }

   if (section_header("Clarity##sharpmain")) {
      slot_slider("Amount##clarity", PS_SLOT_CLARITY_AMOUNT, 0.0f, 2.0f, "%.2f");
      slot_slider("Radius##clarity", PS_SLOT_CLARITY_RADIUS, 2.0f, 64.0f, "%.1f");
      slot_slider("Midtone bias##clarity", PS_SLOT_CLARITY_MIDTONE, 0.0f, 1.0f, "%.2f");
   }

   if (section_header("Compare##sharp")) {
      sharp_split_row();
   }

   if (!sharp_on) {
      ImGui::EndDisabled();
   }
}

// ---------------------------------------------------------------------------
// Lens flare panel. The diagram and the blade dial are drawn rather than
// assembled from stock widgets for the same reason the colour wheels are: a
// flare is an arrangement in the frame, and a column of sliders cannot show
// where the ghosts will land until after you have dragged them.
// ---------------------------------------------------------------------------
