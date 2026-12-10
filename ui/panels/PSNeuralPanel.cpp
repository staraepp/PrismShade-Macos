#include "PSNeuralPanel.h"

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "imgui.h"

static void neural_reset_defaults(void) {
   for (int slot = PS_SLOT_NEURAL_ENABLED; slot <= PS_SLOT_NEURAL_RESERVED3; slot += 1) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static void neural_draw_advanced(bool *open) {
   if (!begin_advanced_window("Neural lighting advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("neural_advanced")) {
      if (ImGui::BeginTabItem("Quality")) {
         bool adaptive = ps_engine_get_param(PS_SLOT_NEURAL_ADAPTIVE) >= 0.5f;
         ImGui::BeginDisabled(adaptive);
         slot_slider("Render scale", PS_SLOT_NEURAL_RENDER_SCALE, 0.25f, 1.0f, "%.2f");
         slot_slider_int("Stationary frequency", PS_SLOT_NEURAL_FREQUENCY, 1, 3);
         ImGui::EndDisabled();
         ImGui::TextWrapped("Adaptive quality chooses render scale and stationary cadence from grade "
                            "GPU time. Manual scale and cadence apply only when it is off.");
         slot_slider("History weight", PS_SLOT_NEURAL_HISTORY_WEIGHT, 0.0f, 0.95f, "%.2f");
         slot_slider("Maximum correction", PS_SLOT_NEURAL_MAX_CORRECTION, 0.0f, 1.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Estimated inputs")) {
         slot_slider("Roughness", PS_SLOT_NEURAL_ROUGHNESS, 0.08f, 0.6f, "%.2f");
         slot_slider("Metallic", PS_SLOT_NEURAL_METALLIC, 0.0f, 0.9f, "%.2f");
         ImGui::TextWrapped("These material assumptions apply to every pixel; Roblox does not expose "
                            "the model's true per-pixel roughness, metallic or shadow map. World "
                            "position and the training scene's fixed light are reconstructed without "
                            "user adjustment. Occlusion visibility is used when Occlusion is on; "
                            "otherwise the model assumes full visibility.");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug")) {
         static const char *views[] = {"Off", "Correction", "Before / neural split", "Accepted pixels"};
         slot_combo("Debug view", PS_SLOT_NEURAL_DEBUG_VIEW, views, 4);
         ImGui::TextWrapped("Correction: gray is no change, darker darkens and brighter brightens. "
                            "Before / neural split: left is neural off, right is neural on; other effects "
                            "stay on. Accepted pixels: white means the network ran, not that the result "
                            "is correct. Black means sky or skipped. All black can also mean no measured "
                            "camera, unusable depth or an unavailable model.");
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_neural_draw(void) {
   static bool advanced_open = false;
   bool enabled = feature_header_row("Neural lighting", PS_SLOT_NEURAL_ENABLED,
                                     "Neural lighting advanced", &advanced_open,
                                     neural_reset_defaults);
   neural_draw_advanced(&advanced_open);

   if (!enabled) {
      ImGui::BeginDisabled();
   }

   ImGui::TextWrapped("Experimental: trained on one fixed procedural scene, not a general Roblox "
                      "relighter. It rebuilds world position, normals and camera direction from depth, "
                      "estimates albedo and N dot L from scene color, and uses Occlusion visibility when "
                      "available. Roblox does not expose true roughness, metallic or shadow maps, so "
                      "those inputs are assumed. Join a place with a measured camera and usable depth; "
                      "Home and sky remain unchanged.");

   if (section_header("Strength")) {
      slot_slider("Strength", PS_SLOT_NEURAL_STRENGTH, 0.0f, 2.0f, "%.2f");
      bool adaptive = ps_engine_get_param(PS_SLOT_NEURAL_ADAPTIVE) >= 0.5f;
      ImGui::BeginDisabled(adaptive);
      slot_slider("Render scale", PS_SLOT_NEURAL_RENDER_SCALE, 0.25f, 1.0f, "%.2f");
      ImGui::EndDisabled();
   }

   if (section_header("Temporal and adaptive")) {
      slot_checkbox("Adaptive quality", PS_SLOT_NEURAL_ADAPTIVE);
      slot_checkbox("Temporal stabilization", PS_SLOT_NEURAL_TEMPORAL);
      slot_checkbox("Strict trained range", PS_SLOT_NEURAL_STRICT_RANGE);
      ImGui::TextWrapped("Strict range skips pixels outside the model's trained numeric ranges. It "
                         "cannot detect unsupported materials or places.");
   }

   if (section_header("Debug")) {
      static const char *views[] = {"Off", "Correction", "Before / neural split", "Accepted pixels"};
      slot_combo("Debug view", PS_SLOT_NEURAL_DEBUG_VIEW, views, 4);
      ImGui::TextWrapped("Correction is centered on gray. The split compares neural off on the left "
                         "with neural on on the right. Accepted pixels is coverage, not confidence; "
                         "all black can also mean no camera, depth or model.");
   }

   if (!enabled) {
      ImGui::EndDisabled();
   }
}
