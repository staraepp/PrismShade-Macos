#include "PSRimLightPanel.h"

#include <math.h>

#include "PSEngine.h"
#include "PSParamConvert.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"
static void rim_reset_defaults(void) {
   for (int slot = PS_SLOT_RIM_ENABLED; slot <= PS_SLOT_RIM_CONTOUR_MIX; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static void rim_set_color(float red, float green, float blue) {
   ps_engine_set_param(PS_SLOT_RIM_COLOR_R, red);
   ps_engine_set_param(PS_SLOT_RIM_COLOR_G, green);
   ps_engine_set_param(PS_SLOT_RIM_COLOR_B, blue);
}

static void rim_apply_preset(int preset) {
   rim_reset_defaults();
   ps_engine_set_param(PS_SLOT_RIM_ENABLED, 1.0f);

   if (preset == 0) {
      // Subtle: both terms, cool and quiet. The one that can stay on always.
      ps_engine_set_param(PS_SLOT_RIM_INTENSITY, 0.6f);
      ps_engine_set_param(PS_SLOT_RIM_POWER, 4.0f);
      ps_engine_set_param(PS_SLOT_RIM_WIDTH, 0.0025f);
      ps_engine_set_param(PS_SLOT_RIM_SOFTNESS, 0.55f);
      ps_engine_set_param(PS_SLOT_RIM_CONTOUR_MIX, 0.45f);
      ps_engine_set_param(PS_SLOT_RIM_DIRECTIONALITY, 0.6f);
      ps_engine_set_param(PS_SLOT_RIM_WRAP, 0.35f);
      rim_set_color(0.85f, 0.92f, 1.0f);
   } else if (preset == 1) {
      // Character: pure contour, which is the term that separates a body from
      // what is behind it rather than shading its curvature.
      ps_engine_set_param(PS_SLOT_RIM_MODE, 1.0f);
      ps_engine_set_param(PS_SLOT_RIM_INTENSITY, 1.2f);
      ps_engine_set_param(PS_SLOT_RIM_WIDTH, 0.0035f);
      ps_engine_set_param(PS_SLOT_RIM_SOFTNESS, 0.35f);
      ps_engine_set_param(PS_SLOT_RIM_THRESHOLD, 0.03f);
      ps_engine_set_param(PS_SLOT_RIM_TAPS, 8.0f);
      ps_engine_set_param(PS_SLOT_RIM_DIRECTIONALITY, 0.85f);
      ps_engine_set_param(PS_SLOT_RIM_WRAP, 0.15f);
   } else if (preset == 2) {
      // Anime: hard band, wide wrap, bright. Softness at zero is what turns the
      // gradient into an ink line.
      ps_engine_set_param(PS_SLOT_RIM_MODE, 1.0f);
      ps_engine_set_param(PS_SLOT_RIM_INTENSITY, 2.0f);
      ps_engine_set_param(PS_SLOT_RIM_WIDTH, 0.0045f);
      ps_engine_set_param(PS_SLOT_RIM_SOFTNESS, 0.0f);
      ps_engine_set_param(PS_SLOT_RIM_THRESHOLD, 0.02f);
      ps_engine_set_param(PS_SLOT_RIM_TAPS, 12.0f);
      ps_engine_set_param(PS_SLOT_RIM_DIRECTIONALITY, 0.5f);
      ps_engine_set_param(PS_SLOT_RIM_WRAP, 0.5f);
      rim_set_color(1.0f, 0.97f, 0.9f);
   } else if (preset == 3) {
      // Backlit: fresnel only, wrapped well past the terminator, taking its hue
      // from whatever is behind the subject.
      ps_engine_set_param(PS_SLOT_RIM_MODE, 0.0f);
      ps_engine_set_param(PS_SLOT_RIM_INTENSITY, 1.6f);
      ps_engine_set_param(PS_SLOT_RIM_POWER, 2.2f);
      ps_engine_set_param(PS_SLOT_RIM_SOFTNESS, 0.8f);
      ps_engine_set_param(PS_SLOT_RIM_DIRECTIONALITY, 0.9f);
      ps_engine_set_param(PS_SLOT_RIM_WRAP, 0.45f);
      ps_engine_set_param(PS_SLOT_RIM_ENV_TINT, 0.6f);
      ps_engine_set_param(PS_SLOT_RIM_BLEND_MODE, 1.0f);
      ps_engine_set_param(PS_SLOT_RIM_LIGHT_ELEVATION, 12.0f);
      rim_set_color(1.0f, 0.82f, 0.6f);
   }
}

static ImVec2 rim_light_screen_vector(float *out_elevation_sign) {
   float azimuth = slot_value(PS_SLOT_RIM_LIGHT_AZIMUTH) * 0.01745329252f;
   float elevation = ImClamp(slot_value(PS_SLOT_RIM_LIGHT_ELEVATION), -89.0f, 89.0f) * 0.01745329252f;

   float x = cosf(elevation) * sinf(azimuth);
   float y = sinf(elevation);

   if (out_elevation_sign != NULL) {
      *out_elevation_sign = y;
   }

   float length = sqrtf(x * x + y * y);

   if (length < 1e-4f) {
      return ImVec2(0.0f, -1.0f);
   }

   // Screen space runs y down, so the on-screen direction toward the light
   // flips the vertical component - the same transform the shader makes.
   return ImVec2(x / length, -y / length);
}

static ImU32 rim_tint_color(float alpha) {
   float red = ImClamp(slot_value(PS_SLOT_RIM_COLOR_R), 0.0f, 1.0f);
   float green = ImClamp(slot_value(PS_SLOT_RIM_COLOR_G), 0.0f, 1.0f);
   float blue = ImClamp(slot_value(PS_SLOT_RIM_COLOR_B), 0.0f, 1.0f);

   return ImGui::GetColorU32(ImVec4(red, green, blue, alpha));
}

// The disc is an azimuthal projection of the whole sphere: the angle around it
// is the azimuth over a full turn, and the radius runs from straight overhead at
// the centre to straight below at the rim, with the horizon as the mid ring.
// A hemisphere picker would have put a backlight out of reach, and a backlight
// is the look this feature exists for.
static void rim_direction_gizmo(void) {
   ImGuiStyle &style = ImGui::GetStyle();
   float diameter = 132.0f * ps_param_widgets_scale();
   float radius = diameter * 0.5f;

   ImGui::PushID("rim_gizmo");
   ImGui::BeginGroup();

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 centre = ImVec2(origin.x + radius, origin.y + radius);

   ImGui::InvisibleButton("##disc", ImVec2(diameter, diameter));

   float azimuth = slot_value(PS_SLOT_RIM_LIGHT_AZIMUTH);
   float elevation = ImClamp(slot_value(PS_SLOT_RIM_LIGHT_ELEVATION), -89.0f, 89.0f);

   if (ImGui::IsItemActive()) {
      ImVec2 mouse = ImGui::GetIO().MousePos;
      float offset_x = mouse.x - centre.x;
      float offset_y = mouse.y - centre.y;
      float distance = sqrtf(offset_x * offset_x + offset_y * offset_y);

      if (distance > 1e-3f) {
         azimuth = atan2f(offset_x, -offset_y) * 57.2957795f;
         elevation = ImClamp(90.0f - ImClamp(distance / radius, 0.0f, 1.0f) * 180.0f,
                             -89.0f, 89.0f);

         ps_engine_set_param(PS_SLOT_RIM_LIGHT_AZIMUTH, azimuth);
         ps_engine_set_param(PS_SLOT_RIM_LIGHT_ELEVATION, elevation);
      }
   }

   if (ImGui::IsItemHovered() && ImGui::IsMouseClicked(ImGuiMouseButton_Right)) {
      ps_engine_set_param(PS_SLOT_RIM_LIGHT_AZIMUTH, ps_params_default_slot(PS_SLOT_RIM_LIGHT_AZIMUTH));
      ps_engine_set_param(PS_SLOT_RIM_LIGHT_ELEVATION, ps_params_default_slot(PS_SLOT_RIM_LIGHT_ELEVATION));
   }

   ImDrawList *draw = ImGui::GetWindowDrawList();

   draw->AddCircleFilled(centre, radius, ImGui::GetColorU32(ImVec4(0.09f, 0.09f, 0.10f, 1.0f)), 64);
   draw->AddCircle(centre, radius, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.16f)), 64, 1.4f);
   draw->AddCircle(centre, radius * 0.5f, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.22f)), 48, 1.2f);

   draw->AddLine(ImVec2(centre.x - radius, centre.y), ImVec2(centre.x + radius, centre.y),
                 ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.08f)), 1.0f);
   draw->AddLine(ImVec2(centre.x, centre.y - radius), ImVec2(centre.x, centre.y + radius),
                 ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.08f)), 1.0f);

   float puck_distance = (90.0f - elevation) / 180.0f * radius;
   float puck_angle = azimuth * 0.01745329252f;
   ImVec2 puck = ImVec2(centre.x + sinf(puck_angle) * puck_distance,
                        centre.y - cosf(puck_angle) * puck_distance);

   draw->AddLine(centre, puck, rim_tint_color(0.35f), 1.6f * ps_param_widgets_scale());
   draw->AddCircleFilled(puck, 6.0f * ps_param_widgets_scale(), rim_tint_color(0.95f), 20);
   draw->AddCircle(puck, 6.0f * ps_param_widgets_scale(),
                   ImGui::GetColorU32(ImVec4(0.0f, 0.0f, 0.0f, 0.85f)), 20, 2.0f);

   ImGui::EndGroup();
   ImGui::PopID();

   ImGui::SameLine(0.0f, style.ItemSpacing.x * 2.0f);
}

