#include "PSFlarePanel.h"

#include <math.h>

#include "PSEngine.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"
static void flare_reset_defaults(void) {
   for (int slot = PS_SLOT_FLARE_ENABLED; slot <= PS_SLOT_DIRT_SOFTNESS; slot++) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
   }
}

static void flare_set3(int base_slot, float r, float g, float b) {
   ps_engine_set_param(base_slot + 0, r);
   ps_engine_set_param(base_slot + 1, g);
   ps_engine_set_param(base_slot + 2, b);
}

static void flare_apply_preset(int preset) {
   flare_reset_defaults();
   ps_engine_set_param(PS_SLOT_FLARE_ENABLED, 1.0f);

   if (preset == 0) {
      // Anamorphic: one long horizontal blue streak, ghosts kept quiet.
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 1.0f);
      ps_engine_set_param(PS_SLOT_STREAK_LENGTH, 0.45f);
      ps_engine_set_param(PS_SLOT_STREAK_AMOUNT, 1.3f);
      ps_engine_set_param(PS_SLOT_STREAK_ASPECT, 1.6f);
      ps_engine_set_param(PS_SLOT_STREAK_DISPERSION, 0.18f);
      flare_set3(PS_SLOT_STREAK_COLOR_R, 0.08f, 0.38f, 1.0f);
      ps_engine_set_param(PS_SLOT_GHOST_AMOUNT, 0.25f);
      ps_engine_set_param(PS_SLOT_GHOST_COUNT, 4.0f);
      ps_engine_set_param(PS_SLOT_FLARE_THRESHOLD, 0.82f);
   } else if (preset == 1) {
      // Cinematic star: a six-point filter, warm, ghosts along the axis.
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 3.0f);
      ps_engine_set_param(PS_SLOT_STREAK_LENGTH, 0.22f);
      ps_engine_set_param(PS_SLOT_STREAK_AMOUNT, 0.9f);
      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, 15.0f);
      ps_engine_set_param(PS_SLOT_STREAK_DISPERSION, 0.08f);
      flare_set3(PS_SLOT_STREAK_COLOR_R, 1.0f, 0.86f, 0.65f);
      ps_engine_set_param(PS_SLOT_GHOST_AMOUNT, 0.55f);
      ps_engine_set_param(PS_SLOT_GHOST_COUNT, 7.0f);
      ps_engine_set_param(PS_SLOT_GHOST_BLADES, 6.0f);
      ps_engine_set_param(PS_SLOT_HALO_ENABLED, 1.0f);
      ps_engine_set_param(PS_SLOT_HALO_AMOUNT, 0.3f);
   } else if (preset == 2) {
      // Vintage: soft, low threshold, heavy chromatic spread, no streak.
      ps_engine_set_param(PS_SLOT_STREAK_ENABLED, 0.0f);
      ps_engine_set_param(PS_SLOT_FLARE_THRESHOLD, 0.66f);
      ps_engine_set_param(PS_SLOT_FLARE_SATURATION, 1.1f);
      ps_engine_set_param(PS_SLOT_GHOST_AMOUNT, 0.8f);
      ps_engine_set_param(PS_SLOT_GHOST_COUNT, 9.0f);
      ps_engine_set_param(PS_SLOT_GHOST_SIZE, 0.65f);
      ps_engine_set_param(PS_SLOT_GHOST_CA, 0.03f);
      ps_engine_set_param(PS_SLOT_GHOST_DISTORTION, 0.35f);
      ps_engine_set_param(PS_SLOT_GHOST_BLADES, 0.0f);
      flare_set3(PS_SLOT_GHOST_TINT_IN_R, 1.0f, 0.72f, 0.45f);
      flare_set3(PS_SLOT_GHOST_TINT_OUT_R, 0.55f, 0.35f, 0.85f);
      ps_engine_set_param(PS_SLOT_HALO_ENABLED, 1.0f);
      ps_engine_set_param(PS_SLOT_HALO_AMOUNT, 0.55f);
      ps_engine_set_param(PS_SLOT_DIRT_ENABLED, 1.0f);
      ps_engine_set_param(PS_SLOT_DIRT_AMOUNT, 0.35f);
   } else if (preset == 3) {
      // Blockbuster: the loud one. Long cross streak, bright ghosts, post
      // tonemap so it keeps its own highlights instead of being rolled off.
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 2.0f);
      ps_engine_set_param(PS_SLOT_STREAK_LENGTH, 0.55f);
      ps_engine_set_param(PS_SLOT_STREAK_AMOUNT, 1.6f);
      ps_engine_set_param(PS_SLOT_STREAK_SKEW, -12.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ASPECT, 1.4f);
      ps_engine_set_param(PS_SLOT_STREAK_DISPERSION, 0.22f);
      ps_engine_set_param(PS_SLOT_STREAK_QUALITY, 4.0f);
      flare_set3(PS_SLOT_STREAK_COLOR_R, 0.15f, 0.55f, 1.0f);
      ps_engine_set_param(PS_SLOT_GHOST_AMOUNT, 0.9f);
      ps_engine_set_param(PS_SLOT_GHOST_COUNT, 8.0f);
      ps_engine_set_param(PS_SLOT_GHOST_CA, 0.025f);
      ps_engine_set_param(PS_SLOT_FLARE_INTENSITY, 1.3f);
      ps_engine_set_param(PS_SLOT_FLARE_STAGE, 1.0f);
   } else if (preset == 4) {
      // Dirty lens: the flare exists mostly to reveal the grime on the glass.
      ps_engine_set_param(PS_SLOT_STREAK_LENGTH, 0.28f);
      ps_engine_set_param(PS_SLOT_STREAK_AMOUNT, 0.7f);
      ps_engine_set_param(PS_SLOT_GHOST_AMOUNT, 0.45f);
      ps_engine_set_param(PS_SLOT_DIRT_ENABLED, 1.0f);
      ps_engine_set_param(PS_SLOT_DIRT_AMOUNT, 0.85f);
      ps_engine_set_param(PS_SLOT_DIRT_SCALE, 4.5f);
      ps_engine_set_param(PS_SLOT_DIRT_BLEND_MODE, 1.0f);
      ps_engine_set_param(PS_SLOT_DIRT_SOURCE, 2.0f);
      ps_engine_set_param(PS_SLOT_FLARE_THRESHOLD, 0.70f);
   }
}

