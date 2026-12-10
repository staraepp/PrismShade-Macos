#include "PSOverlayShell.h"

#include <algorithm>
#include <cfloat>
#include <cmath>

#include "PSMaterialTheme.h"
#include "PSMaterialWidgets.h"
#include "PSOverlayIcons.h"
#include "PSOverlayTheme.h"

namespace {

constexpr float kRailFonts = 9.8f;
constexpr float kCompactRailFonts = 3.6f;
constexpr float kCompactBelowFonts = 30.0f;
constexpr float kNavHeightFonts = 2.3f;
constexpr float kCornerFonts = 0.5f;
constexpr float kPi = 3.14159265f;
constexpr float kMarkTurnRadians = 13.0f * kPi / 180.0f;

constexpr int kCornerSegments = 6;
constexpr int kOutlinePoints = 4 * (kCornerSegments + 1);

const PSShellSurface *g_active_surface = nullptr;

ImVec4 tone_window(int tone) {
   if (tone == PS_SHELL_TONE_MIDNIGHT) {
      return ImVec4(0.055f, 0.071f, 0.122f, 1.0f);
   }

   if (tone == PS_SHELL_TONE_BLACK) {
      return ImVec4(0.024f, 0.026f, 0.031f, 1.0f);
   }

   return ImVec4(0.082f, 0.086f, 0.098f, 1.0f);
}

// Negative amounts scale the colour toward black, positive ones mix it toward white.
ImVec4 shifted(const ImVec4 &color, float amount) {
   if (amount < 0.0f) {
      float keep = 1.0f + amount;

      return ImVec4(color.x * keep, color.y * keep, color.z * keep, color.w);
   }

   return ImVec4(color.x + (1.0f - color.x) * amount, color.y + (1.0f - color.y) * amount,
                 color.z + (1.0f - color.z) * amount, color.w);
}

ImVec4 with_alpha(const ImVec4 &color, float alpha) {
   return ImVec4(color.x, color.y, color.z, alpha);
}

ImVec4 mixed(const ImVec4 &from, const ImVec4 &to, float amount) {
   return ImVec4(from.x + (to.x - from.x) * amount, from.y + (to.y - from.y) * amount,
                 from.z + (to.z - from.z) * amount, from.w + (to.w - from.w) * amount);
}

bool is_dark(const ImVec4 &color) {
   return 0.2126f * color.x + 0.7152f * color.y + 0.0722f * color.z < 0.5f;
}

PSShellSurface surface_around(const ImVec4 &window, bool recolours_window) {
   bool dark = is_dark(window);

   PSShellSurface surface;
   surface.window = window;
   surface.sidebar = shifted(window, dark ? -0.30f : -0.06f);
   surface.card = shifted(window, dark ? 0.045f : -0.035f);
   surface.frame = shifted(window, dark ? 0.085f : -0.07f);
   surface.popup = with_alpha(shifted(window, dark ? 0.06f : 0.0f), 0.98f);
   surface.border = dark ? ImVec4(1.0f, 1.0f, 1.0f, 0.075f) : ImVec4(0.0f, 0.0f, 0.0f, 0.11f);
   surface.recolours_window = recolours_window;

   return surface;
}

float stroke_width(float font) {
   return std::max(1.4f, font * 0.11f);
}

// A rounded square turned about its centre, as a clockwise polygon.
void rounded_square(ImVec2 centre, float half, float radius, float turn, ImVec2 *points) {
   float inner = half - radius;
   float cosine = std::cos(turn);
   float sine = std::sin(turn);

   const ImVec2 corners[4] = {ImVec2(inner, inner), ImVec2(-inner, inner), ImVec2(-inner, -inner),
                              ImVec2(inner, -inner)};
   int index = 0;

   for (int corner = 0; corner < 4; corner += 1) {
      for (int step = 0; step <= kCornerSegments; step += 1) {
         float degrees = static_cast<float>(corner) * 90.0f
            + 90.0f * static_cast<float>(step) / static_cast<float>(kCornerSegments);
         float angle = degrees * kPi / 180.0f;
         float x = corners[corner].x + radius * std::cos(angle);
         float y = corners[corner].y + radius * std::sin(angle);

         points[index] = ImVec2(centre.x + x * cosine - y * sine, centre.y + x * sine + y * cosine);
         index += 1;
      }
   }
}

// The logo: the blue tile, the glass tile turned on it, and the core.
void draw_mark(ImDrawList *draw, ImVec2 centre, float half, const ImVec4 &accent) {
   ImVec2 points[kOutlinePoints];

   rounded_square(centre, half, half * 0.42f, 0.0f, points);
   draw->AddConvexPolyFilled(points, kOutlinePoints, ImGui::GetColorU32(shifted(accent, -0.18f)));

   rounded_square(centre, half * 0.58f, half * 0.2f, kMarkTurnRadians, points);
   draw->AddConvexPolyFilled(points, kOutlinePoints,
                             ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.16f)));
   draw->AddPolyline(points, kOutlinePoints, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.92f)),
                     ImDrawFlags_Closed, std::max(1.5f, half * 0.1f));

   rounded_square(centre, half * 0.17f, half * 0.06f, kMarkTurnRadians, points);
   draw->AddConvexPolyFilled(points, kOutlinePoints,
                             ImGui::GetColorU32(ImVec4(0.86f, 0.91f, 1.0f, 0.95f)));
}

