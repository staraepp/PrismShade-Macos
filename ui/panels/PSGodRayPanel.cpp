#include "PSGodRayPanel.h"

#include "PSRenderState.h"
#include <math.h>

#include "PSEngine.h"
#include "PSParamConvert.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"
static void godray_set_tint(float r, float g, float b) {
   ps_engine_set_param(PS_SLOT_GODRAY_TINT_R, r);
   ps_engine_set_param(PS_SLOT_GODRAY_TINT_G, g);
   ps_engine_set_param(PS_SLOT_GODRAY_TINT_B, b);
}

static void godray_reset_defaults(void) {
   static const int slots[] = {
      PS_SLOT_GODRAY_INTENSITY, PS_SLOT_GODRAY_THRESHOLD, PS_SLOT_GODRAY_DENSITY,
      PS_SLOT_GODRAY_DECAY, PS_SLOT_GODRAY_WEIGHT, PS_SLOT_GODRAY_EXPOSURE,
      PS_SLOT_GODRAY_SAMPLES, PS_SLOT_GODRAY_LENGTH, PS_SLOT_GODRAY_RENDER_SCALE,
      PS_SLOT_GODRAY_QUALITY, PS_SLOT_GODRAY_MIP_BIAS, PS_SLOT_GODRAY_DEBUG_VIEW,
      PS_SLOT_GODRAY_SOURCE_MODE, PS_SLOT_GODRAY_ANCHOR_X, PS_SLOT_GODRAY_ANCHOR_Y,
      PS_SLOT_GODRAY_TRACK_SPEED, PS_SLOT_GODRAY_TINT_R, PS_SLOT_GODRAY_TINT_G,
      PS_SLOT_GODRAY_TINT_B, PS_SLOT_GODRAY_SATURATION, PS_SLOT_GODRAY_BLEND_MODE,
      PS_SLOT_GODRAY_DISPERSION, PS_SLOT_GODRAY_EDGE_FADE, PS_SLOT_GODRAY_SKY_ONLY,
      PS_SLOT_GODRAY_TEMPORAL, PS_SLOT_GODRAY_HISTORY, PS_SLOT_GODRAY_JITTER,
      PS_SLOT_GODRAY_DENOISE, PS_SLOT_GODRAY_DEPTH_CLAMP, PS_SLOT_GODRAY_DOF_FADE,
      PS_SLOT_GODRAY_MASK_SOFTNESS, PS_SLOT_GODRAY_DISC_BOOST, PS_SLOT_GODRAY_ANAMORPHIC,
      PS_SLOT_GODRAY_SHIMMER_GUARD, PS_SLOT_GODRAY_MIN_CONFIDENCE, PS_SLOT_GODRAY_FALLOFF,
      PS_SLOT_GODRAY_PRESET, PS_SLOT_GODRAY_SPLIT_POS, PS_SLOT_GODRAY_DUST_AMOUNT,
      PS_SLOT_GODRAY_DUST_SCALE,
   };

   for (int index = 0; index < (int)(sizeof(slots) / sizeof(slots[0])); index++) {
      ps_engine_set_param(slots[index], ps_params_default_slot(slots[index]));
   }
}

static void godray_apply_preset(int preset, float intensity, float density, float decay,
                                float weight, float threshold, float length, float exposure,
                                float dust, float dispersion, float r, float g, float b) {
   ps_engine_set_param(PS_SLOT_GODRAY_INTENSITY, intensity);
   ps_engine_set_param(PS_SLOT_GODRAY_DENSITY, density);
   ps_engine_set_param(PS_SLOT_GODRAY_DECAY, decay);
   ps_engine_set_param(PS_SLOT_GODRAY_WEIGHT, weight);
   ps_engine_set_param(PS_SLOT_GODRAY_THRESHOLD, threshold);
   ps_engine_set_param(PS_SLOT_GODRAY_LENGTH, length);
   ps_engine_set_param(PS_SLOT_GODRAY_EXPOSURE, exposure);
   ps_engine_set_param(PS_SLOT_GODRAY_DUST_AMOUNT, dust);
   ps_engine_set_param(PS_SLOT_GODRAY_DISPERSION, dispersion);
   godray_set_tint(r, g, b);
   ps_engine_set_param(PS_SLOT_GODRAY_PRESET, (float)preset);
}