static ImU32 flare_slot_color(int base_slot, float alpha) {
   float r = slot_value(base_slot + 0);
   float g = slot_value(base_slot + 1);
   float b = slot_value(base_slot + 2);
   float peak = fmaxf(fmaxf(r, g), fmaxf(b, 0.001f));

   if (peak > 1.0f) {
      r /= peak;
      g /= peak;
      b /= peak;
   }

   return ImGui::GetColorU32(ImVec4(r, g, b, alpha));
}

static void flare_swatch(const char *label, int base_slot) {
   float color[3] = {slot_value(base_slot + 0), slot_value(base_slot + 1), slot_value(base_slot + 2)};

   ImGui::PushID(label);
   if (ImGui::ColorEdit3("##swatch", color, ImGuiColorEditFlags_NoInputs | ImGuiColorEditFlags_PickerHueWheel | ImGuiColorEditFlags_HDR | ImGuiColorEditFlags_Float)) {
      for (int channel = 0; channel < 3; channel++) {
         ps_engine_set_param(base_slot + channel, color[channel]);
      }
   }
   ImGui::PopID();

   ImGui::SameLine();
   ImGui::TextUnformatted(label);
}

// The arrangement preview. Ghost i of a source at s lands where the gather
// reads it from, so the position solves uv + (0.5 - uv) * d * i = s, which is
// what puts the chain on the far side of the frame centre.
static void flare_diagram(void) {
   static float source_x = 0.28f;
   static float source_y = 0.30f;

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   float width = ImGui::GetContentRegionAvail().x;
   float height = 150.0f * ps_param_widgets_scale();
   ImVec2 corner = ImVec2(origin.x + width, origin.y + height);
   ImVec2 center = ImVec2(origin.x + width * 0.5f, origin.y + height * 0.5f);

   ImGui::InvisibleButton("flare_diagram", ImVec2(width, height));

   bool hovered = ImGui::IsItemHovered();

   if (ImGui::IsItemActive()) {
      ImVec2 mouse = ImGui::GetIO().MousePos;
      source_x = ImClamp((mouse.x - origin.x) / ImMax(width, 1.0f), 0.02f, 0.98f);
      source_y = ImClamp((mouse.y - origin.y) / ImMax(height, 1.0f), 0.02f, 0.98f);
   }

   draw->AddRectFilled(origin, corner, ImGui::GetColorU32(ImVec4(0.04f, 0.05f, 0.07f, 1.0f)), 4.0f);
   draw->PushClipRect(origin, corner, true);

   draw->AddLine(ImVec2(origin.x, center.y), ImVec2(corner.x, center.y),
                 ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.06f)), 1.0f);
   draw->AddLine(ImVec2(center.x, origin.y), ImVec2(center.x, corner.y),
                 ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.06f)), 1.0f);

   ImVec2 source = ImVec2(origin.x + width * source_x, origin.y + height * source_y);

   if (slot_flag(PS_SLOT_HALO_ENABLED)) {
      float halo_radius = slot_value(PS_SLOT_HALO_RADIUS) * height;
      draw->AddCircle(center, halo_radius, flare_slot_color(PS_SLOT_GHOST_TINT_OUT_R, 0.45f), 48,
                      ImMax(slot_value(PS_SLOT_HALO_THICKNESS) * height * 0.5f, 1.0f));
   }

   if (slot_flag(PS_SLOT_GHOST_ENABLED)) {
      int count = (int)ImClamp(slot_value(PS_SLOT_GHOST_COUNT), 0.0f, 12.0f);
      float dispersal = slot_value(PS_SLOT_GHOST_DISPERSAL);
      float base_size = slot_value(PS_SLOT_GHOST_SIZE);
      float size_falloff = slot_value(PS_SLOT_GHOST_SIZE_FALLOFF);
      float amount = slot_value(PS_SLOT_GHOST_AMOUNT);

      float inner[3] = {slot_value(PS_SLOT_GHOST_TINT_IN_R), slot_value(PS_SLOT_GHOST_TINT_IN_G), slot_value(PS_SLOT_GHOST_TINT_IN_B)};
      float outer[3] = {slot_value(PS_SLOT_GHOST_TINT_OUT_R), slot_value(PS_SLOT_GHOST_TINT_OUT_G), slot_value(PS_SLOT_GHOST_TINT_OUT_B)};
      int blades = (int)ImClamp(slot_value(PS_SLOT_GHOST_BLADES), 0.0f, 9.0f);

      for (int index = 1; index <= count; index++) {
         float scale = 1.0f - dispersal * (float)index;

         if (fabsf(scale) < 0.08f) {
            continue;
         }

         float ghost_x = (source_x - 0.5f * dispersal * (float)index) / scale;
         float ghost_y = (source_y - 0.5f * dispersal * (float)index) / scale;

         ImVec2 position = ImVec2(origin.x + width * ghost_x, origin.y + height * ghost_y);
         float radius = (6.0f + base_size * 18.0f + (float)(index - 1) * size_falloff * 5.0f) * ps_param_widgets_scale() * 0.6f;
         float ramp = count > 1 ? (float)(index - 1) / (float)(count - 1) : 0.0f;

         ImVec4 tint = ImVec4(inner[0] + (outer[0] - inner[0]) * ramp,
                              inner[1] + (outer[1] - inner[1]) * ramp,
                              inner[2] + (outer[2] - inner[2]) * ramp,
                              ImClamp(amount * 0.75f, 0.05f, 0.9f));

         if (blades >= 3) {
            draw->AddNgonFilled(position, radius, ImGui::GetColorU32(tint), blades);
         } else {
            draw->AddCircleFilled(position, radius, ImGui::GetColorU32(tint), 24);
         }
      }
   }

   if (slot_flag(PS_SLOT_STREAK_ENABLED)) {
      int blades = (int)ImClamp(slot_value(PS_SLOT_STREAK_BLADES), 1.0f, 6.0f);
      float length = slot_value(PS_SLOT_STREAK_LENGTH) * height * 3.0f;
      float squeeze = slot_value(PS_SLOT_STREAK_ASPECT);
      float angle_base = slot_value(PS_SLOT_STREAK_ANGLE);
      float skew = slot_value(PS_SLOT_STREAK_SKEW);
      bool one_sided = slot_flag(PS_SLOT_STREAK_SYMMETRY);
      ImU32 tint = flare_slot_color(PS_SLOT_STREAK_COLOR_R, ImClamp(slot_value(PS_SLOT_STREAK_AMOUNT) * 0.5f, 0.1f, 0.9f));

      for (int blade = 0; blade < blades; blade++) {
         float angle = (angle_base + (180.0f / (float)blades) * (float)blade + skew * (float)blade) * 0.0174532925f;
         ImVec2 direction = ImVec2(cosf(angle) * squeeze, -sinf(angle));
         ImVec2 tip = ImVec2(source.x + direction.x * length, source.y + direction.y * length);
         ImVec2 tail = one_sided ? source : ImVec2(source.x - direction.x * length, source.y - direction.y * length);

         draw->AddLine(tail, tip, tint, 2.0f * ps_param_widgets_scale());
      }
   }

   draw->AddCircleFilled(source, 4.0f * ps_param_widgets_scale(), ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 1.0f)), 16);
   draw->PopClipRect();
   draw->AddRect(origin, corner, ImGui::GetColorU32(ImGuiCol_Border), 4.0f);

   if (hovered) {
      ImGui::SetTooltip("Drag to move the imagined light source. Preview only - it changes nothing in the scene");
   }
}