void draw_icon(ImDrawList *draw, PSShellIcon icon, ImVec2 centre, float half, ImU32 colour,
               ImU32 record_colour) {
   float line = stroke_width(half * 2.0f);

   if (icon == PSShellIcon::home) {
      draw->AddTriangle(ImVec2(centre.x, centre.y - half),
                        ImVec2(centre.x - half * 1.1f, centre.y - half * 0.05f),
                        ImVec2(centre.x + half * 1.1f, centre.y - half * 0.05f), colour, line);
      draw->AddRect(ImVec2(centre.x - half * 0.72f, centre.y - half * 0.05f),
                    ImVec2(centre.x + half * 0.72f, centre.y + half * 0.95f), colour, 0.0f, 0, line);
      draw->AddRectFilled(ImVec2(centre.x - half * 0.2f, centre.y + half * 0.4f),
                          ImVec2(centre.x + half * 0.2f, centre.y + half * 0.95f), colour);
   } else if (icon == PSShellIcon::settings) {
      const float knob_at[3] = {-0.35f, 0.4f, -0.1f};

      for (int row = 0; row < 3; row += 1) {
         float y = centre.y + (static_cast<float>(row) - 1.0f) * half * 0.66f;

         draw->AddLine(ImVec2(centre.x - half, y), ImVec2(centre.x + half, y), colour, line);
         draw->AddCircleFilled(ImVec2(centre.x + knob_at[row] * half, y), half * 0.26f, colour);
      }
   } else if (icon == PSShellIcon::about) {
      draw->AddCircle(centre, half, colour, 0, line);
      draw->AddCircleFilled(ImVec2(centre.x, centre.y - half * 0.42f),
                            std::max(1.2f, half * 0.12f), colour);
      draw->AddLine(ImVec2(centre.x, centre.y - half * 0.1f),
                    ImVec2(centre.x, centre.y + half * 0.52f), colour, line);
   } else if (icon == PSShellIcon::record) {
      draw->AddCircleFilled(centre, half * 0.7f, record_colour);
   } else {
      float side = half * 0.62f;

      draw->AddRectFilled(ImVec2(centre.x - side, centre.y - side),
                          ImVec2(centre.x + side, centre.y + side), record_colour, side * 0.25f);
   }
}

ImVec4 light_colour(PSShellLight light) {
   const PSOverlayPalette &palette = ps_theme_palette();

   if (light == PSShellLight::on) {
      return palette.success;
   }

   if (light == PSShellLight::loading) {
      return palette.warning;
   }

   if (light == PSShellLight::idle) {
      return palette.accent;
   }

   if (light == PSShellLight::fault) {
      return palette.danger;
   }

   return palette.text_disabled;
}

std::string effects_text(size_t count) {
   return std::to_string(count) + (count == 1 ? " effect" : " effects");
}

struct Swatch {
   const char *name;
   float red;
   float green;
   float blue;
};

// The first is the overlay's own blue: choosing it clears the accent instead of setting one.
constexpr Swatch kSwatches[] = {
   {"Blue", 0.392157f, 0.588235f, 0.941176f}, {"Sky", 0.220f, 0.741f, 0.973f},
   {"Violet", 0.545f, 0.486f, 0.965f},        {"Rose", 0.957f, 0.447f, 0.714f},
   {"Mint", 0.204f, 0.827f, 0.600f},          {"Amber", 0.961f, 0.647f, 0.141f},
};

bool near_colour(const float *colour, const Swatch &swatch) {
   return std::fabs(colour[0] - swatch.red) < 0.01f && std::fabs(colour[1] - swatch.green) < 0.01f
      && std::fabs(colour[2] - swatch.blue) < 0.01f;
}

// The Material 3 shell: the same pieces drawn from the colour scheme, in dp.

PSShellSurface material_surface() {
   const PSMaterialRoles &role = ps_material_roles();
   float opacity = ImGui::GetStyle().Colors[ImGuiCol_WindowBg].w;

   PSShellSurface surface;
   surface.window = with_alpha(role.surface, opacity);
   surface.sidebar = with_alpha(role.surface_container_low, opacity);
   surface.card = with_alpha(role.surface_container, opacity);
   surface.frame = role.surface_container_highest;
   surface.popup = role.surface_container_high;
   surface.border = with_alpha(role.outline_variant, 0.0f);
   surface.recolours_window = false;

   return surface;
}

const char *material_icon_glyph(PSShellIcon icon) {
   if (icon == PSShellIcon::home) {
      return PS_ICON_HOME;
   }

   if (icon == PSShellIcon::settings) {
      return PS_ICON_SETTINGS;
   }

   if (icon == PSShellIcon::about) {
      return PS_ICON_INFO;
   }

   if (icon == PSShellIcon::legacy) {
      return PS_ICON_EFFECTS;
   }

   if (icon == PSShellIcon::statistics) {
      return PS_ICON_CHART;
   }

   if (icon == PSShellIcon::log) {
      return PS_ICON_LOG;
   }

   if (icon == PSShellIcon::record) {
      return PS_ICON_RECORD;
   }

   return PS_ICON_STOP;
}

void draw_material_mark(ImDrawList *draw, ImVec2 centre, float half) {
   const PSMaterialRoles &role = ps_material_roles();
   ImVec2 points[kOutlinePoints];

   rounded_square(centre, half, half * 0.42f, 0.0f, points);
   draw->AddConvexPolyFilled(points, kOutlinePoints, ImGui::GetColorU32(role.primary));

   rounded_square(centre, half * 0.58f, half * 0.2f, kMarkTurnRadians, points);
   draw->AddPolyline(points, kOutlinePoints, ImGui::GetColorU32(role.on_primary), ImDrawFlags_Closed,
                     std::max(1.5f, half * 0.1f));

   rounded_square(centre, half * 0.17f, half * 0.06f, kMarkTurnRadians, points);
   draw->AddConvexPolyFilled(points, kOutlinePoints, ImGui::GetColorU32(role.on_primary));
}