// An indicative ball, not a simulation: it shows which side of a subject picks
// up the rim, how far the light wraps around it and roughly how thick the band
// will read. Judging the actual look still belongs to the scene.
static void rim_preview_ball(void) {
   float diameter = 132.0f * ps_param_widgets_scale();
   float radius = diameter * 0.5f;

   ImGui::PushID("rim_preview");
   ImGui::BeginGroup();

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 centre = ImVec2(origin.x + radius, origin.y + radius);

   ImGui::InvisibleButton("##ball", ImVec2(diameter, diameter));

   ImDrawList *draw = ImGui::GetWindowDrawList();

   draw->AddRectFilled(origin, ImVec2(origin.x + diameter, origin.y + diameter),
                       ImGui::GetColorU32(ImVec4(0.04f, 0.04f, 0.05f, 1.0f)), 4.0f);
   draw->AddCircleFilled(centre, radius * 0.82f,
                         ImGui::GetColorU32(ImVec4(0.13f, 0.13f, 0.15f, 1.0f)), 64);

   ImVec2 light_dir = rim_light_screen_vector(NULL);
   float light_angle = atan2f(light_dir.y, light_dir.x);

   float directionality = ImClamp(slot_value(PS_SLOT_RIM_DIRECTIONALITY), 0.0f, 1.0f);
   float wrap = ImClamp(slot_value(PS_SLOT_RIM_WRAP), 0.0f, 1.0f);
   float half_arc = ImLerp(3.14159265f, 1.5707963f * (1.0f + wrap), directionality);

   int mode = ps_param_int(slot_value(PS_SLOT_RIM_MODE) + 0.5f);
   float power = ImMax(slot_value(PS_SLOT_RIM_POWER), 0.25f);
   float contour_mix = ImClamp(slot_value(PS_SLOT_RIM_CONTOUR_MIX), 0.0f, 1.0f);
   float fresnel_thickness = ImClamp(6.0f / power, 0.8f, 8.0f);
   float contour_thickness = ImClamp(slot_value(PS_SLOT_RIM_WIDTH) * 900.0f, 0.8f, 8.0f);
   float thickness = mode == 0 ? fresnel_thickness
                   : mode == 1 ? contour_thickness
                               : ImLerp(fresnel_thickness, contour_thickness, contour_mix);

   float intensity = ImClamp(slot_value(PS_SLOT_RIM_INTENSITY) * 0.5f, 0.08f, 1.0f);
   float band_radius = radius * 0.82f;

   const int segments = 48;

   // Each segment carries its own alpha, so it is stroked on its own. One path
   // for the whole arc would take a single colour, and the falloff makes that
   // colour the transparent one at the end of the band.
   for (int segment = 0; segment < segments; segment++) {
      float from_offset = ((float)segment / (float)segments - 0.5f) * 2.0f;
      float to_offset = ((float)(segment + 1) / (float)segments - 0.5f) * 2.0f;
      float falloff = 1.0f - fabsf((from_offset + to_offset) * 0.5f);
      float alpha = intensity * powf(ImMax(falloff, 0.0f), 0.7f);

      float from_angle = light_angle + from_offset * half_arc;
      float to_angle = light_angle + to_offset * half_arc;

      ImVec2 from_point = ImVec2(centre.x + cosf(from_angle) * band_radius,
                                 centre.y + sinf(from_angle) * band_radius);
      ImVec2 to_point = ImVec2(centre.x + cosf(to_angle) * band_radius,
                               centre.y + sinf(to_angle) * band_radius);

      draw->AddLine(from_point, to_point, rim_tint_color(alpha), thickness * ps_param_widgets_scale());
   }

   draw->AddCircle(centre, radius * 0.82f,
                   ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.10f)), 64, 1.0f);

   ImGui::EndGroup();
   ImGui::PopID();
}

