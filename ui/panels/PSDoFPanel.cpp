#include "PSDoFPanel.h"

#include "PSEngine.h"
#include "PSHooking.h"
#include "PSParamConvert.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSRenderState.h"
#include "imgui.h"
static void dof_reset_defaults(void);

static void dof_apply_preset(float amount, float near_blur, float far_blur, float range,
                             float near_transition, float far_transition,
                             int blades, float curvature, float boost, int focus_mode) {
   dof_reset_defaults();
   ps_engine_set_param(PS_SLOT_DOF_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_DOF_AMOUNT, amount);
   ps_engine_set_param(PS_SLOT_DOF_NEAR_BLUR, near_blur);
   ps_engine_set_param(PS_SLOT_DOF_FAR_BLUR, far_blur);
   ps_engine_set_param(PS_SLOT_DOF_FOCUS_RANGE, range);
   ps_engine_set_param(PS_SLOT_DOF_NEAR_TRANSITION, near_transition);
   ps_engine_set_param(PS_SLOT_DOF_FAR_TRANSITION, far_transition);
   ps_engine_set_param(PS_SLOT_DOF_BLADE_COUNT, (float)blades);
   ps_engine_set_param(PS_SLOT_DOF_BLADE_CURVATURE, curvature);
   ps_engine_set_param(PS_SLOT_DOF_BOKEH_BOOST, boost);
   ps_engine_set_param(PS_SLOT_DOF_FOCUS_MODE, (float)focus_mode);
   ps_engine_set_param(PS_SLOT_DOF_PHYSICAL, 0.0f);
}

static void dof_reset_defaults(void) {
   for (int slot = PS_SLOT_DOF_ENABLED; slot <= PS_SLOT_DOF_FOCUS_POINT_Y; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

// Where autofocus meters from, dragged rather than dialled: two abstract uv
// sliders make placing a spot a guessing game.
static void dof_focus_reticle(void) {
   float scale = ps_param_widgets_scale();
   float width = ImGui::GetContentRegionAvail().x;
   float height = width * 0.5625f;

   ImVec2 top_left = ImGui::GetCursorScreenPos();

   ImGui::InvisibleButton("##dof_reticle", ImVec2(width, height));

   bool dragging = ImGui::IsItemActive();

   if (dragging) {
      ImVec2 mouse = ImGui::GetIO().MousePos;
      float x = (mouse.x - top_left.x) / (width > 0.0f ? width : 1.0f);
      float y = (mouse.y - top_left.y) / (height > 0.0f ? height : 1.0f);

      ps_engine_set_param(PS_SLOT_DOF_FOCUS_POINT_X, x < 0.0f ? 0.0f : (x > 1.0f ? 1.0f : x));
      ps_engine_set_param(PS_SLOT_DOF_FOCUS_POINT_Y, y < 0.0f ? 0.0f : (y > 1.0f ? 1.0f : y));
   }

   ImVec2 bottom_right = ImVec2(top_left.x + width, top_left.y + height);
   ImDrawList *draw = ImGui::GetWindowDrawList();

   draw->AddRectFilled(top_left, bottom_right, ImGui::GetColorU32(ImVec4(0.08f, 0.10f, 0.14f, 1.0f)));
   draw->AddRect(top_left, bottom_right, ImGui::GetColorU32(ImVec4(0.24f, 0.30f, 0.40f, 0.9f)));

   for (int line = 1; line < 3; line++) {
      float fraction = (float)line / 3.0f;
      float x = top_left.x + width * fraction;
      float y = top_left.y + height * fraction;
      ImU32 guide = ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.08f));

      draw->AddLine(ImVec2(x, top_left.y), ImVec2(x, bottom_right.y), guide);
      draw->AddLine(ImVec2(top_left.x, y), ImVec2(bottom_right.x, y), guide);
   }

   float point_x = top_left.x + width * slot_value(PS_SLOT_DOF_FOCUS_POINT_X);
   float point_y = top_left.y + height * slot_value(PS_SLOT_DOF_FOCUS_POINT_Y);
   ImU32 reticle = ImGui::GetColorU32(ImVec4(0.27f, 0.88f, 0.53f, 1.0f));

   draw->AddCircle(ImVec2(point_x, point_y), 9.0f * scale, reticle, 0, 1.6f * scale);
   draw->AddLine(ImVec2(point_x - 14.0f * scale, point_y), ImVec2(point_x - 4.0f * scale, point_y), reticle, 1.4f * scale);
   draw->AddLine(ImVec2(point_x + 4.0f * scale, point_y), ImVec2(point_x + 14.0f * scale, point_y), reticle, 1.4f * scale);
   draw->AddLine(ImVec2(point_x, point_y - 14.0f * scale), ImVec2(point_x, point_y - 4.0f * scale), reticle, 1.4f * scale);
   draw->AddLine(ImVec2(point_x, point_y + 4.0f * scale), ImVec2(point_x, point_y + 14.0f * scale), reticle, 1.4f * scale);

   ImGui::TextDisabled("Drag to place the metering point");
}

