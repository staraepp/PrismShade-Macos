#include "PSColorPanel.h"

#include <math.h>

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"
// ---------------------------------------------------------------------------
// Color grading panel. The wheels, the temperature track and the curve preview
// are drawn here rather than assembled from stock widgets because a grading
// desk is judged on whether the control shows what it does before you drag it.
// ---------------------------------------------------------------------------

static const char *const kCgBandNames[8] = {"Red", "Orange", "Yellow", "Green",
                                            "Cyan", "Blue", "Violet", "Magenta"};
static const float kCgBandHues[8] = {0.0f, 30.0f, 60.0f, 120.0f, 180.0f, 240.0f, 270.0f, 300.0f};

static const float kCgWheelRange = 0.5f;

// Sum-zero basis: a puck anywhere on the disc shifts hue without moving the
// wheel's own luminance, and the mapping inverts exactly so the puck can be
// drawn from the stored parameters instead of from widget state.
static void cg_wheel_to_offsets(float x, float y, float *out) {
   out[0] = kCgWheelRange * x;
   out[1] = kCgWheelRange * (-0.5f * x + 0.8660254f * y);
   out[2] = kCgWheelRange * (-0.5f * x - 0.8660254f * y);
}

static void cg_offsets_to_wheel(const float *offsets, float *out_x, float *out_y) {
   *out_x = offsets[0] / kCgWheelRange;
   *out_y = (offsets[1] - offsets[2]) / (2.0f * 0.8660254f * kCgWheelRange);
}

static void cg_wheel(const char *label, int base_slot, float neutral) {
   ImGuiStyle &style = ImGui::GetStyle();
   float diameter = 108.0f * ps_param_widgets_scale();
   float radius = diameter * 0.5f;

   ImGui::PushID(label);
   ImGui::BeginGroup();

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 centre = ImVec2(origin.x + radius, origin.y + radius);

   ImGui::InvisibleButton("##wheel", ImVec2(diameter, diameter));

   float offsets[3] = {slot_value(base_slot + 0) - neutral,
                       slot_value(base_slot + 1) - neutral,
                       slot_value(base_slot + 2) - neutral};

   float puck_x = 0.0f;
   float puck_y = 0.0f;
   cg_offsets_to_wheel(offsets, &puck_x, &puck_y);

   bool changed = false;

   if (ImGui::IsItemActive()) {
      ImVec2 mouse = ImGui::GetIO().MousePos;
      puck_x = (mouse.x - centre.x) / radius;
      puck_y = (centre.y - mouse.y) / radius;

      float length = sqrtf(puck_x * puck_x + puck_y * puck_y);

      if (length > 1.0f) {
         puck_x /= length;
         puck_y /= length;
      }

      changed = true;
   }

   if (ImGui::IsItemHovered() && ImGui::IsMouseClicked(ImGuiMouseButton_Right)) {
      puck_x = 0.0f;
      puck_y = 0.0f;
      changed = true;
   }

   if (changed) {
      float updated[3];
      cg_wheel_to_offsets(puck_x, puck_y, updated);

      for (int channel = 0; channel < 3; channel++) {
         ps_engine_set_param(base_slot + channel, neutral + updated[channel]);
      }
   }

   ImDrawList *draw = ImGui::GetWindowDrawList();

   draw->AddCircleFilled(centre, radius, ImGui::GetColorU32(ImVec4(0.10f, 0.10f, 0.11f, 1.0f)), 48);

   const int segments = 48;

   for (int segment = 0; segment < segments; segment++) {
      float from = (float)segment / (float)segments;
      float to = (float)(segment + 1) / (float)segments;

      float red = 0.0f;
      float green = 0.0f;
      float blue = 0.0f;
      ImGui::ColorConvertHSVtoRGB(from, 0.75f, 0.95f, red, green, blue);

      ImVec2 a = ImVec2(centre.x + cosf(from * 6.2831853f) * (radius - 3.0f),
                        centre.y - sinf(from * 6.2831853f) * (radius - 3.0f));
      ImVec2 b = ImVec2(centre.x + cosf(to * 6.2831853f) * (radius - 3.0f),
                        centre.y - sinf(to * 6.2831853f) * (radius - 3.0f));

      draw->AddLine(a, b, ImGui::GetColorU32(ImVec4(red, green, blue, 1.0f)), 5.0f * ps_param_widgets_scale());
   }

   draw->AddCircle(centre, radius * 0.5f, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.12f)), 32);

   ImVec2 puck = ImVec2(centre.x + puck_x * (radius - 8.0f), centre.y - puck_y * (radius - 8.0f));
   draw->AddCircleFilled(puck, 6.0f * ps_param_widgets_scale(), ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.95f)), 16);
   draw->AddCircle(puck, 6.0f * ps_param_widgets_scale(), ImGui::GetColorU32(ImVec4(0.0f, 0.0f, 0.0f, 0.85f)), 16, 2.0f);

   ImGui::SetCursorScreenPos(ImVec2(origin.x, origin.y + diameter + style.ItemSpacing.y));
   ImGui::SetNextItemWidth(diameter);

   float luma = slot_value(base_slot + 3);

   if (ps_md_slider_float("##luma", &luma, -0.5f, 0.5f, "%.3f")) {
      ps_engine_set_param(base_slot + 3, luma);
   }

   slot_reset_on_right_click(base_slot + 3);

   float text_width = ImGui::CalcTextSize(label).x;
   ImGui::SetCursorPosX(ImGui::GetCursorPosX() + (diameter - text_width) * 0.5f);
   ImGui::TextUnformatted(label);

   ImGui::EndGroup();
   ImGui::PopID();
}