static void rim_color_row(void) {
   float color[3] = {slot_value(PS_SLOT_RIM_COLOR_R),
                     slot_value(PS_SLOT_RIM_COLOR_G),
                     slot_value(PS_SLOT_RIM_COLOR_B)};

   if (ImGui::ColorEdit3("##rim_swatch", color,
                         ImGuiColorEditFlags_NoInputs | ImGuiColorEditFlags_PickerHueWheel
                            | ImGuiColorEditFlags_HDR | ImGuiColorEditFlags_Float)) {
      rim_set_color(color[0], color[1], color[2]);
   }

   ImGui::SameLine();
   ImGui::TextUnformatted("Rim colour");
}

static void rim_split_row(void) {
   bool split_on = slot_value(PS_SLOT_RIM_DEBUG_VIEW) > 4.5f;

   if (ps_md_checkbox("Split preview", &split_on)) {
      ps_engine_set_param(PS_SLOT_RIM_DEBUG_VIEW, split_on ? 5.0f : 0.0f);
   }

   if (!split_on) {
      ImGui::BeginDisabled();
   }

   slot_slider("Split position##rim", PS_SLOT_RIM_SPLIT_POS, 0.0f, 1.0f, "%.2f");

   if (!split_on) {
      ImGui::EndDisabled();
   }

   ImGui::TextDisabled("Left of the seam carries the rim, right is the untouched image");
}