// A dial rather than a slider: blade angle is a direction, and a direction is
// read faster from a spoke than from a number.
static void flare_angle_dial(void) {
   ImDrawList *draw = ImGui::GetWindowDrawList();
   float size = 74.0f * ps_param_widgets_scale();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 center = ImVec2(origin.x + size * 0.5f, origin.y + size * 0.5f);
   float radius = size * 0.42f;

   ImGui::InvisibleButton("flare_angle_dial", ImVec2(size, size));

   if (ImGui::IsItemActive()) {
      ImVec2 mouse = ImGui::GetIO().MousePos;
      float angle = atan2f(center.y - mouse.y, mouse.x - center.x) / 0.0174532925f;

      if (angle < 0.0f) {
         angle += 180.0f;
      }
      if (angle >= 180.0f) {
         angle -= 180.0f;
      }

      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, angle);
   }

   if (ImGui::IsItemHovered() && ImGui::IsMouseClicked(ImGuiMouseButton_Right)) {
      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, ps_params_default_slot(PS_SLOT_STREAK_ANGLE));
   }

   draw->AddCircleFilled(center, radius + 3.0f, ImGui::GetColorU32(ImVec4(0.06f, 0.07f, 0.09f, 1.0f)), 32);
   draw->AddCircle(center, radius + 3.0f, ImGui::GetColorU32(ImGuiCol_Border), 32, 1.0f);

   int blades = (int)ImClamp(slot_value(PS_SLOT_STREAK_BLADES), 1.0f, 6.0f);
   float angle_base = slot_value(PS_SLOT_STREAK_ANGLE);
   float skew = slot_value(PS_SLOT_STREAK_SKEW);
   ImU32 tint = flare_slot_color(PS_SLOT_STREAK_COLOR_R, 0.95f);

   for (int blade = 0; blade < blades; blade++) {
      float angle = (angle_base + (180.0f / (float)blades) * (float)blade + skew * (float)blade) * 0.0174532925f;
      ImVec2 direction = ImVec2(cosf(angle), -sinf(angle));
      ImVec2 tip = ImVec2(center.x + direction.x * radius, center.y + direction.y * radius);
      ImVec2 tail = slot_flag(PS_SLOT_STREAK_SYMMETRY)
         ? center
         : ImVec2(center.x - direction.x * radius, center.y - direction.y * radius);

      draw->AddLine(tail, tip, tint, 2.0f * ps_param_widgets_scale());
   }

   ImGui::SameLine();

   ImGui::BeginGroup();
   slot_slider("Angle##flare", PS_SLOT_STREAK_ANGLE, 0.0f, 180.0f, "%.0f deg");
   slot_slider("Blade skew##flare", PS_SLOT_STREAK_SKEW, -45.0f, 45.0f, "%.0f deg");
   ImGui::EndGroup();
}