static void ps_overlay_window_dof(bool *open) {
   if (!begin_advanced_window("Depth of field advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("dof_advanced")) {
      if (ImGui::BeginTabItem("Quality##dof")) {
         slot_slider_int("Taps per ring##dof", PS_SLOT_DOF_SAMPLES, 3, 32);
         slot_slider_int("Rings##dof", PS_SLOT_DOF_RINGS, 1, 6);
         slot_render_scale_combo("Render scale##dof", PS_SLOT_DOF_RENDER_SCALE);
         slot_slider("Near spill##dof", PS_SLOT_DOF_NEAR_FILL, 0.0f, 4.0f, "%.2f");
         slot_slider("Max blur##dof", PS_SLOT_DOF_MAX_CO_C, 0.005f, 0.10f, "%.3f");

         float rings = slot_value(PS_SLOT_DOF_RINGS);
         float per_ring = slot_value(PS_SLOT_DOF_SAMPLES);

         stat_row_fmt("Taps per pixel", NULL, "%.0f", rings * per_ring);
         ImGui::TextDisabled("Blur radii are fractions of screen height, so a resize keeps the look");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Lens##dof")) {
         slot_checkbox("Physical lens##dof", PS_SLOT_DOF_PHYSICAL);

         bool physical = slot_flag(PS_SLOT_DOF_PHYSICAL);

         if (!physical) {
            ImGui::BeginDisabled();
         }

         slot_slider("Focal length (mm)##dof", PS_SLOT_DOF_FOCAL_LENGTH, 12.0f, 200.0f, "%.0f");
         slot_slider("Aperture (f/)##dof", PS_SLOT_DOF_APERTURE, 0.95f, 22.0f, "%.2f");
         slot_slider("Sensor width (mm)##dof", PS_SLOT_DOF_SENSOR_SIZE, 6.0f, 70.0f, "%.1f");

         if (!physical) {
            ImGui::EndDisabled();
         }

         ImGui::TextDisabled("Physical mode derives blur from the lens; the artistic sliders stop applying");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Autofocus##dof")) {
         slot_slider("Speed##dof", PS_SLOT_DOF_AUTO_SPEED, 0.25f, 16.0f, "%.2f");
         slot_slider("Nearest##dof", PS_SLOT_DOF_FOCUS_MIN, 0.5f, 100.0f, "%.1f");
         slot_slider("Farthest##dof", PS_SLOT_DOF_FOCUS_MAX, 20.0f, 2000.0f, "%.0f");
         slot_slider("Distance bias##dof", PS_SLOT_DOF_AUTO_BIAS, 0.25f, 3.0f, "%.2f");

         ImGui::Spacing();
         dof_focus_reticle();
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##dof")) {
         static const char *debug_views[] = {"Off", "Signed CoC", "Softness", "Far field",
                                             "Near field", "Focus plane", "Split screen"};
         slot_combo("Debug view##dof", PS_SLOT_DOF_DEBUG_VIEW, debug_views, 7);
         ImGui::TextDisabled("Focus plane lights the sharp band, which is the quickest way to place focus");
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_dof_draw(void) {
   static bool advanced_open = false;

   bool dof_on = feature_header_row("Depth of field", PS_SLOT_DOF_ENABLED,
                                    "Depth of field advanced", &advanced_open, dof_reset_defaults);

   ps_overlay_window_dof(&advanced_open);

   if (!dof_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##dof")) {
      static const char *presets[] = {"Subtle", "Cinematic", "Portrait", "Miniature"};
      int preset = preset_row("dof_presets", presets, 4);

      if (preset == 0) {
         dof_apply_preset(0.6f, 0.012f, 0.016f, 16.0f, 20.0f, 90.0f, 7, 0.6f, 1.2f, 1);
      } else if (preset == 1) {
         dof_apply_preset(1.0f, 0.020f, 0.028f, 8.0f, 12.0f, 60.0f, 6, 0.35f, 2.0f, 1);
      } else if (preset == 2) {
         dof_apply_preset(1.35f, 0.030f, 0.038f, 3.0f, 6.0f, 30.0f, 9, 0.85f, 2.6f, 2);
      } else if (preset == 3) {
         dof_apply_preset(2.0f, 0.045f, 0.050f, 2.0f, 4.0f, 12.0f, 5, 0.1f, 3.2f, 1);
      }
   }

   if (section_header("Focus##dof")) {
      static const char *focus_modes[] = {"Manual", "Auto centre", "Auto spot", "Auto wide"};
      slot_combo("Mode##dof", PS_SLOT_DOF_FOCUS_MODE, focus_modes, 4);

      bool manual = slot_value(PS_SLOT_DOF_FOCUS_MODE) < 0.5f;

      if (!manual) {
         ImGui::BeginDisabled();
      }

      slot_slider("Distance##dof", PS_SLOT_DOF_FOCUS_DISTANCE, 1.0f, 500.0f, "%.1f");

      if (!manual) {
         ImGui::EndDisabled();
      }

      slot_slider("Sharp band##dof", PS_SLOT_DOF_FOCUS_RANGE, 0.0f, 80.0f, "%.1f");
      slot_slider("Near falloff##dof", PS_SLOT_DOF_NEAR_TRANSITION, 0.5f, 120.0f, "%.1f");
      slot_slider("Far falloff##dof", PS_SLOT_DOF_FAR_TRANSITION, 0.5f, 400.0f, "%.1f");
   }

   if (section_header("Focus readout##dof")) {
      float live_focus = 0.0f;
      float measured = 0.0f;

      ps_render_dof_state(&live_focus, &measured);

      float band = slot_value(PS_SLOT_DOF_FOCUS_RANGE) * 0.5f;
      bool manual = slot_value(PS_SLOT_DOF_FOCUS_MODE) < 0.5f;

      static const ImVec4 focus_color = ImVec4(0.40f, 0.85f, 0.45f, 1.0f);

      stat_row_fmt("Focused at", &focus_color, "%.1f studs", live_focus);
      stat_row_fmt("Metered", NULL, manual ? "manual" : "%.1f studs", measured);
      stat_row_fmt("Sharp from", NULL, "%.1f studs", live_focus - band > 0.0f ? live_focus - band : 0.0f);
      stat_row_fmt("Sharp to", NULL, "%.1f studs", live_focus + band);

      PSHookingFrameStats dof_stats;
      ps_hooking_frame_stats(&dof_stats);

      float max_coc = slot_value(PS_SLOT_DOF_MAX_CO_C);
      unsigned long scene_height = dof_stats.scene_height;

      stat_row_fmt("Max blur", NULL, "%.0f px", max_coc * (float)(scene_height > 0 ? scene_height : 1080));
   }

   if (section_header("Blur##dof")) {
      slot_slider("Amount##dof", PS_SLOT_DOF_AMOUNT, 0.0f, 3.0f, "%.2f");
      slot_slider("Near blur##dof", PS_SLOT_DOF_NEAR_BLUR, 0.0f, 0.08f, "%.3f");
      slot_slider("Far blur##dof", PS_SLOT_DOF_FAR_BLUR, 0.0f, 0.08f, "%.3f");
   }

   if (section_header("Bokeh##dof")) {
      static const char *blade_counts[] = {"Circular", "5 blades", "6 blades", "7 blades",
                                           "8 blades", "9 blades"};
      int blade_index = ps_param_int(slot_value(PS_SLOT_DOF_BLADE_COUNT) + 0.5f);

      blade_index = blade_index < 5 ? 0 : blade_index - 4;

      ImGui::PushID("dof_blades");
      if (ImGui::Combo("##v", &blade_index, blade_counts, 6)) {
         ps_engine_set_param(PS_SLOT_DOF_BLADE_COUNT, blade_index == 0 ? 0.0f : (float)(blade_index + 4));
      }
      ImGui::PopID();
      slot_label_right("Aperture shape##dof");

      slot_slider("Blade rotation##dof", PS_SLOT_DOF_BLADE_ROTATION, 0.0f, 90.0f, "%.0f");
      slot_slider("Blade curvature##dof", PS_SLOT_DOF_BLADE_CURVATURE, 0.0f, 1.0f, "%.2f");
      slot_slider("Anamorphic##dof", PS_SLOT_DOF_ANAMORPHIC, 0.35f, 2.0f, "%.2f");
      slot_slider("Cat eye##dof", PS_SLOT_DOF_CAT_EYE, 0.0f, 1.0f, "%.2f");
      slot_slider("Highlight boost##dof", PS_SLOT_DOF_BOKEH_BOOST, 0.0f, 8.0f, "%.2f");
      slot_slider("Highlight threshold##dof", PS_SLOT_DOF_BOKEH_THRESHOLD, 0.0f, 1.0f, "%.2f");
      slot_slider("Color fringe##dof", PS_SLOT_DOF_FRINGE, 0.0f, 1.0f, "%.2f");
   }

   if (!dof_on) {
      ImGui::EndDisabled();
   }
}
