#include "PSMaterialTheme.h"

#include <algorithm>
#include <cmath>

namespace {

// The overlay's own blue, used as the seed until the devs pick an accent.
constexpr uint32_t kDefaultSeed = 0xFF6496F0u;

PSMaterialRoles g_roles;
bool g_active = false;
ImFont *g_medium_font = nullptr;
ImFont *g_headline_font = nullptr;
ImFont *g_icon_font = nullptr;
bool g_built = false;
uint32_t g_built_seed = 0;
bool g_built_dark = true;

ImVec4 vec(uint32_t argb) {
   return ImVec4(static_cast<float>((argb >> 16) & 0xFF) / 255.0f, static_cast<float>((argb >> 8) & 0xFF) / 255.0f,
                 static_cast<float>(argb & 0xFF) / 255.0f, 1.0f);
}

uint32_t packed_from_floats(const float *color) {
   auto channel = [](float value) {
      return static_cast<uint32_t>(std::clamp(value, 0.0f, 1.0f) * 255.0f + 0.5f);
   };

   return 0xFF000000u | (channel(color[0]) << 16) | (channel(color[1]) << 8) | channel(color[2]);
}

}  // namespace

uint32_t ps_material_seed_from_prefs(const PSOverlayPrefs &prefs) {
   return prefs.accent_enabled ? packed_from_floats(prefs.accent_color) : kDefaultSeed;
}

void ps_material_set_from_prefs(const PSOverlayPrefs &prefs) {
   g_active = prefs.style_index == PS_STYLE_MATERIAL;

   // The theme is applied every frame; the scheme only changes when the seed or the brightness does.
   uint32_t seed = ps_material_seed_from_prefs(prefs);
   bool is_current = g_built && g_built_seed == seed && g_built_dark == prefs.material_dark;

   if (is_current) {
      return;
   }

   g_built = true;
   g_built_seed = seed;
   g_built_dark = prefs.material_dark;

   PSMaterialScheme scheme = ps_material_scheme(seed, prefs.material_dark);
   PSMaterialRoles &roles = g_roles;

   roles.dark = prefs.material_dark;
   roles.primary = vec(scheme.primary);
   roles.on_primary = vec(scheme.on_primary);
   roles.primary_container = vec(scheme.primary_container);
   roles.on_primary_container = vec(scheme.on_primary_container);
   roles.secondary = vec(scheme.secondary);
   roles.secondary_container = vec(scheme.secondary_container);
   roles.on_secondary_container = vec(scheme.on_secondary_container);
   roles.tertiary = vec(scheme.tertiary);
   roles.tertiary_container = vec(scheme.tertiary_container);
   roles.on_tertiary_container = vec(scheme.on_tertiary_container);
   roles.error = vec(scheme.error);
   roles.on_error = vec(scheme.on_error);
   roles.error_container = vec(scheme.error_container);
   roles.on_error_container = vec(scheme.on_error_container);
   roles.surface = vec(scheme.surface);
   roles.on_surface = vec(scheme.on_surface);
   roles.on_surface_variant = vec(scheme.on_surface_variant);
   roles.outline = vec(scheme.outline);
   roles.outline_variant = vec(scheme.outline_variant);
   roles.surface_container_lowest = vec(scheme.surface_container_lowest);
   roles.surface_container_low = vec(scheme.surface_container_low);
   roles.surface_container = vec(scheme.surface_container);
   roles.surface_container_high = vec(scheme.surface_container_high);
   roles.surface_container_highest = vec(scheme.surface_container_highest);
   roles.inverse_surface = vec(scheme.inverse_surface);
   roles.inverse_on_surface = vec(scheme.inverse_on_surface);
   roles.scrim = vec(scheme.scrim);
}

void ps_material_set_fonts(ImFont *medium, ImFont *headline, ImFont *icons) {
   g_medium_font = medium;
   g_headline_font = headline;
   g_icon_font = icons;
}

ImFont *ps_material_medium_font(void) {
   return g_medium_font != nullptr ? g_medium_font : ImGui::GetFont();
}

ImFont *ps_material_headline_font(void) {
   return g_headline_font != nullptr ? g_headline_font : ImGui::GetFont();
}

ImFont *ps_material_icon_font(void) {
   return g_icon_font != nullptr ? g_icon_font : ImGui::GetFont();
}

const PSMaterialRoles &ps_material_roles(void) {
   return g_roles;
}

bool ps_material_active(void) {
   return g_active;
}

float ps_dp(float value) {
   return value * ImGui::GetFontSize() / 16.0f;
}

ImVec4 ps_material_alpha(const ImVec4 &color, float alpha) {
   return ImVec4(color.x, color.y, color.z, alpha);
}

ImU32 ps_material_u32(const ImVec4 &color) {
   return ImGui::GetColorU32(color);
}

ImVec4 ps_material_state(const ImVec4 &surface, const ImVec4 &content, float amount) {
   return ImVec4(surface.x + (content.x - surface.x) * amount, surface.y + (content.y - surface.y) * amount,
                 surface.z + (content.z - surface.z) * amount, surface.w);
}

