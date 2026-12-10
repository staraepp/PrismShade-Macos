#include "PSDebandPanel.h"

#include "PSHooking.h"
#include "PSRenderState.h"
#include <math.h>

#include "PSEngine.h"
#include "PSParamConvert.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
static void deband_reset_defaults(void);

static void deband_apply_preset(float strength, float threshold_y, float threshold_c,
                                float range, int iterations, int sample_mode,
                                int dither_mode, float dither_amount, float sky_boost,
                                int preset) {
   deband_reset_defaults();
   ps_engine_set_param(PS_SLOT_DEBAND_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_DEBAND_STRENGTH, strength);
   ps_engine_set_param(PS_SLOT_DEBAND_THRESHOLD_Y, threshold_y);
   ps_engine_set_param(PS_SLOT_DEBAND_THRESHOLD_C, threshold_c);
   ps_engine_set_param(PS_SLOT_DEBAND_RANGE, range);
   ps_engine_set_param(PS_SLOT_DEBAND_ITERATIONS, (float)iterations);
   ps_engine_set_param(PS_SLOT_DEBAND_SAMPLE_MODE, (float)sample_mode);
   ps_engine_set_param(PS_SLOT_DEBAND_DITHER_MODE, (float)dither_mode);
   ps_engine_set_param(PS_SLOT_DEBAND_DITHER_AMOUNT, dither_amount);
   ps_engine_set_param(PS_SLOT_DEBAND_SKY_BOOST, sky_boost);
   ps_engine_set_param(PS_SLOT_DEBAND_PRESET, (float)preset);
}