static void cg_temperature_slider(void) {
   ImDrawList *draw = ImGui::GetWindowDrawList();

   ImVec2 origin = ImGui::GetCursorScreenPos();
   float width = ImGui::GetContentRegionAvail().x - ImGui::CalcTextSize("Temperature").x - ImGui::GetStyle().ItemSpacing.x;
   float height = 6.0f * ps_param_widgets_scale();

   ImU32 warm = ImGui::GetColorU32(ImVec4(1.00f, 0.58f, 0.25f, 1.0f));
   ImU32 neutral = ImGui::GetColorU32(ImVec4(1.00f, 1.00f, 1.00f, 1.0f));
   ImU32 cool = ImGui::GetColorU32(ImVec4(0.55f, 0.72f, 1.00f, 1.0f));

   float middle = origin.x + width * 0.36f;

   draw->AddRectFilledMultiColor(origin, ImVec2(middle, origin.y + height), warm, neutral, neutral, warm);
   draw->AddRectFilledMultiColor(ImVec2(middle, origin.y), ImVec2(origin.x + width, origin.y + height),
                                 neutral, cool, cool, neutral);

   ImGui::Dummy(ImVec2(width, height));

   slot_slider("Temperature", PS_SLOT_CG_TEMP_K, 2000.0f, 15000.0f, "%.0f K");
}

// The curve preview evaluates the same tone function the shader runs, so the
// toe and the shoulder are visible while dragging instead of guessed at.
static float cg_curve_sample(float value, float contrast, float toe, float shoulder,
                             float shadow_lift) {
   float shaped = (value - 0.5f) * contrast + 0.5f;

   float low = shaped * 2.0f;
   low = low < 0.0f ? 1.0f : (low > 1.0f ? 0.0f : 1.0f - low);

   float high = shaped * 2.0f - 1.0f;
   high = high < 0.0f ? 0.0f : (high > 1.0f ? 1.0f : high);

   shaped -= toe * low * low * 0.5f;
   shaped -= shoulder * high * high * 0.5f;
   shaped += shadow_lift * low * 0.5f;

   return shaped;
}

static void cg_curve_preview(void) {
   ImDrawList *draw = ImGui::GetWindowDrawList();

   float height = 96.0f * ps_param_widgets_scale();
   float width = ImGui::GetContentRegionAvail().x;

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 corner = ImVec2(origin.x + width, origin.y + height);

   draw->AddRectFilled(origin, corner, ImGui::GetColorU32(ImVec4(0.07f, 0.07f, 0.08f, 1.0f)), 4.0f);

   ImU32 grid = ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.07f));

   for (int line = 1; line < 4; line++) {
      float fraction = (float)line / 4.0f;
      draw->AddLine(ImVec2(origin.x + width * fraction, origin.y),
                    ImVec2(origin.x + width * fraction, corner.y), grid);
      draw->AddLine(ImVec2(origin.x, origin.y + height * fraction),
                    ImVec2(corner.x, origin.y + height * fraction), grid);
   }

   draw->AddLine(ImVec2(origin.x, corner.y), ImVec2(corner.x, origin.y),
                 ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.16f)));

   float contrast = slot_value(PS_SLOT_CG_CONTRAST);
   float toe = slot_value(PS_SLOT_CG_TOE);
   float shoulder = slot_value(PS_SLOT_CG_SHOULDER);
   float shadow_lift = slot_value(PS_SLOT_CG_SHADOW_LIFT);

   const int samples = 64;
   ImVec2 points[samples];

   for (int sample = 0; sample < samples; sample++) {
      float input = (float)sample / (float)(samples - 1);
      float output = cg_curve_sample(input, contrast, toe, shoulder, shadow_lift);

      output = output < 0.0f ? 0.0f : (output > 1.0f ? 1.0f : output);

      points[sample] = ImVec2(origin.x + input * width, corner.y - output * height);
   }

   draw->AddPolyline(points, samples, ImGui::GetColorU32(ImVec4(0.42f, 0.78f, 1.0f, 1.0f)), 0, 2.0f);

   ImGui::Dummy(ImVec2(width, height));
}