static void flare_gradient_strip(void) {
   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   float width = ImGui::GetContentRegionAvail().x;
   float height = 14.0f * ps_param_widgets_scale();
   ImVec2 corner = ImVec2(origin.x + width, origin.y + height);

   ImU32 inner = flare_slot_color(PS_SLOT_GHOST_TINT_IN_R, 1.0f);
   ImU32 outer = flare_slot_color(PS_SLOT_GHOST_TINT_OUT_R, 1.0f);

   draw->AddRectFilledMultiColor(origin, corner, inner, outer, outer, inner);
   draw->AddRect(origin, corner, ImGui::GetColorU32(ImGuiCol_Border));

   ImGui::Dummy(ImVec2(width, height));
}

// The eight familiar Flair types, written into the live sliders rather than
// stored as a mode: picking a shape is a starting point, not a lock.
static void flare_shape_row(void) {
   static const char *shapes[] = {"Anamorphic", "Cross +", "Cross x", "Star 6"};
   int shape = preset_row("flare_shapes", shapes, 4);

   if (shape >= 0) {
      ps_engine_set_param(PS_SLOT_STREAK_ENABLED, 1.0f);
      ps_engine_set_param(PS_SLOT_STREAK_SKEW, 0.0f);
      ps_engine_set_param(PS_SLOT_STREAK_SYMMETRY, 0.0f);
   }

   if (shape == 0) {
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 1.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, 0.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ASPECT, 1.6f);
   } else if (shape == 1) {
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 2.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, 0.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ASPECT, 1.0f);
   } else if (shape == 2) {
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 2.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, 45.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ASPECT, 1.0f);
   } else if (shape == 3) {
      ps_engine_set_param(PS_SLOT_STREAK_BLADES, 3.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ANGLE, 15.0f);
      ps_engine_set_param(PS_SLOT_STREAK_ASPECT, 1.0f);
   }
}