static void deband_reset_defaults(void) {
   for (int slot = PS_SLOT_DEBAND_ENABLED; slot <= PS_SLOT_DEBAND_PRESET; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static int deband_taps_per_pixel(void) {
   int mode = ps_param_int(slot_value(PS_SLOT_DEBAND_SAMPLE_MODE) + 0.5f);
   int iterations = ps_param_int(slot_value(PS_SLOT_DEBAND_ITERATIONS) + 0.5f);
   int per_iteration = mode >= 2 ? 8 : (mode >= 1 ? 4 : 2);

   // PSDeband.metal runs one to four iterations whatever the slot holds.
   int iterations_run = iterations < 1 ? 1 : (iterations > 4 ? 4 : iterations);
   int taps = per_iteration * iterations_run;

   if (slot_value(PS_SLOT_DEBAND_PREFILTER) > 0.0f) {
      taps += 4;
   }

   return taps;
}

// Banding is invisible until it is amplified, so the finder view gets a control
// of its own rather than hiding in the debug combo. It works at strength 0,
// which makes it the before image as well as the diagnostic.
static void deband_finder_row(void) {
   bool finder_on = ps_param_int(slot_value(PS_SLOT_DEBAND_DEBUG_VIEW) + 0.5f) == 1;

   if (ps_md_checkbox("Show banding", &finder_on)) {
      ps_engine_set_param(PS_SLOT_DEBAND_DEBUG_VIEW, finder_on ? 1.0f : 0.0f);
   }

   ImGui::TextDisabled("Amplifies local contrast so contours become visible. Works with Strength at 0");
}

static void deband_split_row(void) {
   bool split_on = ps_param_int(slot_value(PS_SLOT_DEBAND_DEBUG_VIEW) + 0.5f) == 4;

   if (ps_md_checkbox("Split preview", &split_on)) {
      ps_engine_set_param(PS_SLOT_DEBAND_DEBUG_VIEW, split_on ? 4.0f : 0.0f);
   }

   if (!split_on) {
      ImGui::BeginDisabled();
   }

   slot_slider("Split position##deband", PS_SLOT_DEBAND_SPLIT_POS, 0.0f, 1.0f, "%.2f");

   if (!split_on) {
      ImGui::EndDisabled();
   }

   ImGui::TextDisabled("Left of the seam is debanded, right is the untouched image");
}

static void ps_overlay_window_deband(bool *open) {
   if (!begin_advanced_window("Deband advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("deband_advanced")) {
      if (ImGui::BeginTabItem("Sampling##deband")) {
         static const char *patterns[] = {"Line (2 taps)", "Square (4 taps)", "Mixed (8 taps)"};
         slot_combo("Pattern##deband", PS_SLOT_DEBAND_SAMPLE_MODE, patterns, 3);
         ImGui::TextDisabled("Taps per iteration. The ring is rotated per pixel, so a horizon");
         ImGui::TextDisabled("parallel band cannot read as flat the way an axis aligned pattern does");

         slot_slider("Grain tolerance##deband", PS_SLOT_DEBAND_PREFILTER, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Film grain runs before this pass and looks like detail to the flat test.");
         ImGui::TextDisabled("Raising this low passes the test signal, at four extra taps per pixel");

         slot_slider("Detail guard##debandadv", PS_SLOT_DEBAND_GRADIENT_GUARD, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Widens the soft knee on the flat test so the mask does not pop between");
         ImGui::TextDisabled("neighbouring pixels as the camera moves");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Masking##deband")) {
         bool depth_ready = slot_value(PS_SLOT_DEPTH_VALID) > 0.5f;

         if (!depth_ready) {
            ImGui::TextDisabled("Depth is unavailable here, so the sky and distance controls apply once you are in a game");
            ImGui::BeginDisabled();
         }

         slot_slider("Sky boost##deband", PS_SLOT_DEBAND_SKY_BOOST, 0.0f, 2.0f, "%.2f");
         ImGui::TextDisabled("Widens the detection thresholds in sky, which is where banding lives");
         ImGui::TextDisabled("and where there is no fine detail to lose by looking harder");
         slot_slider("Distance fade##deband", PS_SLOT_DEBAND_DEPTH_FADE, 0.0f, 1.0f, "%.2f");

         if (!depth_ready) {
            ImGui::EndDisabled();
         }

         slot_slider("Shadow boost##deband", PS_SLOT_DEBAND_SHADOW_BOOST, 0.0f, 2.0f, "%.2f");
         ImGui::TextDisabled("Same widening in the low range, where a stretched gradient has the");
         ImGui::TextDisabled("fewest codes left to work with");
         slot_slider("Highlight protect##deband", PS_SLOT_DEBAND_HIGHLIGHT_PROTECT, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("This one pulls strength back rather than narrowing detection");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##deband")) {
         static const char *debug_views[] = {"Off", "Banding finder", "Flat mask",
                                             "Applied delta", "Split screen", "Test ramp"};
         slot_combo("Debug view##deband", PS_SLOT_DEBAND_DEBUG_VIEW, debug_views, 6);
         slot_slider("Split position##debanddbg", PS_SLOT_DEBAND_SPLIT_POS, 0.0f, 1.0f, "%.2f");

         ImGui::Separator();
         ImGui::TextDisabled("Test ramp replaces the scene with a gradient quantised onto every");
         ImGui::TextDisabled("fourth code and debands that instead, which is the one reading that");
         ImGui::TextDisabled("does not depend on the scene being redrawn this frame");
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_deband_draw(void) {
   static bool advanced_open = false;

   bool deband_on = feature_header_row("Deband", PS_SLOT_DEBAND_ENABLED,
                                       "Deband advanced", &advanced_open, deband_reset_defaults);

   ps_overlay_window_deband(&advanced_open);

   if (!deband_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##deband")) {
      static const char *presets[] = {"Light", "Sky", "Strong", "Grain veil"};
      int preset = preset_row("deband_presets", presets, 4);

      if (preset == 0) {
         deband_apply_preset(0.60f, 2.5f, 2.0f, 16.0f, 1, 0, 3, 1.0f, 0.4f, 1);
      } else if (preset == 1) {
         deband_apply_preset(0.90f, 4.5f, 4.0f, 40.0f, 2, 2, 3, 1.0f, 1.2f, 2);
      } else if (preset == 2) {
         deband_apply_preset(1.00f, 6.0f, 5.0f, 48.0f, 3, 2, 3, 1.2f, 1.0f, 3);
      } else if (preset == 3) {
         deband_apply_preset(0.50f, 3.0f, 2.5f, 20.0f, 1, 1, 2, 1.8f, 0.6f, 4);
      }

      int active_preset = ps_param_int(slot_value(PS_SLOT_DEBAND_PRESET) + 0.5f);

      if (active_preset >= 1 && active_preset <= 4) {
         ImGui::TextDisabled("Active: %s", presets[active_preset - 1]);
      } else {
         ImGui::TextDisabled("Active: custom");
      }
   }

   if (section_header("Detection##deband")) {
      slot_slider("Luma threshold##deband", PS_SLOT_DEBAND_THRESHOLD_Y, 0.5f, 16.0f, "%.1f steps");
      slot_slider("Chroma threshold##deband", PS_SLOT_DEBAND_THRESHOLD_C, 0.5f, 16.0f, "%.1f steps");
      ImGui::TextDisabled("Steps of the 10 bit target. Raise until contours disappear, lower if");
      ImGui::TextDisabled("fine gradients start losing their shape");

      slot_slider("Range##deband", PS_SLOT_DEBAND_RANGE, 4.0f, 64.0f, "%.0f px");
      slot_slider_int("Iterations##deband", PS_SLOT_DEBAND_ITERATIONS, 1, 4);
   }

   if (section_header("Strength##deband")) {
      slot_slider("Strength##deband", PS_SLOT_DEBAND_STRENGTH, 0.0f, 1.0f, "%.2f");
      slot_slider("Max change##deband", PS_SLOT_DEBAND_MAX_DELTA, 1.0f, 32.0f, "%.0f steps");
      slot_slider("Detail guard##deband", PS_SLOT_DEBAND_GRADIENT_GUARD, 0.0f, 1.0f, "%.2f");
   }

   if (section_header("Noise##deband")) {
      static const char *dither_modes[] = {"Off", "Ordered", "White", "Scattered"};
      slot_combo("Dither##deband", PS_SLOT_DEBAND_DITHER_MODE, dither_modes, 4);
      slot_slider("Dither amount##deband", PS_SLOT_DEBAND_DITHER_AMOUNT, 0.0f, 3.0f, "%.2f steps");
      slot_checkbox("Animate noise##deband", PS_SLOT_DEBAND_ANIMATE);

      bool dither_off = slot_value(PS_SLOT_DEBAND_DITHER_MODE) < 0.5f;

      if (dither_off) {
         static const ImVec4 warning_color = ImVec4(0.90f, 0.68f, 0.30f, 1.0f);

         ImGui::TextColored(warning_color, "Diagnostic only");
         ImGui::TextDisabled("The target is 10 bit, so a reconstructed value quantises straight back");
         ImGui::TextDisabled("onto the code it came from. Without dither the contour returns");
      }

      float grain_amount = slot_value(PS_PARAM_SLOT(grain));

      if (grain_amount > 0.02f) {
         static const ImVec4 grain_color = ImVec4(0.90f, 0.68f, 0.30f, 1.0f);

         ImGui::TextColored(grain_color, "Film grain is masking detection");
         ImGui::TextDisabled("Grain is added in the composite two stages before this pass, and at");
         ImGui::TextDisabled("%.2f it is worth roughly %.0f codes - above the %.1f step luma threshold.",
                             grain_amount, grain_amount * 82.0f, slot_value(PS_SLOT_DEBAND_THRESHOLD_Y));
         ImGui::TextDisabled("Raise Grain tolerance, or lower grain, or let the grain do this job");
      }

      if (slot_value(PS_SLOT_CG_DITHER) > 0.5f && slot_value(PS_SLOT_CG_ENABLED) > 0.5f) {
         ImGui::TextDisabled("Output dither in the Colour tab is doing this job a stage earlier and");
         ImGui::TextDisabled("is redundant while this is on");
      }
   }

   if (section_header("Readout##deband")) {
      PSHookingFrameStats deband_stats;
      ps_hooking_frame_stats(&deband_stats);

      float ramp_max_run = 0.0f;
      float ramp_distinct = 0.0f;
      float ramp_line_error = 0.0f;

      ps_render_deband_state(&ramp_max_run, &ramp_distinct, &ramp_line_error);

      static const ImVec4 measured_color = ImVec4(0.40f, 0.85f, 0.45f, 1.0f);

      stat_row_fmt("Target", NULL, "%lux%lu", deband_stats.scene_width, deband_stats.scene_height);
      stat_row_fmt("Taps per pixel", NULL, "%d", deband_taps_per_pixel());

      float band_height = slot_value(PS_SLOT_DEBAND_RANGE)
         * (float)(deband_stats.scene_height > 0 ? deband_stats.scene_height : 1080) / 1080.0f;

      stat_row_fmt("Reach", NULL, "%.0f px", band_height);

      bool ramp_active = ps_param_int(slot_value(PS_SLOT_DEBAND_DEBUG_VIEW) + 0.5f) == 5;

      if (ramp_distinct > 0.0f) {
         const ImVec4 *reading_color = ramp_active ? &measured_color : NULL;

         stat_row_fmt("Ramp step error", reading_color, "%.2f steps", ramp_line_error);
         stat_row_fmt("Ramp mean run", reading_color, "%.2f px", 256.0f / ramp_distinct);
         stat_row_fmt("Ramp longest run", reading_color, "%.0f px", ramp_max_run);
      }

      // The reach has to bridge a band or the taps all land on the same plateau
      // and the reconstruction has nothing to average, which reads as a working
      // feature doing nothing.
      if (ramp_active) {
         float band_width = (float)(deband_stats.scene_width > 0 ? deband_stats.scene_width : 1920) / 64.0f;

         if (band_height < band_width) {
            static const ImVec4 warning_color = ImVec4(0.90f, 0.68f, 0.30f, 1.0f);

            ImGui::TextColored(warning_color, "Reach %.0f px is under the %.0f px test band", band_height, band_width);
            ImGui::TextDisabled("Raise Range until the reach clears a band, or the taps cannot bridge one");
         }
      }

      if (ramp_active) {
         ImGui::TextDisabled("Step error is the one that measures reconstruction: the row is averaged");
         ImGui::TextDisabled("in blocks first, which cancels the dither and leaves the staircase.");
         ImGui::TextDisabled("Above about one step the gradient is still banded, near zero it is not");
      } else {
         ImGui::TextDisabled("Switch the debug view to Test ramp for a live measurement against a");
         ImGui::TextDisabled("synthetic banded gradient, which reads the same whether or not the");
         ImGui::TextDisabled("scene is being redrawn this frame");
      }
   }

   if (section_header("Compare##deband")) {
      deband_finder_row();
      ImGui::Separator();
      deband_split_row();
   }

   if (!deband_on) {
      ImGui::EndDisabled();
   }
}