bool material_nav_button(const char *id, const char *label, PSShellIcon icon, bool selected, bool compact) {
   const PSMaterialRoles &role = ps_material_roles();
   float width = ImGui::GetContentRegionAvail().x;
   float height = compact ? ps_dp(64.0f) : ps_dp(48.0f);

   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, ImVec2(width, height));
   bool hovered = ImGui::IsItemHovered();
   bool held = ImGui::IsItemActive();

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec4 content = selected ? role.on_secondary_container : role.on_surface_variant;
   ImVec4 layer = ps_material_alpha(role.on_surface, held ? kPSStatePressed : (hovered ? kPSStateHover : 0.0f));

   // The icon of the record row is the one colour that is not the scheme's: it says recording.
   bool is_record = icon == PSShellIcon::record || icon == PSShellIcon::stop;
   ImVec4 icon_colour = is_record ? role.error : content;

   if (compact) {
      ImVec2 pill_min = ImVec2(origin.x + (width - ps_dp(56.0f)) * 0.5f, origin.y + ps_dp(4.0f));
      ImVec2 pill_max = ImVec2(pill_min.x + ps_dp(56.0f), pill_min.y + ps_dp(32.0f));

      if (selected) {
         draw->AddRectFilled(pill_min, pill_max, ImGui::GetColorU32(role.secondary_container), ps_dp(16.0f));
      }

      draw->AddRectFilled(pill_min, pill_max, ImGui::GetColorU32(layer), ps_dp(16.0f));
      ps_md_draw_icon(draw, material_icon_glyph(icon), ImVec2((pill_min.x + pill_max.x) * 0.5f, (pill_min.y + pill_max.y) * 0.5f),
                      24.0f, ImGui::GetColorU32(icon_colour));

      ImFont *font = ps_material_medium_font();
      float size = ImGui::GetFontSize() * 0.75f;
      ImVec2 extent = font->CalcTextSizeA(size, FLT_MAX, 0.0f, label);

      draw->AddText(font, size, ImVec2(origin.x + (width - extent.x) * 0.5f, pill_max.y + ps_dp(4.0f)),
                    ImGui::GetColorU32(selected ? role.on_surface : role.on_surface_variant), label);

      return pressed;
   }

   ImVec2 maximum = ImVec2(origin.x + width, origin.y + height);

   if (selected) {
      draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(role.secondary_container), height * 0.5f);
   }

   draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(layer), height * 0.5f);
   ps_md_draw_icon(draw, material_icon_glyph(icon), ImVec2(origin.x + ps_dp(28.0f), origin.y + height * 0.5f), 24.0f,
                   ImGui::GetColorU32(icon_colour));

   ImFont *font = ps_material_medium_font();
   float size = ImGui::GetFontSize();

   draw->AddText(font, size, ImVec2(origin.x + ps_dp(52.0f), origin.y + (height - size) * 0.5f),
                 ImGui::GetColorU32(content), label);

   return pressed;
}

float material_chip_height(bool compact) {
   return compact ? ps_dp(48.0f) : ps_dp(56.0f);
}

void draw_material_status_chip(const PSShellStatus &status, bool compact) {
   const PSMaterialRoles &role = ps_material_roles();
   float font = ImGui::GetFontSize();
   float width = ImGui::GetContentRegionAvail().x;
   float height = material_chip_height(compact);

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 maximum = ImVec2(origin.x + width, origin.y + height);

   ImGui::InvisibleButton("##status", ImVec2(width, height));

   if (ImGui::IsItemHovered()) {
      std::string tip = compact ? status.label + ": " + status.detail : status.tooltip;

      if (!status.tooltip.empty() && compact) {
         tip += ". " + status.tooltip;
      }

      if (!tip.empty()) {
         ImGui::SetTooltip("%s", tip.c_str());
      }
   }

   ImDrawList *draw = ImGui::GetWindowDrawList();

   draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(role.surface_container_high), ps_dp(16.0f));

   ImVec4 light = light_colour(status.light);
   ImVec2 dot = ImVec2(origin.x + (compact ? width * 0.5f : ps_dp(20.0f)), origin.y + height * 0.5f);

   draw->AddCircleFilled(dot, font * 0.28f, ImGui::GetColorU32(light));

   if (compact) {
      return;
   }

   float text_x = origin.x + ps_dp(36.0f);

   draw->AddText(ps_material_medium_font(), font, ImVec2(text_x, origin.y + height * 0.5f - font * 1.05f),
                 ImGui::GetColorU32(role.on_surface), status.label.c_str());
   draw->AddText(ImGui::GetFont(), font * 0.8f, ImVec2(text_x, origin.y + height * 0.5f + font * 0.1f),
                 ImGui::GetColorU32(role.on_surface_variant), status.detail.c_str());
}

void draw_material_header(const char *title, const char *subtitle) {
   const PSMaterialRoles &role = ps_material_roles();
   float width = ImGui::GetContentRegionAvail().x;

   ImGui::PushFont(ps_material_headline_font());
   ImGui::PushStyleColor(ImGuiCol_Text, role.on_surface);
   ImGui::TextUnformatted(title);
   ImGui::PopStyleColor();
   ImGui::PopFont();

   ImGui::PushStyleColor(ImGuiCol_Text, role.on_surface_variant);
   ImGui::PushTextWrapPos(ImGui::GetCursorPosX() + width);
   ImGui::TextUnformatted(subtitle);
   ImGui::PopTextWrapPos();
   ImGui::PopStyleColor();

   ImGui::Dummy(ImVec2(0.0f, ps_dp(8.0f)));
}

float material_switch_row_height(bool has_hint) {
   return has_hint ? ps_dp(64.0f) : ps_dp(48.0f);
}