static void ps_overlay_window_rim(bool *open) {
   if (!begin_advanced_window("Rim light advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("rim_advanced")) {
      if (ImGui::BeginTabItem("Shape##rim")) {
         slot_slider_int("Contour taps##rim", PS_SLOT_RIM_TAPS, 4, 16);
         ImGui::TextDisabled("Depth taps around the ring. Every tap is a full-res fetch, so this is the cost dial");
         slot_slider("Depth break##rim", PS_SLOT_RIM_THRESHOLD, 0.002f, 0.2f, "%.3f");
         ImGui::TextDisabled("How much farther a neighbour must be to count as background, relative to this pixel's depth");
         slot_slider("Perspective##rim", PS_SLOT_RIM_PERSPECTIVE, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("At 0 the band keeps a constant screen width; at 1 it narrows with distance like a real edge");
         slot_slider("Edge bias##rim", PS_SLOT_RIM_EDGE_BIAS, -1.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Positive walks the band inward from the silhouette, negative pushes it out toward the background");
         slot_slider("Dither##rim", PS_SLOT_RIM_DITHER, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Rotates the ring per pixel, which trades a stepped band for fine noise");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Masking##rim")) {
         bool depth_ready = slot_flag(PS_SLOT_DEPTH_VALID);

         if (!depth_ready) {
            ImGui::TextDisabled("Depth is unavailable here, so these apply once you are in a game");
            ImGui::BeginDisabled();
         }

         slot_slider("Fade start##rim", PS_SLOT_RIM_FADE_START, 0.0f, 1.0f, "%.3f");
         slot_slider("Fade end##rim", PS_SLOT_RIM_FADE_END, 0.0f, 1.0f, "%.3f");
         ImGui::TextDisabled("Fractions of the far plane. Beyond the end the rim is gone, which keeps a whole skyline from fringing");
         slot_slider("Near cut##rim", PS_SLOT_RIM_NEAR_FADE, 0.0f, 0.05f, "%.4f");
         ImGui::TextDisabled("Kills the rim on geometry right against the camera");

         if (!depth_ready) {
            ImGui::EndDisabled();
         }

         slot_slider("Highlight protect##rim", PS_SLOT_RIM_HIGHLIGHT_PROTECT, 0.0f, 1.0f, "%.2f");
         slot_slider("Favour shadows##rim", PS_SLOT_RIM_SHADOW_MASK, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Separation is worth most where the subject is already dark against its background");
         slot_slider("Environment tint##rim", PS_SLOT_RIM_ENV_TINT, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Takes the hue of whatever sits behind the edge, never its brightness");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##rim")) {
         static const char *views[] = {"Off", "Rim only", "Edge mask", "Normals", "Light response", "Split"};
         slot_combo("View##rim", PS_SLOT_RIM_DEBUG_VIEW, views, 6);
         ImGui::TextDisabled("Normals and light response carry a value even on the home screen, where depth reads zero everywhere");
         rim_split_row();
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_rim_light_draw(void) {
   static bool advanced_open = false;

   bool rim_on = feature_header_row("Rim light", PS_SLOT_RIM_ENABLED,
                                    "Rim light advanced", &advanced_open, rim_reset_defaults);

   ps_overlay_window_rim(&advanced_open);

   if (!rim_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##rim")) {
      static const char *presets[] = {"Subtle", "Character", "Anime", "Backlit"};
      int preset = preset_row("rim_presets", presets, 4);

      if (preset >= 0) {
         rim_apply_preset(preset);
      }
   }

   if (section_header("Light##rim")) {
      rim_direction_gizmo();
      rim_preview_ball();

      ImGui::TextDisabled("Drag the disc: angle sets the azimuth, centre is overhead and the outer edge is below");

      slot_slider("Azimuth##rim", PS_SLOT_RIM_LIGHT_AZIMUTH, -180.0f, 180.0f, "%.0f deg");
      slot_slider("Elevation##rim", PS_SLOT_RIM_LIGHT_ELEVATION, -89.0f, 89.0f, "%.0f deg");
      slot_slider("Directionality##rim", PS_SLOT_RIM_DIRECTIONALITY, 0.0f, 1.0f, "%.2f");
      ImGui::TextDisabled("At 0 the rim runs all the way around, at 1 only the lit side takes it");
      slot_slider("Wrap##rim", PS_SLOT_RIM_WRAP, 0.0f, 1.0f, "%.2f");
   }

   if (section_header("Shape##rimmain")) {
      static const char *modes[] = {"Fresnel", "Contour", "Both"};
      slot_combo("Mode##rim", PS_SLOT_RIM_MODE, modes, 3);
      ImGui::TextDisabled("Fresnel shades curvature, contour finds the silhouette against the background");

      int mode = ps_param_int(slot_value(PS_SLOT_RIM_MODE) + 0.5f);

      if (mode != 1) {
         slot_slider("Falloff##rim", PS_SLOT_RIM_POWER, 0.5f, 12.0f, "%.2f");
      }

      if (mode != 0) {
         slot_slider("Width##rim", PS_SLOT_RIM_WIDTH, 0.0015f, 0.02f, "%.4f");
      }

      if (mode == 2) {
         slot_slider("Fresnel to contour##rim", PS_SLOT_RIM_CONTOUR_MIX, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Both terms run at full strength through the middle of the range, and either end reaches that term alone");
      }

      slot_slider("Softness##rim", PS_SLOT_RIM_SOFTNESS, 0.0f, 1.0f, "%.2f");
      ImGui::TextDisabled("At 0 the band becomes an ink line, at 1 it is a long gradient");
   }

   if (section_header("Colour##rim")) {
      rim_color_row();
      slot_slider("Intensity##rim", PS_SLOT_RIM_INTENSITY, 0.0f, 4.0f, "%.2f");

      static const char *blends[] = {"Add", "Screen", "Soft"};
      slot_combo("Blend##rim", PS_SLOT_RIM_BLEND_MODE, blends, 3);
   }

   if (section_header("Compare##rim")) {
      rim_split_row();
   }

   if (!rim_on) {
      ImGui::EndDisabled();
   }
}