static void cg_split_tone_swatch(const char *label, int base_slot) {
   float color[3] = {slot_value(base_slot + 0), slot_value(base_slot + 1), slot_value(base_slot + 2)};

   ImGui::PushID(label);
   if (ImGui::ColorEdit3("##swatch", color, ImGuiColorEditFlags_NoInputs | ImGuiColorEditFlags_PickerHueWheel)) {
      for (int channel = 0; channel < 3; channel++) {
         ps_engine_set_param(base_slot + channel, color[channel]);
      }
   }
   ImGui::PopID();

   ImGui::SameLine();
   ImGui::TextUnformatted(label);
}

static void cg_reset_defaults(void) {
   for (int slot = PS_SLOT_CG_ENABLED; slot <= PS_SLOT_CG_ISOLATE; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }

   for (int channel = 0; channel < 4; channel++) {
      ps_engine_set_param(PS_PARAM_SLOT(lift) + channel, ps_params_default_slot(PS_PARAM_SLOT(lift) + channel));
      ps_engine_set_param(PS_PARAM_SLOT(gamma) + channel, ps_params_default_slot(PS_PARAM_SLOT(gamma) + channel));
      ps_engine_set_param(PS_PARAM_SLOT(gain) + channel, ps_params_default_slot(PS_PARAM_SLOT(gain) + channel));
   }

   ps_engine_set_param(PS_PARAM_SLOT(exposure), 0.0f);
   ps_engine_set_param(PS_PARAM_SLOT(contrast), 1.0f);
   ps_engine_set_param(PS_PARAM_SLOT(saturation), 1.0f);
}