bool draw_material_switch_row(const char *id, const char *label, const char *hint, bool *value) {
   const PSMaterialRoles &role = ps_material_roles();
   float font = ImGui::GetFontSize();
   bool has_hint = hint != nullptr && hint[0] != '\0';
   float width = ImGui::GetContentRegionAvail().x;
   float height = material_switch_row_height(has_hint);

   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, ImVec2(width, height));

   if (pressed) {
      *value = !*value;
   }

   ImGuiStorage *storage = ImGui::GetStateStorage();
   ImGuiID item = ImGui::GetItemID();
   float target = *value ? 1.0f : 0.0f;
   float shown = storage->GetFloat(item, target);

   shown += (target - shown) * std::min(1.0f, ImGui::GetIO().DeltaTime * 16.0f);
   shown = std::fabs(target - shown) < 0.01f ? target : shown;
   storage->SetFloat(item, shown);

   ImDrawList *draw = ImGui::GetWindowDrawList();
   bool hovered = ImGui::IsItemHovered();

   if (hovered) {
      draw->AddRectFilled(origin, ImVec2(origin.x + width, origin.y + height),
                          ImGui::GetColorU32(ps_material_alpha(role.on_surface, kPSStateHover * 0.5f)), ps_dp(12.0f));
   }

   float label_y = has_hint ? origin.y + height * 0.5f - font * 1.1f : origin.y + (height - font) * 0.5f;

   draw->AddText(ImVec2(origin.x + ps_dp(4.0f), label_y), ImGui::GetColorU32(role.on_surface), label);

   if (has_hint) {
      draw->AddText(ImGui::GetFont(), font * 0.85f, ImVec2(origin.x + ps_dp(4.0f), label_y + font * 1.25f),
                    ImGui::GetColorU32(role.on_surface_variant), hint);
   }

   ps_md_draw_switch(draw, ImVec2(origin.x + width - ps_md_switch_width() - ps_dp(4.0f), origin.y + (height - ps_md_switch_height()) * 0.5f),
                     shown, hovered, ImGui::IsItemActive());

   return pressed;
}

PSShellLookChange draw_material_look_card(PSOverlayPrefs *prefs) {
   const PSMaterialRoles &role = ps_material_roles();
   float font = ImGui::GetFontSize();
   ImGuiStyle &style = ImGui::GetStyle();
   PSShellLookChange change;

   if (!ps_shell_card_begin("##look", ImVec2(-FLT_MIN, 0.0f))) {
      ps_shell_card_end();

      return change;
   }

   ps_md_push_label_font();
   ImGui::TextUnformatted("Look");
   ps_md_pop_label_font();

   ImGui::PushStyleColor(ImGuiCol_Text, role.on_surface_variant);
   ImGui::TextUnformatted("Accent");
   ImGui::PopStyleColor();

   float diameter = ps_dp(40.0f);
   ImDrawList *draw = ImGui::GetWindowDrawList();

   for (size_t index = 0; index < IM_ARRAYSIZE(kSwatches); index += 1) {
      const Swatch &swatch = kSwatches[index];
      bool is_default = index == 0;
      bool selected = is_default ? !prefs->accent_enabled
                                 : prefs->accent_enabled && near_colour(prefs->accent_color, swatch);
      ImVec4 colour = ImVec4(swatch.red, swatch.green, swatch.blue, 1.0f);

      ImGui::PushID(static_cast<int>(index));

      ImVec2 origin = ImGui::GetCursorScreenPos();
      bool pressed = ImGui::InvisibleButton("##swatch", ImVec2(diameter, diameter));
      ImVec2 centre = ImVec2(origin.x + diameter * 0.5f, origin.y + diameter * 0.5f);

      if (pressed) {
         prefs->accent_enabled = !is_default;

         if (!is_default) {
            prefs->accent_color[0] = swatch.red;
            prefs->accent_color[1] = swatch.green;
            prefs->accent_color[2] = swatch.blue;
         }

         change.apply = true;
         change.save = true;
      }

      float radius = diameter * 0.5f - ps_dp(4.0f);

      if (ImGui::IsItemHovered()) {
         draw->AddCircleFilled(centre, diameter * 0.5f, ImGui::GetColorU32(ps_material_alpha(role.on_surface, kPSStateHover)));
      }

      draw->AddCircleFilled(centre, radius, ImGui::GetColorU32(colour));

      if (selected) {
         draw->AddCircle(centre, diameter * 0.5f - ps_dp(1.0f), ImGui::GetColorU32(role.primary), 0, std::max(1.5f, ps_dp(2.0f)));
         ps_md_draw_icon(draw, PS_ICON_OK, centre, 20.0f,
                         ImGui::GetColorU32(is_dark(colour) ? ImVec4(1.0f, 1.0f, 1.0f, 1.0f) : ImVec4(0.0f, 0.0f, 0.0f, 0.87f)));
      }

      ImGui::SetItemTooltip("%s", swatch.name);
      ImGui::PopID();
      ImGui::SameLine(0.0f, ps_dp(8.0f));
   }

   float picker_padding = std::max(0.0f, (diameter - font) * 0.5f);

   ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(style.FramePadding.x, picker_padding));

   if (ImGui::ColorEdit3("##custom_accent", prefs->accent_color,
                         ImGuiColorEditFlags_NoInputs | ImGuiColorEditFlags_NoLabel)) {
      prefs->accent_enabled = true;
      change.apply = true;
   }

   ImGui::PopStyleVar();

   change.save |= ImGui::IsItemDeactivatedAfterEdit();
   ImGui::SetItemTooltip("Pick any colour.");

   ImGui::Dummy(ImVec2(0.0f, ps_dp(4.0f)));
   ImGui::PushStyleColor(ImGuiCol_Text, role.on_surface_variant);
   ImGui::TextUnformatted("Brightness");
   ImGui::PopStyleColor();

   static const char *const kBrightness[] = {"Dark", "Light"};
   int brightness = prefs->material_dark ? 0 : 1;

   if (ps_md_segmented("##brightness", kBrightness, 2, &brightness)) {
      prefs->material_dark = brightness == 0;
      change.apply = true;
      change.save = true;
   }

   ImGui::Dummy(ImVec2(0.0f, ps_dp(4.0f)));
   ImGui::SetNextItemWidth(ImGui::GetContentRegionAvail().x * 0.55f - style.ItemInnerSpacing.x);

   bool opacity_changed = ps_md_slider_float("Window opacity", &prefs->window_opacity, 0.25f, 1.0f, "%.2f",
                                             ImGuiSliderFlags_AlwaysClamp);

   change.apply |= opacity_changed;
   change.save |= ImGui::IsItemDeactivatedAfterEdit();
   ImGui::SetItemTooltip("Lower it to let the game show through behind the panels.");

   ps_shell_card_end();

   return change;
}

}  // namespace