// Drag to place the source, read to see where the meter thinks it is. Green is
// the live measurement, amber the manual anchor, and the ring around green is
// the confidence: when it collapses the shafts fade, which is the difference
// between a feature that failed and a feature that is telling you the sun is
// behind a wall.
static void godray_sun_reticle(void) {
   float scale = ps_param_widgets_scale();
   float width = ImGui::GetContentRegionAvail().x;
   float height = width * 0.5625f;

   ImVec2 top_left = ImGui::GetCursorScreenPos();

   ImGui::InvisibleButton("##godray_reticle", ImVec2(width, height));

   int source_mode = ps_param_int(slot_value(PS_SLOT_GODRAY_SOURCE_MODE) + 0.5f);

   if (ImGui::IsItemActive()) {
      ImVec2 mouse = ImGui::GetIO().MousePos;
      float x = (mouse.x - top_left.x) / (width > 0.0f ? width : 1.0f);
      float y = (mouse.y - top_left.y) / (height > 0.0f ? height : 1.0f);

      x = x < 0.0f ? 0.0f : (x > 1.0f ? 1.0f : x);
      y = y < 0.0f ? 0.0f : (y > 1.0f ? 1.0f : y);

      // Dragging in Auto is a request to author a position, not a no-op, so it
      // moves the mode with it rather than silently discarding the gesture.
      if (source_mode == 0) {
         ps_engine_set_param(PS_SLOT_GODRAY_SOURCE_MODE, 1.0f);
      }

      ps_engine_set_param(PS_SLOT_GODRAY_ANCHOR_X, x);
      ps_engine_set_param(PS_SLOT_GODRAY_ANCHOR_Y, y);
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

   float sun_x = 0.5f;
   float sun_y = 0.5f;
   float confidence = 0.0f;
   float measured_x = 0.5f;
   float measured_y = 0.5f;

   ps_render_godray_state(&sun_x, &sun_y, &confidence, &measured_x, &measured_y);

   ImVec2 live = ImVec2(top_left.x + width * sun_x, top_left.y + height * sun_y);
   ImVec2 anchor = ImVec2(top_left.x + width * slot_value(PS_SLOT_GODRAY_ANCHOR_X),
                          top_left.y + height * slot_value(PS_SLOT_GODRAY_ANCHOR_Y));

   ImU32 measured_color = ImGui::GetColorU32(ImVec4(0.27f, 0.88f, 0.53f, 1.0f));
   ImU32 anchor_color = ImGui::GetColorU32(ImVec4(0.95f, 0.72f, 0.28f, 1.0f));

   // Shafts drawn from the live position, so the diagram shows the geometry the
   // march will actually walk rather than a generic sun icon.
   for (int spoke = 0; spoke < 12; spoke++) {
      float angle = (float)spoke * 0.5235988f;
      float reach = 40.0f * scale;
      ImVec2 tip = ImVec2(live.x + cosf(angle) * reach, live.y + sinf(angle) * reach);

      draw->AddLine(live, tip, ImGui::GetColorU32(ImVec4(0.27f, 0.88f, 0.53f, 0.18f + 0.5f * confidence)),
                    1.2f * scale);
   }

   draw->AddCircle(live, 7.0f * scale, measured_color, 0, 1.6f * scale);
   draw->AddCircle(live, (9.0f + 14.0f * confidence) * scale,
                   ImGui::GetColorU32(ImVec4(0.27f, 0.88f, 0.53f, 0.45f)), 0, 1.2f * scale);

   if (source_mode != 0) {
      draw->AddLine(ImVec2(anchor.x - 9.0f * scale, anchor.y), ImVec2(anchor.x + 9.0f * scale, anchor.y),
                    anchor_color, 1.4f * scale);
      draw->AddLine(ImVec2(anchor.x, anchor.y - 9.0f * scale), ImVec2(anchor.x, anchor.y + 9.0f * scale),
                    anchor_color, 1.4f * scale);
   }

   ImGui::TextDisabled("Green: measured source   Amber: manual anchor   Drag to place");
}

static void godray_confidence_row(void) {
   float confidence = 0.0f;
   float sun_x = 0.5f;
   float sun_y = 0.5f;
   float measured_x = 0.5f;
   float measured_y = 0.5f;

   ps_render_godray_state(&sun_x, &sun_y, &confidence, &measured_x, &measured_y);

   ImVec4 bar_color = confidence > slot_value(PS_SLOT_GODRAY_MIN_CONFIDENCE)
      ? ImVec4(0.30f, 0.72f, 0.42f, 1.0f) : ImVec4(0.72f, 0.34f, 0.28f, 1.0f);

   ImGui::PushStyleColor(ImGuiCol_PlotHistogram, bar_color);
   ImGui::ProgressBar(confidence, ImVec2(-1.0f, 0.0f));
   ImGui::PopStyleColor();

   ImGui::TextDisabled("Source confidence %.2f   at %.3f, %.3f", confidence, sun_x, sun_y);

   if (confidence <= slot_value(PS_SLOT_GODRAY_MIN_CONFIDENCE)) {
      ImGui::TextDisabled("Nothing bright enough is visible in the sky - the shafts are held off");
      ImGui::TextDisabled("rather than pointed at a guess. Lower Threshold or place the source");
   }

   if (ps_md_button("Lock to current")) {
      ps_engine_set_param(PS_SLOT_GODRAY_ANCHOR_X, sun_x);
      ps_engine_set_param(PS_SLOT_GODRAY_ANCHOR_Y, sun_y);
      ps_engine_set_param(PS_SLOT_GODRAY_SOURCE_MODE, 1.0f);
   }

   ImGui::SameLine();

   if (ps_md_button("Back to auto")) {
      ps_engine_set_param(PS_SLOT_GODRAY_SOURCE_MODE, 0.0f);
   }

   ImGui::SameLine();

   if (ps_md_button("Recentre anchor")) {
      ps_engine_set_param(PS_SLOT_GODRAY_ANCHOR_X, 0.5f);
      ps_engine_set_param(PS_SLOT_GODRAY_ANCHOR_Y, 0.28f);
   }
}

static void godray_split_row(void) {
   bool split_on = slot_value(PS_SLOT_GODRAY_DEBUG_VIEW) > 4.5f;

   if (ps_md_checkbox("Split preview##godray", &split_on)) {
      ps_engine_set_param(PS_SLOT_GODRAY_DEBUG_VIEW, split_on ? 5.0f : 0.0f);
   }

   if (split_on) {
      slot_slider("Split position##godray", PS_SLOT_GODRAY_SPLIT_POS, 0.0f, 1.0f, "%.2f");
   }
}

static void ps_overlay_window_godray(bool *open) {
   if (!begin_advanced_window("God rays advanced", open)) {
      return;
   }

   if (section_header("Shape##godray_adv")) {
      slot_slider("Density##godray", PS_SLOT_GODRAY_DENSITY, 0.1f, 1.5f, "%.2f");
      slot_slider("Decay##godray", PS_SLOT_GODRAY_DECAY, 0.80f, 1.0f, "%.3f");
      slot_slider("Decay influence##godray", PS_SLOT_GODRAY_WEIGHT, 0.0f, 1.0f, "%.2f");
      slot_slider("Length##godray", PS_SLOT_GODRAY_LENGTH, 0.1f, 1.0f, "%.2f");
      slot_slider("Falloff##godray", PS_SLOT_GODRAY_FALLOFF, 0.0f, 4.0f, "%.2f");
      slot_slider("Edge fade##godray", PS_SLOT_GODRAY_EDGE_FADE, 0.0f, 0.6f, "%.2f");
      ImGui::TextDisabled("Decay shapes how far a shaft carries; Length is how much of the");
      ImGui::TextDisabled("distance to the source the march actually walks. Decay influence is");
      ImGui::TextDisabled("how much of that shaping survives: 0 is flat and far, 1 is tight");
   }

   if (section_header("Quality##godray_adv")) {
      slot_render_scale_combo("Render scale##godray", PS_SLOT_GODRAY_RENDER_SCALE);
      slot_slider_int("Samples##godray", PS_SLOT_GODRAY_SAMPLES, 4, 96);

      static const char *quality_modes[] = {"Single pass", "Two pass"};
      slot_combo("March##godray", PS_SLOT_GODRAY_QUALITY, quality_modes, 2);

      slot_slider("Mip bias##godray", PS_SLOT_GODRAY_MIP_BIAS, 0.0f, 1.0f, "%.2f");

      bool two_pass = slot_value(PS_SLOT_GODRAY_QUALITY) > 0.5f;
      int samples = ps_param_int(slot_value(PS_SLOT_GODRAY_SAMPLES) + 0.5f);

      ImGui::TextDisabled("Effective sample positions: %d for %d fetches",
                          two_pass ? samples * samples : samples,
                          two_pass ? samples * 2 : samples);
      ImGui::TextDisabled("Two passes compose: the fine pass averages one coarse step, the");
      ImGui::TextDisabled("coarse pass strides those windows across the whole travel");
   }

   if (section_header("Stability##godray_adv")) {
      slot_checkbox("Temporal smoothing##godray", PS_SLOT_GODRAY_TEMPORAL);
      slot_slider("History##godray", PS_SLOT_GODRAY_HISTORY, 0.0f, 0.97f, "%.2f");
      slot_slider("Reject on change##godray", PS_SLOT_GODRAY_DENOISE, 0.05f, 4.0f, "%.2f");
      slot_slider("Jitter##godray", PS_SLOT_GODRAY_JITTER, 0.0f, 1.0f, "%.2f");
      slot_slider("Shimmer guard##godray", PS_SLOT_GODRAY_SHIMMER_GUARD, 0.0f, 1.0f, "%.2f");

      if (slot_value(PS_SLOT_GODRAY_JITTER) > 0.5f && slot_value(PS_SLOT_GODRAY_TEMPORAL) < 0.5f) {
         static const ImVec4 warning_color = ImVec4(0.90f, 0.68f, 0.30f, 1.0f);

         ImGui::TextColored(warning_color, "Jitter without history is shimmer");
         ImGui::TextDisabled("The dither that hides march banding needs an accumulator to resolve");
         ImGui::TextDisabled("into. Turn temporal smoothing on, or drop jitter toward 0");
      }
   }

   if (section_header("Masking##godray_adv")) {
      slot_checkbox("Sky only##godray", PS_SLOT_GODRAY_SKY_ONLY);
      slot_slider("Mask softness##godray", PS_SLOT_GODRAY_MASK_SOFTNESS, 0.0f, 1.0f, "%.2f");
      slot_slider("Distant emitters##godray", PS_SLOT_GODRAY_DEPTH_CLAMP, 0.0f, 1.0f, "%.2f");
      slot_slider("Defocus fade##godray", PS_SLOT_GODRAY_DOF_FADE, 0.0f, 1.0f, "%.2f");
      slot_slider("Min confidence##godray", PS_SLOT_GODRAY_MIN_CONFIDENCE, 0.0f, 0.5f, "%.2f");
      ImGui::TextDisabled("Sky only keys the emitter on reversed-Z depth reading exactly 0, which");
      ImGui::TextDisabled("is where Roblox paints the sun. Off lets any bright pixel emit");
   }

   if (section_header("Diagnostics##godray_adv")) {
      static const char *debug_views[] = {"Off", "Rays only", "Emitter mask",
                                          "Source position", "Confidence", "Split"};
      slot_combo("Debug view##godray", PS_SLOT_GODRAY_DEBUG_VIEW, debug_views, 6);
      godray_split_row();
      ImGui::TextDisabled("Sharpening and deband stand down while a debug view is up, so the");
      ImGui::TextDisabled("diagnostic image is the one this pass produced");
   }

   ImGui::End();
}

void ps_panel_godray_draw(void) {
   static bool advanced_open = false;

   bool godray_on = feature_header_row("God rays", PS_SLOT_GODRAYS_ENABLED,
                                       "God rays advanced", &advanced_open, godray_reset_defaults);

   ps_overlay_window_godray(&advanced_open);

   if (!godray_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##godray")) {
      static const char *presets[] = {"Subtle", "Cinematic", "Shafts", "Dramatic"};
      int preset = preset_row("godray_presets", presets, 4);

      if (preset == 0) {
         godray_apply_preset(1, 0.55f, 0.70f, 0.975f, 0.45f, 0.75f, 0.85f, 0.0f,
                             0.0f, 0.0f, 1.0f, 0.92f, 0.80f);
      } else if (preset == 1) {
         godray_apply_preset(2, 1.00f, 0.85f, 0.965f, 0.55f, 0.55f, 1.00f, 0.25f,
                             0.0f, 0.0f, 1.0f, 0.87f, 0.66f);
      } else if (preset == 2) {
         godray_apply_preset(3, 1.35f, 0.95f, 0.955f, 0.70f, 0.45f, 1.00f, 0.35f,
                             0.35f, 0.0f, 1.0f, 0.84f, 0.58f);
      } else if (preset == 3) {
         godray_apply_preset(4, 1.90f, 1.10f, 0.945f, 0.85f, 0.35f, 1.00f, 0.55f,
                             0.20f, 0.35f, 1.0f, 0.78f, 0.48f);
      }

      int active_preset = ps_param_int(slot_value(PS_SLOT_GODRAY_PRESET) + 0.5f);

      if (active_preset >= 1 && active_preset <= 4) {
         ImGui::TextDisabled("Active: %s", presets[active_preset - 1]);
      } else {
         ImGui::TextDisabled("Active: custom");
      }
   }

   if (section_header("Strength##godray")) {
      slot_slider("Intensity##godray", PS_SLOT_GODRAY_INTENSITY, 0.0f, 3.0f, "%.2f");
      slot_slider("Exposure##godray", PS_SLOT_GODRAY_EXPOSURE, -2.0f, 2.0f, "%.2f EV");
      slot_slider("Threshold##godray", PS_SLOT_GODRAY_THRESHOLD, 0.0f, 2.0f, "%.2f");

      static const char *blend_modes[] = {"Add", "Screen", "Add with ceiling"};
      slot_combo("Blend##godray", PS_SLOT_GODRAY_BLEND_MODE, blend_modes, 3);

      ImGui::TextDisabled("Threshold is LINEAR and the scene tops out at 1.0 before auto exposure");
      ImGui::TextDisabled("lifts it, so a value above 1 needs Exposure adaptation to ever fire");
   }

   if (section_header("Light source##godray")) {
      static const char *source_modes[] = {"Auto", "Manual", "Auto with offset"};
      slot_combo("Source##godray", PS_SLOT_GODRAY_SOURCE_MODE, source_modes, 3);

      godray_sun_reticle();
      godray_confidence_row();

      if (slot_value(PS_SLOT_GODRAY_SOURCE_MODE) < 0.5f) {
         slot_slider("Tracking speed##godray", PS_SLOT_GODRAY_TRACK_SPEED, 0.2f, 12.0f, "%.1f /s");
      }

      ImGui::TextDisabled("There is no camera matrix on this hook, so the source is measured from");
      ImGui::TextDisabled("the frame: a brightness centroid over the sky, reduced by the mip chain");
   }

   if (section_header("Look##godray")) {
      float tint[3] = {slot_value(PS_SLOT_GODRAY_TINT_R),
                       slot_value(PS_SLOT_GODRAY_TINT_G),
                       slot_value(PS_SLOT_GODRAY_TINT_B)};

      if (ImGui::ColorEdit3("##godray_swatch", tint,
                            ImGuiColorEditFlags_NoInputs | ImGuiColorEditFlags_PickerHueWheel
                               | ImGuiColorEditFlags_HDR | ImGuiColorEditFlags_Float)) {
         godray_set_tint(tint[0], tint[1], tint[2]);
      }

      ImGui::SameLine();
      ImGui::TextUnformatted("Shaft tint");

      slot_slider("Saturation##godray", PS_SLOT_GODRAY_SATURATION, 0.0f, 2.5f, "%.2f");
      slot_slider("Source glow##godray", PS_SLOT_GODRAY_DISC_BOOST, 0.0f, 2.0f, "%.2f");
      slot_slider("Dispersion##godray", PS_SLOT_GODRAY_DISPERSION, 0.0f, 1.0f, "%.2f");
      slot_slider("Anamorphic##godray", PS_SLOT_GODRAY_ANAMORPHIC, 0.0f, 1.0f, "%.2f");
      slot_slider("Dust##godray", PS_SLOT_GODRAY_DUST_AMOUNT, 0.0f, 1.0f, "%.2f");

      if (slot_value(PS_SLOT_GODRAY_DUST_AMOUNT) > 0.0f) {
         slot_slider("Dust scale##godray", PS_SLOT_GODRAY_DUST_SCALE, 0.5f, 12.0f, "%.1f");
      }
   }

   if (section_header("Preview##godray")) {
      godray_split_row();
   }

   if (!godray_on) {
      ImGui::EndDisabled();
   }
}