static void cg_apply_preset(int preset) {
   cg_reset_defaults();
   ps_engine_set_param(PS_SLOT_CG_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_CG_DITHER, 1.0f);

   if (preset == 1) {
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 1.12f);
      ps_engine_set_param(PS_SLOT_CG_SHOULDER, 0.22f);
      ps_engine_set_param(PS_SLOT_CG_TOE, 0.18f);
      ps_engine_set_param(PS_SLOT_CG_SAT_HIGHLIGHTS, 0.9f);
      ps_engine_set_param(PS_SLOT_CG_VIBRANCE, 0.15f);
      ps_engine_set_param(PS_SLOT_CG_HUE_RESTORE, 0.6f);
   } else if (preset == 2) {
      ps_engine_set_param(PS_SLOT_CG_TEMP_K, 5200.0f);
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 1.08f);
      ps_engine_set_param(PS_SLOT_CG_FADE, 0.12f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_STRENGTH, 0.35f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_HIGH_R, 0.62f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_HIGH_G, 0.53f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_HIGH_B, 0.42f);
      ps_engine_set_param(PS_SLOT_CG_VIBRANCE, 0.2f);
   } else if (preset == 3) {
      ps_engine_set_param(PS_SLOT_CG_TEMP_K, 9200.0f);
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 1.2f);
      ps_engine_set_param(PS_SLOT_CG_TOE, 0.35f);
      ps_engine_set_param(PS_SLOT_CG_SAT_SHADOWS, 0.7f);
      ps_engine_set_param(PS_SLOT_CG_SAT_MIDTONES, 0.85f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_STRENGTH, 0.3f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_SHADOW_B, 0.62f);
   } else if (preset == 4) {
      ps_engine_set_param(PS_SLOT_CG_VIBRANCE, 0.55f);
      ps_engine_set_param(PS_SLOT_CG_SAT_MIDTONES, 1.15f);
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 1.06f);
      ps_engine_set_param(PS_SLOT_CG_HUE_SAT_GREEN, 1.15f);
      ps_engine_set_param(PS_SLOT_CG_HUE_SAT_CYAN, 1.1f);
   } else if (preset == 5) {
      ps_engine_set_param(PS_SLOT_CG_TEMP_K, 5600.0f);
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 1.15f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_STRENGTH, 0.6f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_BALANCE, -0.05f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_SHADOW_R, 0.36f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_SHADOW_G, 0.49f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_SHADOW_B, 0.62f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_HIGH_R, 0.66f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_HIGH_G, 0.54f);
      ps_engine_set_param(PS_SLOT_CG_SPLIT_HIGH_B, 0.38f);
      ps_engine_set_param(PS_SLOT_CG_HUE_SAT_ORANGE, 1.2f);
   } else if (preset == 6) {
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 1.35f);
      ps_engine_set_param(PS_SLOT_CG_SAT_SHADOWS, 0.45f);
      ps_engine_set_param(PS_SLOT_CG_SAT_MIDTONES, 0.5f);
      ps_engine_set_param(PS_SLOT_CG_SAT_HIGHLIGHTS, 0.6f);
      ps_engine_set_param(PS_SLOT_CG_SHOULDER, 0.3f);
      ps_engine_set_param(PS_SLOT_CG_LEVELS_BLACK_IN, 0.04f);
   } else if (preset == 7) {
      ps_engine_set_param(PS_SLOT_CG_TEMP_K, 4800.0f);
      ps_engine_set_param(PS_SLOT_CG_FADE, 0.3f);
      ps_engine_set_param(PS_SLOT_CG_CONTRAST, 0.94f);
      ps_engine_set_param(PS_SLOT_CG_SAT_MIDTONES, 0.85f);
      ps_engine_set_param(PS_SLOT_CG_LEVELS_BLACK_OUT, 0.05f);
      ps_engine_set_param(PS_SLOT_CG_LEVELS_WHITE_OUT, 0.95f);
      ps_engine_set_param(PS_SLOT_CG_HUE_SAT_BLUE, 0.85f);
   }

   ps_engine_set_param(PS_SLOT_CG_PRESET, (float)preset);
}