PSShellStatus ps_shell_engine_status(const PSShellEngine &engine) {
   PSShellStatus status;

   if (engine.faulted) {
      status.light = PSShellLight::fault;
      status.label = "Effect paused";
      status.detail = "GPU fault";
      status.tooltip = "A GPU fault turned an effect off. Reload clears it.";
   } else if (engine.recording) {
      status.light = PSShellLight::idle;
      status.label = "Recording";
      status.detail = "Effects paused";
      status.tooltip = "Effects come back when the recording stops.";
   } else if (!engine.started) {
      status.light = PSShellLight::loading;
      status.label = "Starting";
      status.detail = "Waiting for a frame";
      status.tooltip = "Effects load when the game renders its first frame.";
   } else if (!engine.effects_enabled) {
      status.light = PSShellLight::off;
      status.label = "Effects off";
      status.detail = "Switched off";
      status.tooltip = "Turn Effects on, below the list, to bring them back.";
   } else if (engine.compiling_count > 0) {
      status.light = PSShellLight::loading;
      status.label = "Loading effects";
      status.detail = std::to_string(engine.compiling_count) + " to go";
   } else if (engine.enabled_count > 0 && !engine.bypass_reason.empty()) {
      status.light = PSShellLight::idle;
      status.label = "Standing by";
      status.detail = effects_text(engine.enabled_count) + " on";
      status.tooltip = "Not drawing now: " + engine.bypass_reason;
   } else if (engine.enabled_count > 0) {
      status.light = PSShellLight::on;
      status.label = "Engine on";
      status.detail = effects_text(engine.enabled_count) + " on";
   } else {
      status.light = PSShellLight::on;
      status.label = "Engine on";
      status.detail = "No effects on";
   }

   return status;
}

float ps_shell_compact_below(void) {
   return ImGui::GetFontSize() * kCompactBelowFonts;
}

float ps_shell_rail_width(float window_width) {
   float font = ImGui::GetFontSize();

   if (ps_material_active()) {
      return window_width < ps_shell_compact_below() ? ps_dp(80.0f) : ps_dp(184.0f);
   }

   return window_width < ps_shell_compact_below() ? font * kCompactRailFonts : font * kRailFonts;
}

float ps_shell_status_chip_height(bool compact) {
   return ps_material_active() ? material_chip_height(compact) : ImGui::GetFontSize() * (compact ? 2.3f : 3.0f);
}

PSShellSurface ps_shell_surface(const PSOverlayPrefs &prefs) {
   if (prefs.style_index == PS_STYLE_MATERIAL) {
      return material_surface();
   }

   bool recolours = prefs.style_index == PS_STYLE_DEFAULT || prefs.style_index == PS_STYLE_DARK;

   if (recolours) {
      return surface_around(with_alpha(tone_window(prefs.shell_tone), prefs.window_opacity), true);
   }

   return surface_around(ImGui::GetStyle().Colors[ImGuiCol_WindowBg], false);
}

PSShellSurface ps_shell_current_surface(void) {
   if (g_active_surface != nullptr) {
      return *g_active_surface;
   }

   if (ps_material_active()) {
      return material_surface();
   }

   return surface_around(ImGui::GetStyle().Colors[ImGuiCol_WindowBg], false);
}

PSShellStyleScope::PSShellStyleScope(const PSOverlayPrefs &prefs) : surface_(ps_shell_surface(prefs)) {
   previous_ = g_active_surface;
   g_active_surface = &surface_;

   ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
   ImGui::PushStyleColor(ImGuiCol_Border, surface_.border);
   pushed_ = 2;

   if (surface_.recolours_window) {
      ImGui::PushStyleColor(ImGuiCol_WindowBg, surface_.window);
      ImGui::PushStyleColor(ImGuiCol_FrameBg, surface_.frame);
      ImGui::PushStyleColor(ImGuiCol_PopupBg, surface_.popup);
      pushed_ += 3;
   }
}

PSShellStyleScope::~PSShellStyleScope() {
   ImGui::PopStyleColor(pushed_);
   g_active_surface = previous_;
}

void ps_shell_brand(bool compact) {
   float font = ImGui::GetFontSize();
   float width = ImGui::GetContentRegionAvail().x;
   float mark = font * 2.3f;

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 centre = ImVec2(origin.x + (compact ? width * 0.5f : mark * 0.5f), origin.y + mark * 0.5f);

   if (ps_material_active()) {
      draw_material_mark(draw, centre, mark * 0.5f);
   } else {
      draw_mark(draw, centre, mark * 0.5f, ps_theme_palette().accent);
   }

   if (!compact) {
      float text_x = origin.x + mark + font * 0.55f;
      float middle = origin.y + mark * 0.5f;

      draw->AddText(ps_material_active() ? ps_material_medium_font() : ImGui::GetFont(), font,
                    ImVec2(text_x, middle - font * 0.98f), ImGui::GetColorU32(ImGuiCol_Text), "PrismShade");
      draw->AddText(ImGui::GetFont(), font * 0.78f, ImVec2(text_x, middle + font * 0.1f),
                    ImGui::GetColorU32(ImGuiCol_TextDisabled), "In-game overlay");
   }

   ImGui::Dummy(ImVec2(width, mark));
}