void ps_material_apply_style(ImGuiStyle &style) {
   const PSMaterialRoles &role = g_roles;
   ImVec4 *colors = style.Colors;
   const ImVec4 clear = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);

   colors[ImGuiCol_Text] = role.on_surface;
   colors[ImGuiCol_TextDisabled] = ps_material_alpha(role.on_surface, 0.38f);
   colors[ImGuiCol_WindowBg] = role.surface;
   colors[ImGuiCol_ChildBg] = clear;
   colors[ImGuiCol_PopupBg] = role.surface_container;
   colors[ImGuiCol_Border] = role.outline_variant;
   colors[ImGuiCol_BorderShadow] = clear;

   colors[ImGuiCol_FrameBg] = role.surface_container_highest;
   colors[ImGuiCol_FrameBgHovered] = ps_material_state(role.surface_container_highest, role.on_surface, kPSStateHover);
   colors[ImGuiCol_FrameBgActive] = ps_material_state(role.surface_container_highest, role.on_surface, kPSStateFocus);

   colors[ImGuiCol_TitleBg] = role.surface;
   colors[ImGuiCol_TitleBgActive] = role.surface;
   colors[ImGuiCol_TitleBgCollapsed] = role.surface;
   colors[ImGuiCol_MenuBarBg] = role.surface_container;

   colors[ImGuiCol_ScrollbarBg] = clear;
   colors[ImGuiCol_ScrollbarGrab] = ps_material_alpha(role.outline, 0.55f);
   colors[ImGuiCol_ScrollbarGrabHovered] = ps_material_alpha(role.outline, 0.85f);
   colors[ImGuiCol_ScrollbarGrabActive] = role.on_surface_variant;

   colors[ImGuiCol_CheckMark] = role.on_primary;
   colors[ImGuiCol_SliderGrab] = role.primary;
   colors[ImGuiCol_SliderGrabActive] = role.primary;

   // An ImGui button is a tonal button; filled and outlined buttons are drawn by the Material widgets.
   colors[ImGuiCol_Button] = role.secondary_container;
   colors[ImGuiCol_ButtonHovered] = ps_material_state(role.secondary_container, role.on_secondary_container, kPSStateHover);
   colors[ImGuiCol_ButtonActive] = ps_material_state(role.secondary_container, role.on_secondary_container, kPSStatePressed);

   colors[ImGuiCol_Header] = ps_material_alpha(role.secondary_container, 0.75f);
   colors[ImGuiCol_HeaderHovered] = ps_material_state(role.surface_container_high, role.on_surface, kPSStateHover);
   colors[ImGuiCol_HeaderActive] = ps_material_state(role.surface_container_high, role.on_surface, kPSStatePressed);

   colors[ImGuiCol_Separator] = role.outline_variant;
   colors[ImGuiCol_SeparatorHovered] = role.primary;
   colors[ImGuiCol_SeparatorActive] = role.primary;
   colors[ImGuiCol_ResizeGrip] = ps_material_alpha(role.outline, 0.30f);
   colors[ImGuiCol_ResizeGripHovered] = ps_material_alpha(role.primary, 0.70f);
   colors[ImGuiCol_ResizeGripActive] = role.primary;

   // Primary tabs: no fill, an indicator under the selected one.
   colors[ImGuiCol_Tab] = clear;
   colors[ImGuiCol_TabHovered] = ps_material_alpha(role.on_surface, kPSStateHover);
   colors[ImGuiCol_TabSelected] = clear;
   colors[ImGuiCol_TabSelectedOverline] = role.primary;
   colors[ImGuiCol_TabDimmed] = clear;
   colors[ImGuiCol_TabDimmedSelected] = clear;
   colors[ImGuiCol_TabDimmedSelectedOverline] = ps_material_alpha(role.primary, 0.60f);

   colors[ImGuiCol_PlotLines] = role.primary;
   colors[ImGuiCol_PlotLinesHovered] = role.tertiary;
   colors[ImGuiCol_PlotHistogram] = role.primary;
   colors[ImGuiCol_PlotHistogramHovered] = role.tertiary;

   colors[ImGuiCol_TableHeaderBg] = role.surface_container_high;
   colors[ImGuiCol_TableBorderStrong] = role.outline_variant;
   colors[ImGuiCol_TableBorderLight] = ps_material_alpha(role.outline_variant, 0.5f);
   colors[ImGuiCol_TableRowBg] = clear;
   colors[ImGuiCol_TableRowBgAlt] = ps_material_alpha(role.on_surface, 0.03f);

   colors[ImGuiCol_TextLink] = role.primary;
   colors[ImGuiCol_TextSelectedBg] = ps_material_alpha(role.primary, 0.35f);
   colors[ImGuiCol_DragDropTarget] = role.tertiary;
   colors[ImGuiCol_NavCursor] = role.primary;
   colors[ImGuiCol_NavWindowingHighlight] = ps_material_alpha(role.on_surface, 0.70f);
   colors[ImGuiCol_NavWindowingDimBg] = ps_material_alpha(role.scrim, 0.20f);
   colors[ImGuiCol_ModalWindowDimBg] = ps_material_alpha(role.scrim, 0.32f);

   // Shapes: Material's medium corner is 12 dp, small 8 dp, and a switch, chip or scroll thumb is full.
   style.WindowRounding = 16.0f;
   style.ChildRounding = 12.0f;
   style.FrameRounding = 8.0f;
   style.PopupRounding = 12.0f;
   style.ScrollbarRounding = 999.0f;
   style.GrabRounding = 999.0f;
   style.TabRounding = 8.0f;

   style.WindowBorderSize = 0.0f;
   style.ChildBorderSize = 0.0f;
   style.PopupBorderSize = 1.0f;
   style.FrameBorderSize = 0.0f;
   style.TabBorderSize = 0.0f;
   style.TabBarBorderSize = 1.0f;

   style.WindowPadding = ImVec2(16.0f, 16.0f);
   style.FramePadding = ImVec2(12.0f, 8.0f);
   style.ItemSpacing = ImVec2(8.0f, 8.0f);
   style.ItemInnerSpacing = ImVec2(8.0f, 6.0f);
   style.IndentSpacing = 24.0f;
   style.ScrollbarSize = 10.0f;
   style.GrabMinSize = 20.0f;
   style.WindowTitleAlign = ImVec2(0.0f, 0.5f);
   style.ButtonTextAlign = ImVec2(0.5f, 0.5f);
}