static void ps_overlay_window_cg(bool *open) {
   if (!begin_advanced_window("Color advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("cg_advanced")) {
      if (ImGui::BeginTabItem("Curves##cg")) {
         ImGui::TextDisabled("The grade works on a log scale around this pivot");
         slot_slider("Log pivot##cg", PS_SLOT_CG_LOG_PIVOT, 0.05f, 0.5f, "%.3f");
         ImGui::Separator();
         slot_slider("Black in##cg", PS_SLOT_CG_LEVELS_BLACK_IN, 0.0f, 0.5f, "%.3f");
         slot_slider("White in##cg", PS_SLOT_CG_LEVELS_WHITE_IN, 0.5f, 1.0f, "%.3f");
         slot_slider("Midpoint gamma##cg", PS_SLOT_CG_LEVELS_GAMMA, 0.25f, 4.0f, "%.2f");
         slot_slider("Black out##cg", PS_SLOT_CG_LEVELS_BLACK_OUT, 0.0f, 0.5f, "%.3f");
         slot_slider("White out##cg", PS_SLOT_CG_LEVELS_WHITE_OUT, 0.5f, 1.0f, "%.3f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("HSL##cg")) {
         ImGui::TextDisabled("Per-band hue, saturation and luma");
         ImGui::Separator();

         for (int band = 0; band < 8; band++) {
            float red = 0.0f;
            float green = 0.0f;
            float blue = 0.0f;
            ImGui::ColorConvertHSVtoRGB(kCgBandHues[band] / 360.0f, 0.8f, 0.95f, red, green, blue);

            ImGui::PushID(band);
            ImGui::ColorButton("##band", ImVec4(red, green, blue, 1.0f),
                               ImGuiColorEditFlags_NoTooltip | ImGuiColorEditFlags_NoPicker,
                               ImVec2(16.0f * ps_param_widgets_scale(), 16.0f * ps_param_widgets_scale()));
            ImGui::SameLine();
            ImGui::TextUnformatted(kCgBandNames[band]);

            slot_slider("Hue##band", PS_SLOT_CG_HUE_SHIFT_RED + band, -45.0f, 45.0f, "%.1f");
            slot_slider("Saturation##band", PS_SLOT_CG_HUE_SAT_RED + band, 0.0f, 2.0f, "%.2f");
            slot_slider("Luma##band", PS_SLOT_CG_HUE_LUM_RED + band, -0.5f, 0.5f, "%.2f");
            ImGui::PopID();
            ImGui::Separator();
         }

         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Mixer##cg")) {
         slot_checkbox("Enable mixer", PS_SLOT_CG_MIX_ENABLED);
         slot_checkbox("Monochrome", PS_SLOT_CG_MONO);
         slot_slider("Mixer amount##cg", PS_SLOT_CG_MIX_AMOUNT, 0.0f, 1.0f, "%.2f");
         ImGui::Separator();
         slot_slider("Red from red", PS_SLOT_CG_MIX_RR, -1.0f, 2.0f, "%.2f");
         slot_slider("Red from green", PS_SLOT_CG_MIX_RG, -1.0f, 1.0f, "%.2f");
         slot_slider("Red from blue", PS_SLOT_CG_MIX_RB, -1.0f, 1.0f, "%.2f");
         ImGui::Separator();
         slot_slider("Green from red", PS_SLOT_CG_MIX_GR, -1.0f, 1.0f, "%.2f");
         slot_slider("Green from green", PS_SLOT_CG_MIX_GG, -1.0f, 2.0f, "%.2f");
         slot_slider("Green from blue", PS_SLOT_CG_MIX_GB, -1.0f, 1.0f, "%.2f");
         ImGui::Separator();
         slot_slider("Blue from red", PS_SLOT_CG_MIX_BR, -1.0f, 1.0f, "%.2f");
         slot_slider("Blue from green", PS_SLOT_CG_MIX_BG, -1.0f, 1.0f, "%.2f");
         slot_slider("Blue from blue", PS_SLOT_CG_MIX_BB, -1.0f, 2.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Split tone##cg")) {
         cg_split_tone_swatch("Shadows", PS_SLOT_CG_SPLIT_SHADOW_R);
         cg_split_tone_swatch("Highlights", PS_SLOT_CG_SPLIT_HIGH_R);
         slot_slider("Balance##cg", PS_SLOT_CG_SPLIT_BALANCE, -0.5f, 0.5f, "%.2f");
         slot_slider("Strength##cg", PS_SLOT_CG_SPLIT_STRENGTH, 0.0f, 1.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Output##cg")) {
         static const char *tonemaps[] = {"Off", "ACES", "AgX", "Reinhard", "Filmic"};
         slot_combo("Tonemap##cg", PS_PARAM_SLOT(tonemap), tonemaps, 5);
         slot_slider("Hue restore##cg", PS_SLOT_CG_HUE_RESTORE, 0.0f, 1.0f, "%.2f");
         slot_slider("Highlight rolloff##cg", PS_SLOT_CG_HIGHLIGHT_ROLL, 0.0f, 1.0f, "%.2f");
         slot_slider("Preserve luma##cg", PS_SLOT_CG_PRESERVE_LUMA, 0.0f, 1.0f, "%.2f");
         slot_checkbox("Desaturate to gamut", PS_SLOT_CG_GAMUT_CLIP);
         slot_checkbox("Output dither", PS_SLOT_CG_DITHER);
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##cg")) {
         static const char *debug_views[] = {"Off", "Clipping", "Log space", "Range weights", "Grade delta"};
         slot_combo("Debug view##cg", PS_SLOT_CG_DEBUG_VIEW, debug_views, 5);
         ImGui::Separator();
         slot_checkbox("Split compare", PS_SLOT_CG_SPLIT_VIEW);
         slot_slider("Split position##cg", PS_SLOT_CG_SPLIT_POS, 0.0f, 1.0f, "%.2f");
         ImGui::Separator();
         slot_slider("White balance strength##cg", PS_SLOT_CG_WB_STRENGTH, 0.0f, 1.0f, "%.2f");
         slot_checkbox("Colorimetric white balance", PS_SLOT_CG_WB_MODE);
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_color_draw(void) {
   static bool advanced_open = false;

   bool cg_on = feature_header_row("Color grading", PS_SLOT_CG_ENABLED,
                                   "Color advanced", &advanced_open, cg_reset_defaults);

   ps_overlay_window_cg(&advanced_open);

   if (!cg_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##cg")) {
      static const char *presets_top[] = {"Neutral", "Cinematic", "Warm film", "Cold noir"};
      static const char *presets_bottom[] = {"Vibrant", "Teal orange", "Bleach", "Vintage"};

      int top = preset_row("cg_presets_top", presets_top, 4);
      int bottom = preset_row("cg_presets_bottom", presets_bottom, 4);

      if (top >= 0) {
         cg_apply_preset(top);
      } else if (bottom >= 0) {
         cg_apply_preset(bottom + 4);
      }
   }

   if (section_header("Tone##cg")) {
      cg_curve_preview();
      slot_slider("Exposure##cg", PS_PARAM_SLOT(exposure), -4.0f, 4.0f, "%.2f EV");
      slot_slider("Contrast##cg", PS_SLOT_CG_CONTRAST, 0.5f, 2.0f, "%.2f");
      slot_slider("Toe##cg", PS_SLOT_CG_TOE, 0.0f, 1.0f, "%.2f");
      slot_slider("Shoulder##cg", PS_SLOT_CG_SHOULDER, 0.0f, 0.5f, "%.2f");
      slot_slider("Shadow lift##cg", PS_SLOT_CG_SHADOW_LIFT, -0.5f, 0.5f, "%.2f");
      slot_slider("Film fade##cg", PS_SLOT_CG_FADE, 0.0f, 1.0f, "%.2f");
      slot_slider("Grade amount##cg", PS_SLOT_CG_AMOUNT, 0.0f, 1.0f, "%.2f");
   }

   if (section_header("Color##cg")) {
      cg_temperature_slider();
      slot_slider("Tint##cg", PS_SLOT_CG_TINT_DUV, -1.0f, 1.0f, "%.2f");
      slot_slider("Vibrance##cg", PS_SLOT_CG_VIBRANCE, -1.0f, 1.0f, "%.2f");
      slot_slider("Saturation##cg", PS_PARAM_SLOT(saturation), 0.0f, 2.0f, "%.2f");
      slot_slider("Global hue##cg", PS_SLOT_CG_HUE_SHIFT_GLOBAL, -180.0f, 180.0f, "%.0f");
   }

   if (section_header("Wheels##cg")) {
      cg_wheel("Shadows", PS_PARAM_SLOT(lift), 0.0f);
      ImGui::SameLine();
      cg_wheel("Midtones", PS_PARAM_SLOT(gamma), 1.0f);
      ImGui::SameLine();
      cg_wheel("Highlights", PS_PARAM_SLOT(gain), 1.0f);

      static const char *wheel_modes[] = {"ASC CDL (global)", "Three way (ranged)"};
      slot_combo("Wheel mode##cg", PS_SLOT_CG_WHEEL_MODE, wheel_modes, 2);
      slot_slider("Wheel strength##cg", PS_SLOT_CG_WHEEL_STRENGTH, 0.0f, 2.0f, "%.2f");
      slot_slider("Shadow range##cg", PS_SLOT_CG_RANGE_SHADOW, 0.05f, 0.6f, "%.2f");
      slot_slider("Highlight range##cg", PS_SLOT_CG_RANGE_HIGHLIGHT, 0.4f, 0.95f, "%.2f");
   }

   if (section_header("Range saturation##cg")) {
      slot_slider("Shadows##cgsat", PS_SLOT_CG_SAT_SHADOWS, 0.0f, 2.0f, "%.2f");
      slot_slider("Midtones##cgsat", PS_SLOT_CG_SAT_MIDTONES, 0.0f, 2.0f, "%.2f");
      slot_slider("Highlights##cgsat", PS_SLOT_CG_SAT_HIGHLIGHTS, 0.0f, 2.0f, "%.2f");
   }

   if (section_header("Offset##cg")) {
      slot_slider("Master##cgoff", PS_SLOT_CG_OFFSET_MASTER, -0.2f, 0.2f, "%.3f");
      slot_slider("Red##cgoff", PS_SLOT_CG_OFFSET_R, -0.2f, 0.2f, "%.3f");
      slot_slider("Green##cgoff", PS_SLOT_CG_OFFSET_G, -0.2f, 0.2f, "%.3f");
      slot_slider("Blue##cgoff", PS_SLOT_CG_OFFSET_B, -0.2f, 0.2f, "%.3f");
   }

   if (!cg_on) {
      ImGui::EndDisabled();
   }
}