bool ps_shell_nav_button(const char *id, const char *label, PSShellIcon icon, bool selected,
                         bool compact) {
   if (ps_material_active()) {
      return material_nav_button(id, label, icon, selected, compact);
   }

   float font = ImGui::GetFontSize();
   float width = ImGui::GetContentRegionAvail().x;
   float height = font * kNavHeightFonts;

   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, ImVec2(width, height));
   bool hovered = ImGui::IsItemHovered();

   const PSOverlayPalette &palette = ps_theme_palette();
   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 maximum = ImVec2(origin.x + width, origin.y + height);

   if (selected) {
      draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(with_alpha(palette.accent, 0.30f)),
                          font * 0.4f);
   } else if (hovered) {
      draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.07f)),
                          font * 0.4f);
   }

   ImVec4 text = ImGui::GetStyleColorVec4(ImGuiCol_Text);
   ImU32 colour = ImGui::GetColorU32(selected ? text : with_alpha(text, hovered ? 0.92f : 0.7f));
   ImVec2 centre = ImVec2(origin.x + (compact ? width * 0.5f : font * 1.35f), origin.y + height * 0.5f);

   draw_icon(draw, icon, centre, font * 0.5f, colour, ImGui::GetColorU32(palette.danger));

   if (!compact) {
      draw->AddText(ImVec2(origin.x + font * 2.6f, origin.y + (height - font) * 0.5f), colour, label);
   }

   return pressed;
}

void ps_shell_status_chip(const PSShellStatus &status, bool compact) {
   if (ps_material_active()) {
      draw_material_status_chip(status, compact);

      return;
   }

   float font = ImGui::GetFontSize();
   float width = ImGui::GetContentRegionAvail().x;
   float height = compact ? font * 2.3f : font * 3.0f;

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImGui::InvisibleButton("##status", ImVec2(width, height));

   if (ImGui::IsItemHovered()) {
      std::string tip = compact ? status.label + ": " + status.detail : status.tooltip;

      if (!status.tooltip.empty() && compact) {
         tip += ". " + status.tooltip;
      }

      if (!tip.empty()) {
         ImGui::SetTooltip("%s", tip.c_str());
      }
   }

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 maximum = ImVec2(origin.x + width, origin.y + height);

   draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.05f)),
                       font * 0.5f);
   draw->AddRect(origin, maximum, ImGui::GetColorU32(ImGuiCol_Border), font * 0.5f);

   ImVec4 light = light_colour(status.light);
   ImVec2 dot = ImVec2(origin.x + (compact ? width * 0.5f : font * 1.0f), origin.y + height * 0.5f);

   draw->AddCircleFilled(dot, font * 0.52f, ImGui::GetColorU32(with_alpha(light, 0.22f)));
   draw->AddCircleFilled(dot, font * 0.28f, ImGui::GetColorU32(light));

   if (!compact) {
      float text_x = origin.x + font * 1.9f;

      draw->AddText(ImGui::GetFont(), font, ImVec2(text_x, origin.y + font * 0.5f),
                    ImGui::GetColorU32(ImGuiCol_Text), status.label.c_str());
      draw->AddText(ImGui::GetFont(), font * 0.8f, ImVec2(text_x, origin.y + font * 1.65f),
                    ImGui::GetColorU32(ImGuiCol_TextDisabled), status.detail.c_str());
   }
}

void ps_shell_header(const char *title, const char *subtitle) {
   if (ps_material_active()) {
      draw_material_header(title, subtitle);

      return;
   }

   float font = ImGui::GetFontSize();
   float title_size = font * 1.5f;
   float text_inset = font * 0.75f;

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   float width = ImGui::GetContentRegionAvail().x;

   draw->AddRectFilled(ImVec2(origin.x, origin.y + font * 0.1f),
                       ImVec2(origin.x + font * 0.2f, origin.y + title_size + font * 0.2f),
                       ImGui::GetColorU32(ps_theme_palette().accent), font * 0.1f);
   draw->AddText(ImGui::GetFont(), title_size, ImVec2(origin.x + text_inset, origin.y),
                 ImGui::GetColorU32(ImGuiCol_Text), title);

   ImGui::SetCursorScreenPos(ImVec2(origin.x + text_inset, origin.y + title_size + font * 0.3f));
   ImGui::PushTextWrapPos(ImGui::GetCursorPosX() + width - text_inset);
   ImGui::TextDisabled("%s", subtitle);
   ImGui::PopTextWrapPos();

   ImGui::SetCursorScreenPos(ImVec2(origin.x, ImGui::GetCursorScreenPos().y + font * 0.5f));
}

float ps_shell_card_padding_y(void) {
   return ps_material_active() ? ps_dp(12.0f) : ImGui::GetFontSize() * 0.55f;
}

bool ps_shell_card_begin(const char *id, ImVec2 size) {
   float font = ImGui::GetFontSize();
   bool material = ps_material_active();

   ImGuiChildFlags flags = ImGuiChildFlags_AlwaysUseWindowPadding;

   if (!material) {
      flags |= ImGuiChildFlags_Borders;
   }

   if (size.y == 0.0f) {
      flags |= ImGuiChildFlags_AutoResizeY;
   }

   ImGui::PushStyleColor(ImGuiCol_ChildBg, ps_shell_current_surface().card);
   ImGui::PushStyleVar(ImGuiStyleVar_ChildRounding, material ? ps_dp(12.0f) : font * kCornerFonts);
   ImGui::PushStyleVar(ImGuiStyleVar_ChildBorderSize, material ? 0.0f : 1.0f);
   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding,
                       material ? ImVec2(ps_dp(16.0f), ps_shell_card_padding_y()) : ImVec2(font * 0.7f, ps_shell_card_padding_y()));

   bool open = ImGui::BeginChild(id, size, flags);

   ImGui::PopStyleVar(3);
   ImGui::PopStyleColor();

   return open;
}

void ps_shell_card_end(void) {
   ImGui::EndChild();
}

float ps_shell_switch_row_height(bool has_hint) {
   if (ps_material_active()) {
      return material_switch_row_height(has_hint);
   }

   return ImGui::GetFontSize() * (has_hint ? 2.9f : 2.2f);
}