static void flare_split_row(void) {
   bool split_on = slot_value(PS_SLOT_FLARE_DEBUG_VIEW) > 6.5f;

   if (ps_md_checkbox("Split preview##flare", &split_on)) {
      ps_engine_set_param(PS_SLOT_FLARE_DEBUG_VIEW, split_on ? 7.0f : 0.0f);
   }

   if (!split_on) {
      ImGui::BeginDisabled();
   }

   slot_slider("Split position##flare", PS_SLOT_FLARE_SPLIT_POS, 0.0f, 1.0f, "%.2f");

   if (!split_on) {
      ImGui::EndDisabled();
   }

   ImGui::TextDisabled("Left of the seam carries the flare, right is the same frame without it");
}

static void ps_overlay_window_flare(bool *open) {
   if (!begin_advanced_window("Lens flare advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("flare_advanced")) {
      if (ImGui::BeginTabItem("Quality##flare")) {
         slot_render_scale_combo("Render scale##flare", PS_SLOT_FLARE_RENDER_SCALE);
         ImGui::TextDisabled("A flare is low frequency, so a quarter-res chain costs least and looks the same");
         slot_slider_int("Streak passes##flare", PS_SLOT_STREAK_QUALITY, 1, 4);
         ImGui::TextDisabled("Each pass strides four times further, so three reach 48 steps for twelve taps");
         slot_slider("Streak softness##flare", PS_SLOT_STREAK_SOFTNESS, 0.0f, 1.0f, "%.2f");
         slot_slider("Streak falloff##flare", PS_SLOT_STREAK_ATTENUATION, 0.5f, 0.99f, "%.3f");
         slot_slider("Streak curve##flare", PS_SLOT_STREAK_CURVE, 0.5f, 2.0f, "%.2f");
         slot_slider("Anamorphic squeeze##flare", PS_SLOT_STREAK_ASPECT, 0.25f, 3.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Masking##flare")) {
         slot_slider("Edge fade##flare", PS_SLOT_FLARE_EDGE_FADE, 0.0f, 1.0f, "%.2f");
         slot_slider("Localization##flare", PS_SLOT_FLARE_LOCALIZATION, -1.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Positive keeps flares to sources near the centre, negative to sources at the edge");

         bool depth_ready = slot_value(PS_SLOT_DEPTH_VALID) > 0.5f;

         if (!depth_ready) {
            ImGui::TextDisabled("Depth is unavailable here, so these apply once you are in a game");
            ImGui::BeginDisabled();
         }

         slot_checkbox("Use depth##flare", PS_SLOT_FLARE_DEPTH_MASK);
         slot_slider("Sky mask##flare", PS_SLOT_FLARE_SKY_MASK, 0.0f, 1.0f, "%.2f");
         slot_slider("Distance fade##flare", PS_SLOT_FLARE_DEPTH_FADE, 0.0f, 1.0f, "%.2f");

         if (!depth_ready) {
            ImGui::EndDisabled();
         }

         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Blending##flare")) {
         static const char *stages[] = {"Before tonemap (add)", "After tonemap (screen)"};
         slot_combo("Stage##flare", PS_SLOT_FLARE_STAGE, stages, 2);
         ImGui::TextDisabled("Before the tonemap the curve rolls the flare off, which is what stops it clipping flat");

         slot_slider("Max brightness##flare", PS_SLOT_FLARE_CLAMP_MAX, 0.5f, 32.0f, "%.1f");
         slot_slider("Temporal smoothing##flare", PS_SLOT_FLARE_TEMPORAL, 0.0f, 0.9f, "%.2f");
         ImGui::TextDisabled("Raise only if the source shimmers - threshold and max brightness fix it more cheaply");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Dirt##flare")) {
         slot_checkbox("Lens dirt##flareadv", PS_SLOT_DIRT_ENABLED);

         static const char *styles[] = {"Smudge", "Wipe streaks", "Dust specks"};
         slot_combo("Pattern##flare", PS_SLOT_DIRT_SOURCE, styles, 3);

         static const char *modes[] = {"Modulate", "Boost", "Screen"};
         slot_combo("Blend##flaredirt", PS_SLOT_DIRT_BLEND_MODE, modes, 3);

         slot_slider("Amount##flaredirt", PS_SLOT_DIRT_AMOUNT, 0.0f, 1.0f, "%.2f");
         slot_slider("Scale##flaredirt", PS_SLOT_DIRT_SCALE, 0.5f, 12.0f, "%.2f");
         slot_slider("Contrast##flaredirt", PS_SLOT_DIRT_CONTRAST, 0.25f, 4.0f, "%.2f");
         slot_slider("Softness##flaredirt", PS_SLOT_DIRT_SOFTNESS, 0.0f, 1.0f, "%.2f");
         slot_slider("Rotation##flaredirt", PS_SLOT_DIRT_ROTATION, 0.0f, 180.0f, "%.0f deg");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##flare")) {
         static const char *debug_views[] = {"Off", "Flare only", "Bright source", "Streak only",
                                             "Ghosts and halo", "Dirt mask", "Source mask", "Split screen"};
         slot_combo("Debug view##flare", PS_SLOT_FLARE_DEBUG_VIEW, debug_views, 8);
         slot_slider("Split position##flaredbg", PS_SLOT_FLARE_SPLIT_POS, 0.0f, 1.0f, "%.2f");
         ImGui::TextDisabled("Any view but Off turns sharpening off, since it would run an edge operator on a diagnostic");
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_flare_draw(void) {
   static bool advanced_open = false;

   bool flare_on = feature_header_row("Lens flare", PS_SLOT_FLARE_ENABLED,
                                      "Lens flare advanced", &advanced_open, flare_reset_defaults);

   ps_overlay_window_flare(&advanced_open);

   if (!flare_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##flare")) {
      static const char *presets[] = {"Anamorphic", "Cinematic star", "Vintage", "Blockbuster", "Dirty lens"};
      int preset = preset_row("flare_presets", presets, 5);

      if (preset >= 0) {
         flare_apply_preset(preset);
      }
   }

   if (section_header("Arrangement##flare")) {
      flare_diagram();
   }

   if (section_header("Source##flare")) {
      slot_slider("Intensity##flare", PS_SLOT_FLARE_INTENSITY, 0.0f, 4.0f, "%.2f");
      slot_slider("Threshold##flare", PS_SLOT_FLARE_THRESHOLD, 0.10f, 1.20f, "%.2f");
      slot_slider("Saturation##flare", PS_SLOT_FLARE_SATURATION, 0.0f, 4.0f, "%.2f");

      float adapted_ev = slot_value(PS_SLOT_AE_CURRENT_EV);

      if (slot_flag(PS_SLOT_AE_ENABLED)) {
         ImGui::TextDisabled("Metered against the adapted image, currently %+.2f EV", adapted_ev);
      } else {
         ImGui::TextDisabled("Sources brighter than the threshold flare; nothing else does");
      }

      ImGui::TextDisabled("Threshold is linear, and the scene tops out at 1.00 - only auto exposure lifts it past that");
      ImGui::TextDisabled("Seeing nothing? Set Debug view to Bright source - black means nothing passes");
   }

   if (section_header("Streak##flare")) {
      slot_checkbox("Streak##flaremain", PS_SLOT_STREAK_ENABLED);
      flare_shape_row();
      slot_slider("Amount##flarestreak", PS_SLOT_STREAK_AMOUNT, 0.0f, 4.0f, "%.2f");
      slot_slider("Length##flarestreak", PS_SLOT_STREAK_LENGTH, 0.0f, 1.0f, "%.2f");
      slot_slider_int("Blades##flarestreak", PS_SLOT_STREAK_BLADES, 1, 6);
      flare_angle_dial();
      slot_checkbox("One sided##flarestreak", PS_SLOT_STREAK_SYMMETRY);
      slot_slider("Dispersion##flarestreak", PS_SLOT_STREAK_DISPERSION, 0.0f, 0.5f, "%.3f");
      flare_swatch("Streak colour", PS_SLOT_STREAK_COLOR_R);
   }

   if (section_header("Ghosts##flare")) {
      slot_checkbox("Ghosts##flaremain", PS_SLOT_GHOST_ENABLED);
      slot_slider("Amount##flareghost", PS_SLOT_GHOST_AMOUNT, 0.0f, 3.0f, "%.2f");
      slot_slider_int("Count##flareghost", PS_SLOT_GHOST_COUNT, 0, 12);
      slot_slider("Spacing##flareghost", PS_SLOT_GHOST_DISPERSAL, 0.02f, 1.0f, "%.3f");
      slot_slider("Size##flareghost", PS_SLOT_GHOST_SIZE, 0.0f, 1.0f, "%.2f");
      slot_slider("Size ramp##flareghost", PS_SLOT_GHOST_SIZE_FALLOFF, 0.0f, 1.0f, "%.2f");
      slot_slider_int("Aperture blades##flareghost", PS_SLOT_GHOST_BLADES, 0, 9);
      slot_slider("Chromatic split##flareghost", PS_SLOT_GHOST_CA, 0.0f, 0.06f, "%.3f");
      slot_slider("Distortion##flareghost", PS_SLOT_GHOST_DISTORTION, -1.0f, 1.0f, "%.2f");
      slot_slider("Edge softness##flareghost", PS_SLOT_GHOST_SOFTNESS, 0.0f, 1.0f, "%.2f");

      flare_swatch("Inner tint", PS_SLOT_GHOST_TINT_IN_R);
      ImGui::SameLine();
      flare_swatch("Outer tint", PS_SLOT_GHOST_TINT_OUT_R);
      flare_gradient_strip();
   }

   if (section_header("Halo##flare")) {
      slot_checkbox("Halo##flaremain", PS_SLOT_HALO_ENABLED);
      slot_slider("Amount##flarehalo", PS_SLOT_HALO_AMOUNT, 0.0f, 2.0f, "%.2f");
      slot_slider("Radius##flarehalo", PS_SLOT_HALO_RADIUS, 0.05f, 0.9f, "%.2f");
      slot_slider("Thickness##flarehalo", PS_SLOT_HALO_THICKNESS, 0.01f, 0.5f, "%.2f");
      slot_slider("Chromatic split##flarehalo", PS_SLOT_HALO_CA, 0.0f, 0.1f, "%.3f");
      slot_slider("Distortion##flarehalo", PS_SLOT_HALO_DISTORTION, -1.0f, 1.0f, "%.2f");
      slot_slider("Softness##flarehalo", PS_SLOT_HALO_SOFTNESS, 0.0f, 1.0f, "%.2f");
      slot_slider("Tint shift##flarehalo", PS_SLOT_HALO_TINT_SHIFT, -1.0f, 1.0f, "%.2f");
   }

   if (section_header("Lens dirt##flare")) {
      slot_checkbox("Lens dirt##flaremain", PS_SLOT_DIRT_ENABLED);
      slot_slider("Amount##flaredirtmain", PS_SLOT_DIRT_AMOUNT, 0.0f, 1.0f, "%.2f");
      slot_slider("Scale##flaredirtmain", PS_SLOT_DIRT_SCALE, 0.5f, 12.0f, "%.2f");
      ImGui::TextDisabled("Pattern, blend and shaping live in the advanced window");
   }

   if (section_header("Compare##flare")) {
      flare_split_row();
   }

   if (!flare_on) {
      ImGui::EndDisabled();
   }
}