bool ps_shell_switch_row(const char *id, const char *label, const char *hint, bool *value) {
   if (ps_material_active()) {
      return draw_material_switch_row(id, label, hint, value);
   }

   float font = ImGui::GetFontSize();
   bool has_hint = hint != nullptr && hint[0] != '\0';
   float width = ImGui::GetContentRegionAvail().x;
   float height = ps_shell_switch_row_height(has_hint);

   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, ImVec2(width, height));

   if (pressed) {
      *value = !*value;
   }

   ImGuiStorage *storage = ImGui::GetStateStorage();
   ImGuiID item = ImGui::GetItemID();
   float target = *value ? 1.0f : 0.0f;
   float shown = storage->GetFloat(item, target);

   shown += (target - shown) * std::min(1.0f, ImGui::GetIO().DeltaTime * 16.0f);
   shown = std::fabs(target - shown) < 0.01f ? target : shown;
   storage->SetFloat(item, shown);

   ImDrawList *draw = ImGui::GetWindowDrawList();
   PSShellSurface surface = ps_shell_current_surface();
   const PSOverlayPalette &palette = ps_theme_palette();

   float track_width = font * 2.5f;
   float track_height = font * 1.35f;
   float track_x = origin.x + width - track_width - font * 0.15f;
   float track_y = origin.y + (height - track_height) * 0.5f;
   float margin = track_height * 0.14f;

   if (ImGui::IsItemHovered()) {
      draw->AddRectFilled(origin, ImVec2(origin.x + width, origin.y + height),
                          ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.04f)), font * 0.35f);
   }

   float label_y = has_hint ? origin.y + font * 0.42f : origin.y + (height - font) * 0.5f;

   draw->AddText(ImVec2(origin.x + font * 0.2f, label_y), ImGui::GetColorU32(ImGuiCol_Text), label);

   if (has_hint) {
      draw->AddText(ImGui::GetFont(), font * 0.8f, ImVec2(origin.x + font * 0.2f, label_y + font * 1.2f),
                    ImGui::GetColorU32(ImGuiCol_TextDisabled), hint);
   }

   ImVec4 off_colour = with_alpha(shifted(surface.frame, is_dark(surface.window) ? 0.12f : -0.12f), 1.0f);
   ImVec4 track_colour = mixed(off_colour, with_alpha(palette.accent, 1.0f), shown);
   float knob_radius = track_height * 0.5f - margin;
   float knob_travel = track_width - track_height;
   ImVec2 knob = ImVec2(track_x + track_height * 0.5f + knob_travel * shown, track_y + track_height * 0.5f);

   draw->AddRectFilled(ImVec2(track_x, track_y), ImVec2(track_x + track_width, track_y + track_height),
                       ImGui::GetColorU32(track_colour), track_height * 0.5f);
   draw->AddCircleFilled(knob, knob_radius, ImGui::GetColorU32(ImVec4(0.96f, 0.97f, 1.0f, 1.0f)));

   return pressed;
}

float ps_shell_switch_tile_height(void) {
   float font = ImGui::GetFontSize();

   if (ps_material_active()) {
      return ps_dp(14.0f) + font + ps_dp(10.0f) + ps_md_switch_height() + ps_dp(14.0f);
   }

   return font * (0.6f + 1.0f + 0.5f + 1.35f + 0.6f);
}

bool ps_shell_switch_tile(const char *id, const char *label, bool *value, float width) {
   bool material = ps_material_active();
   float font = ImGui::GetFontSize();
   float height = ps_shell_switch_tile_height();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, ImVec2(width, height));

   if (pressed) {
      *value = !*value;
   }

   ImGuiStorage *storage = ImGui::GetStateStorage();
   ImGuiID item = ImGui::GetItemID();
   float target = *value ? 1.0f : 0.0f;
   float shown = storage->GetFloat(item, target);

   shown += (target - shown) * std::min(1.0f, ImGui::GetIO().DeltaTime * 16.0f);
   shown = std::fabs(target - shown) < 0.01f ? target : shown;
   storage->SetFloat(item, shown);

   ImDrawList *draw = ImGui::GetWindowDrawList();
   bool hovered = ImGui::IsItemHovered();
   ImVec2 corner = ImVec2(origin.x + width, origin.y + height);
   float padding = material ? ps_dp(14.0f) : font * 0.6f;
   const char *state = *value ? "On" : "Off";

   if (material) {
      const PSMaterialRoles &role = ps_material_roles();
      ImVec4 fill = hovered ? ps_material_state(role.surface_container_high, role.on_surface, kPSStateHover)
                            : role.surface_container_high;

      draw->AddRectFilled(origin, corner, ImGui::GetColorU32(fill), ps_dp(16.0f));
      draw->PushClipRect(origin, corner, true);
      draw->AddText(ImVec2(origin.x + padding, origin.y + padding), ImGui::GetColorU32(role.on_surface), label);
      draw->PopClipRect();

      float switch_y = corner.y - padding - ps_md_switch_height();

      draw->AddText(ImGui::GetFont(), font * 0.85f,
                    ImVec2(origin.x + padding, switch_y + (ps_md_switch_height() - font * 0.85f) * 0.5f),
                    ImGui::GetColorU32(role.on_surface_variant), state);
      ps_md_draw_switch(draw, ImVec2(corner.x - padding - ps_md_switch_width(), switch_y), shown, hovered,
                        ImGui::IsItemActive());

      return pressed;
   }

   PSShellSurface surface = ps_shell_current_surface();
   const PSOverlayPalette &palette = ps_theme_palette();
   ImVec4 fill = with_alpha(shifted(surface.frame, is_dark(surface.window) ? 0.05f : -0.05f), 1.0f);

   draw->AddRectFilled(origin, corner, ImGui::GetColorU32(fill), font * 0.5f);

   if (hovered) {
      draw->AddRectFilled(origin, corner, ImGui::GetColorU32(ImVec4(1.0f, 1.0f, 1.0f, 0.04f)), font * 0.5f);
   }

   draw->PushClipRect(origin, corner, true);
   draw->AddText(ImVec2(origin.x + padding, origin.y + padding), ImGui::GetColorU32(ImGuiCol_Text), label);
   draw->PopClipRect();

   float track_width = font * 2.5f;
   float track_height = font * 1.35f;
   float track_x = corner.x - padding - track_width;
   float track_y = corner.y - padding - track_height;
   float margin = track_height * 0.14f;

   draw->AddText(ImGui::GetFont(), font * 0.8f, ImVec2(origin.x + padding, track_y + (track_height - font * 0.8f) * 0.5f),
                 ImGui::GetColorU32(ImGuiCol_TextDisabled), state);

   ImVec4 off_colour = with_alpha(shifted(surface.frame, is_dark(surface.window) ? 0.12f : -0.12f), 1.0f);
   ImVec4 track_colour = mixed(off_colour, with_alpha(palette.accent, 1.0f), shown);
   float knob_radius = track_height * 0.5f - margin;
   float knob_travel = track_width - track_height;
   ImVec2 knob = ImVec2(track_x + track_height * 0.5f + knob_travel * shown, track_y + track_height * 0.5f);

   draw->AddRectFilled(ImVec2(track_x, track_y), ImVec2(track_x + track_width, track_y + track_height),
                       ImGui::GetColorU32(track_colour), track_height * 0.5f);
   draw->AddCircleFilled(knob, knob_radius, ImGui::GetColorU32(ImVec4(0.96f, 0.97f, 1.0f, 1.0f)));

   return pressed;
}

PSShellLookChange ps_shell_look_card(PSOverlayPrefs *prefs) {
   if (ps_material_active()) {
      return draw_material_look_card(prefs);
   }

   float font = ImGui::GetFontSize();
   ImGuiStyle &style = ImGui::GetStyle();
   PSShellLookChange change;

   if (!ps_shell_card_begin("##look", ImVec2(-FLT_MIN, 0.0f))) {
      ps_shell_card_end();

      return change;
   }

   ImGui::TextUnformatted("Look");
   ImGui::TextDisabled("Accent");

   float swatch_size = font * 1.7f;

   for (size_t index = 0; index < IM_ARRAYSIZE(kSwatches); index += 1) {
      const Swatch &swatch = kSwatches[index];
      bool is_default = index == 0;
      bool selected = is_default ? !prefs->accent_enabled
                                 : prefs->accent_enabled && near_colour(prefs->accent_color, swatch);
      ImVec4 colour = ImVec4(swatch.red, swatch.green, swatch.blue, 1.0f);

      ImGui::PushID(static_cast<int>(index));

      if (ImGui::ColorButton("##swatch", colour, ImGuiColorEditFlags_NoTooltip | ImGuiColorEditFlags_NoAlpha,
                             ImVec2(swatch_size, swatch_size))) {
         prefs->accent_enabled = !is_default;

         if (!is_default) {
            prefs->accent_color[0] = swatch.red;
            prefs->accent_color[1] = swatch.green;
            prefs->accent_color[2] = swatch.blue;
         }

         change.apply = true;
         change.save = true;
      }

      if (selected) {
         ImVec2 minimum = ImGui::GetItemRectMin();
         ImVec2 maximum = ImGui::GetItemRectMax();

         ImGui::GetWindowDrawList()->AddRect(ImVec2(minimum.x - 2.0f, minimum.y - 2.0f),
                                             ImVec2(maximum.x + 2.0f, maximum.y + 2.0f),
                                             ImGui::GetColorU32(ImGuiCol_Text), 0.0f, 0, 2.0f);
      }

      ImGui::SetItemTooltip("%s", swatch.name);
      ImGui::PopID();
      ImGui::SameLine(0.0f, font * 0.5f);
   }

   // The picker's button is a frame tall; padding makes it as tall as the swatches beside it.
   float picker_padding = std::max(0.0f, (swatch_size - font) * 0.5f);

   ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(style.FramePadding.x, picker_padding));

   if (ImGui::ColorEdit3("##custom_accent", prefs->accent_color,
                         ImGuiColorEditFlags_NoInputs | ImGuiColorEditFlags_NoLabel)) {
      prefs->accent_enabled = true;
      change.apply = true;
   }

   ImGui::PopStyleVar();

   change.save |= ImGui::IsItemDeactivatedAfterEdit();
   ImGui::SetItemTooltip("Pick any colour.");

   ImGui::Spacing();
   ImGui::TextDisabled("Tone");

   bool tone_applies = prefs->style_index == PS_STYLE_DEFAULT || prefs->style_index == PS_STYLE_DARK;
   int tone = prefs->shell_tone;

   ImGui::BeginDisabled(!tone_applies);

   bool tone_changed = ImGui::RadioButton("Charcoal", &tone, PS_SHELL_TONE_CHARCOAL);
   ImGui::SameLine(0.0f, font);
   tone_changed |= ImGui::RadioButton("Midnight", &tone, PS_SHELL_TONE_MIDNIGHT);
   ImGui::SameLine(0.0f, font);
   tone_changed |= ImGui::RadioButton("Black", &tone, PS_SHELL_TONE_BLACK);

   ImGui::EndDisabled();

   if (tone_changed) {
      prefs->shell_tone = tone;
      change.apply = true;
      change.save = true;
   }

   if (!tone_applies) {
      ImGui::PushTextWrapPos();
      ImGui::TextDisabled("Tone applies to the Default and Dark styles. The style chosen below keeps "
                          "its own colours.");
      ImGui::PopTextWrapPos();
   }

   ImGui::Spacing();
   ImGui::SetNextItemWidth(ImGui::GetContentRegionAvail().x * 0.55f - style.ItemInnerSpacing.x);

   bool opacity_changed = ImGui::SliderFloat("Window opacity", &prefs->window_opacity, 0.25f, 1.0f, "%.2f",
                                             ImGuiSliderFlags_AlwaysClamp);

   change.apply |= opacity_changed;
   change.save |= ImGui::IsItemDeactivatedAfterEdit();
   ImGui::SetItemTooltip("Lower it to let the game show through behind the panels.");

   ps_shell_card_end();

   return change;
}
