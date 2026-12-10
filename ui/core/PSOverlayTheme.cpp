// The styles below translate ReShade's from source/runtime_gui.cpp
// (load_custom_style and the Custom Simple derivation in draw_gui_settings).
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
// See third_party/reshade/LICENSE.md.

#include "PSOverlayTheme.h"

#include "imgui_internal.h"
#include "PSMaterialTheme.h"

// The accent follows the style's active item colour; ps_theme_apply updates it, and the Material style
// takes the text, accent and danger colours from its scheme.
static const PSOverlayPalette kReShadePalette = {
   ImVec4(0.862745f, 0.862745f, 0.862745f, 1.00f),
   ImVec4(0.862745f, 0.862745f, 0.862745f, 0.58f),
   ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f),
   ImVec4(0.400000f, 0.850000f, 0.450000f, 1.00f),
   ImVec4(0.800000f, 0.800000f, 0.000000f, 1.00f),
   ImVec4(0.941176f, 0.392157f, 0.392157f, 1.00f),
};

static PSOverlayPalette g_palette = kReShadePalette;

const PSOverlayPalette &ps_theme_palette(void) {
   return g_palette;
}

static void apply_default_colors(ImVec4 *colors) {

   colors[ImGuiCol_Text] = ImVec4(0.862745f, 0.862745f, 0.862745f, 1.00f);
   colors[ImGuiCol_TextDisabled] = ImVec4(0.862745f, 0.862745f, 0.862745f, 0.58f);
   colors[ImGuiCol_WindowBg] = ImVec4(0.117647f, 0.117647f, 0.117647f, 1.00f);
   colors[ImGuiCol_ChildBg] = ImVec4(0.156863f, 0.156863f, 0.156863f, 0.00f);
   colors[ImGuiCol_Border] = ImVec4(0.862745f, 0.862745f, 0.862745f, 0.30f);
   colors[ImGuiCol_FrameBg] = ImVec4(0.156863f, 0.156863f, 0.156863f, 1.00f);
   colors[ImGuiCol_FrameBgHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.470588f);
   colors[ImGuiCol_FrameBgActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.588235f);
   colors[ImGuiCol_TitleBg] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.45f);
   colors[ImGuiCol_TitleBgCollapsed] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.35f);
   colors[ImGuiCol_TitleBgActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.58f);
   colors[ImGuiCol_MenuBarBg] = ImVec4(0.156863f, 0.156863f, 0.156863f, 0.57f);
   colors[ImGuiCol_ScrollbarBg] = ImVec4(0.156863f, 0.156863f, 0.156863f, 1.00f);
   colors[ImGuiCol_ScrollbarGrab] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.31f);
   colors[ImGuiCol_ScrollbarGrabHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.78f);
   colors[ImGuiCol_ScrollbarGrabActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_PopupBg] = ImVec4(0.117647f, 0.117647f, 0.117647f, 0.92f);
   colors[ImGuiCol_CheckMark] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.80f);
   colors[ImGuiCol_SliderGrab] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.784314f);
   colors[ImGuiCol_SliderGrabActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_Button] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.44f);
   colors[ImGuiCol_ButtonHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.86f);
   colors[ImGuiCol_ButtonActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_Header] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.76f);
   colors[ImGuiCol_HeaderHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.86f);
   colors[ImGuiCol_HeaderActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_Separator] = ImVec4(0.862745f, 0.862745f, 0.862745f, 0.32f);
   colors[ImGuiCol_SeparatorHovered] = ImVec4(0.862745f, 0.862745f, 0.862745f, 0.78f);
   colors[ImGuiCol_SeparatorActive] = ImVec4(0.862745f, 0.862745f, 0.862745f, 1.00f);
   colors[ImGuiCol_ResizeGrip] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.20f);
   colors[ImGuiCol_ResizeGripHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.78f);
   colors[ImGuiCol_ResizeGripActive] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_Tab] = colors[ImGuiCol_Button];
   colors[ImGuiCol_TabSelected] = colors[ImGuiCol_ButtonActive];
   colors[ImGuiCol_TabSelectedOverline] = colors[ImGuiCol_ButtonActive];
   colors[ImGuiCol_TabHovered] = colors[ImGuiCol_ButtonHovered];
   colors[ImGuiCol_TabDimmed] = ImLerp(colors[ImGuiCol_Tab], colors[ImGuiCol_TitleBg], 0.80f);
   colors[ImGuiCol_TabDimmedSelected] = ImLerp(colors[ImGuiCol_TabSelected], colors[ImGuiCol_TitleBg], 0.40f);
   colors[ImGuiCol_TabDimmedSelectedOverline] = colors[ImGuiCol_TabDimmedSelected];
   colors[ImGuiCol_PlotLines] = ImVec4(0.862745f, 0.862745f, 0.862745f, 0.63f);
   colors[ImGuiCol_PlotLinesHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_PlotHistogram] = ImVec4(0.862745f, 0.862745f, 0.862745f, 0.63f);
   colors[ImGuiCol_PlotHistogramHovered] = ImVec4(0.392157f, 0.588235f, 0.941176f, 1.00f);
   colors[ImGuiCol_TextSelectedBg] = ImVec4(0.392157f, 0.588235f, 0.941176f, 0.43f);
}

static void apply_solarized_dark_colors(ImVec4 *colors) {
   colors[ImGuiCol_Text] = ImColor(0xff969483);
   colors[ImGuiCol_TextDisabled] = ImColor(0xff756e58);
   colors[ImGuiCol_WindowBg] = ImColor(0xff362b00);
   colors[ImGuiCol_ChildBg] = ImColor();
   colors[ImGuiCol_PopupBg] = ImColor(0xfc362b00);
   colors[ImGuiCol_Border] = ImColor(0xff423607);
   colors[ImGuiCol_BorderShadow] = ImColor();
   colors[ImGuiCol_FrameBg] = ImColor(0xfc423607);
   colors[ImGuiCol_FrameBgHovered] = ImColor(0xff423607);
   colors[ImGuiCol_FrameBgActive] = ImColor(0xff423607);
   colors[ImGuiCol_TitleBg] = ImColor(0xff362b00);
   colors[ImGuiCol_TitleBgActive] = ImColor(0xff362b00);
   colors[ImGuiCol_TitleBgCollapsed] = ImColor(0xff362b00);
   colors[ImGuiCol_MenuBarBg] = ImColor(0xff423607);
   colors[ImGuiCol_ScrollbarBg] = ImColor(0xff362b00);
   colors[ImGuiCol_ScrollbarGrab] = ImColor(0xff423607);
   colors[ImGuiCol_ScrollbarGrabHovered] = ImColor(0xff423607);
   colors[ImGuiCol_ScrollbarGrabActive] = ImColor(0xff423607);
   colors[ImGuiCol_CheckMark] = ImColor(0xff756e58);
   colors[ImGuiCol_SliderGrab] = ImColor(0xff5e5025);
   colors[ImGuiCol_SliderGrabActive] = ImColor(0xff5e5025);
   colors[ImGuiCol_Button] = ImColor(0xff423607);
   colors[ImGuiCol_ButtonHovered] = ImColor(0xff423607);
   colors[ImGuiCol_ButtonActive] = ImColor(0xff362b00);
   colors[ImGuiCol_Header] = ImColor(0xff423607);
   colors[ImGuiCol_HeaderHovered] = ImColor(0xff423607);
   colors[ImGuiCol_HeaderActive] = ImColor(0xff423607);
   colors[ImGuiCol_Separator] = ImColor(0xff423607);
   colors[ImGuiCol_SeparatorHovered] = ImColor(0xff423607);
   colors[ImGuiCol_SeparatorActive] = ImColor(0xff423607);
   colors[ImGuiCol_ResizeGrip] = ImColor(0xff423607);
   colors[ImGuiCol_ResizeGripHovered] = ImColor(0xff423607);
   colors[ImGuiCol_ResizeGripActive] = ImColor(0xff756e58);
   colors[ImGuiCol_Tab] = ImColor(0xff362b00);
   colors[ImGuiCol_TabHovered] = ImColor(0xff423607);
   colors[ImGuiCol_TabSelected] = ImColor(0xff423607);
   colors[ImGuiCol_TabSelectedOverline] = ImColor(0xff423607);
   colors[ImGuiCol_TabDimmed] = ImColor(0xff362b00);
   colors[ImGuiCol_TabDimmedSelected] = ImColor(0xff423607);
   colors[ImGuiCol_TabDimmedSelectedOverline] = ImColor(0xff423607);
   colors[ImGuiCol_PlotLines] = ImColor(0xff756e58);
   colors[ImGuiCol_PlotLinesHovered] = ImColor(0xff756e58);
   colors[ImGuiCol_PlotHistogram] = ImColor(0xff756e58);
   colors[ImGuiCol_PlotHistogramHovered] = ImColor(0xff756e58);
   colors[ImGuiCol_TextSelectedBg] = ImColor(0xff756e58);
   colors[ImGuiCol_DragDropTarget] = ImColor(0xff756e58);
   colors[ImGuiCol_NavCursor] = ImColor();
   colors[ImGuiCol_NavWindowingHighlight] = ImColor(0xee969483);
   colors[ImGuiCol_NavWindowingDimBg] = ImColor(0x20e3f6fd);
   colors[ImGuiCol_ModalWindowDimBg] = ImColor(0x20e3f6fd);
}

static void apply_solarized_light_colors(ImVec4 *colors) {
   colors[ImGuiCol_Text] = ImColor(0xff837b65);
   colors[ImGuiCol_TextDisabled] = ImColor(0xffa1a193);
   colors[ImGuiCol_WindowBg] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_ChildBg] = ImColor();
   colors[ImGuiCol_PopupBg] = ImColor(0xfce3f6fd);
   colors[ImGuiCol_Border] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_BorderShadow] = ImColor();
   colors[ImGuiCol_FrameBg] = ImColor(0xfcd5e8ee);
   colors[ImGuiCol_FrameBgHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_FrameBgActive] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_TitleBg] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_TitleBgActive] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_TitleBgCollapsed] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_MenuBarBg] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ScrollbarBg] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_ScrollbarGrab] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ScrollbarGrabHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ScrollbarGrabActive] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_CheckMark] = ImColor(0xffa1a193);
   colors[ImGuiCol_SliderGrab] = ImColor(0xffc3d3d9);
   colors[ImGuiCol_SliderGrabActive] = ImColor(0xffc3d3d9);
   colors[ImGuiCol_Button] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ButtonHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ButtonActive] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_Header] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_HeaderHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_HeaderActive] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_Separator] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_SeparatorHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_SeparatorActive] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ResizeGrip] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ResizeGripHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_ResizeGripActive] = ImColor(0xffa1a193);
   colors[ImGuiCol_Tab] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_TabHovered] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_TabSelected] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_TabSelectedOverline] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_TabDimmed] = ImColor(0xffe3f6fd);
   colors[ImGuiCol_TabDimmedSelected] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_TabDimmedSelectedOverline] = ImColor(0xffd5e8ee);
   colors[ImGuiCol_PlotLines] = ImColor(0xffa1a193);
   colors[ImGuiCol_PlotLinesHovered] = ImColor(0xffa1a193);
   colors[ImGuiCol_PlotHistogram] = ImColor(0xffa1a193);
   colors[ImGuiCol_PlotHistogramHovered] = ImColor(0xffa1a193);
   colors[ImGuiCol_TextSelectedBg] = ImColor(0xffa1a193);
   colors[ImGuiCol_DragDropTarget] = ImColor(0xffa1a193);
   colors[ImGuiCol_NavCursor] = ImColor();
   colors[ImGuiCol_NavWindowingHighlight] = ImColor(0xee837b65);
   colors[ImGuiCol_NavWindowingDimBg] = ImColor(0x20362b00);
   colors[ImGuiCol_ModalWindowDimBg] = ImColor(0x20362b00);
}

void ps_theme_preset_colors(int style_index, ImVec4 *colors) {
   ImGuiStyle reference;

   for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
      colors[index] = reference.Colors[index];
   }

   if (style_index == PS_STYLE_DARK) {
      ImGuiStyle dark;
      ImGui::StyleColorsDark(&dark);

      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         colors[index] = dark.Colors[index];
      }
   } else if (style_index == PS_STYLE_LIGHT) {
      ImGuiStyle light;
      ImGui::StyleColorsLight(&light);

      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         colors[index] = light.Colors[index];
      }
   } else if (style_index == PS_STYLE_SOLARIZED_DARK) {
      apply_solarized_dark_colors(colors);
   } else if (style_index == PS_STYLE_SOLARIZED_LIGHT) {
      apply_solarized_light_colors(colors);
   } else {
      apply_default_colors(colors);
   }
}

// ReShade's "Custom Simple" style: four base colours, every other colour
// derived from them.
void ps_theme_derive_simple_colors(ImVec4 *colors) {
   const ImVec4 &background = colors[ImGuiCol_WindowBg];
   const ImVec4 &item_background = colors[ImGuiCol_FrameBg];
   const ImVec4 &text = colors[ImGuiCol_Text];
   const ImVec4 &active = colors[ImGuiCol_ButtonActive];

   struct Derived {
      int color;
      const ImVec4 *base;
      float alpha;
   };

   const Derived derived[] = {
      {ImGuiCol_PopupBg, &background, 0.92f},
      {ImGuiCol_ChildBg, &item_background, 0.00f},
      {ImGuiCol_MenuBarBg, &item_background, 0.57f},
      {ImGuiCol_ScrollbarBg, &item_background, 1.00f},
      {ImGuiCol_TextDisabled, &text, 0.58f},
      {ImGuiCol_Border, &text, 0.30f},
      {ImGuiCol_Separator, &text, 0.32f},
      {ImGuiCol_SeparatorHovered, &text, 0.78f},
      {ImGuiCol_SeparatorActive, &text, 1.00f},
      {ImGuiCol_PlotLines, &text, 0.63f},
      {ImGuiCol_PlotHistogram, &text, 0.63f},
      {ImGuiCol_FrameBgHovered, &active, 0.68f},
      {ImGuiCol_FrameBgActive, &active, 1.00f},
      {ImGuiCol_TitleBg, &active, 0.45f},
      {ImGuiCol_TitleBgCollapsed, &active, 0.35f},
      {ImGuiCol_TitleBgActive, &active, 0.58f},
      {ImGuiCol_ScrollbarGrab, &active, 0.31f},
      {ImGuiCol_ScrollbarGrabHovered, &active, 0.78f},
      {ImGuiCol_ScrollbarGrabActive, &active, 1.00f},
      {ImGuiCol_CheckMark, &active, 0.80f},
      {ImGuiCol_SliderGrab, &active, 0.24f},
      {ImGuiCol_SliderGrabActive, &active, 1.00f},
      {ImGuiCol_Button, &active, 0.44f},
      {ImGuiCol_ButtonHovered, &active, 0.86f},
      {ImGuiCol_Header, &active, 0.76f},
      {ImGuiCol_HeaderHovered, &active, 0.86f},
      {ImGuiCol_HeaderActive, &active, 1.00f},
      {ImGuiCol_ResizeGrip, &active, 0.20f},
      {ImGuiCol_ResizeGripHovered, &active, 0.78f},
      {ImGuiCol_ResizeGripActive, &active, 1.00f},
      {ImGuiCol_PlotLinesHovered, &active, 1.00f},
      {ImGuiCol_PlotHistogramHovered, &active, 1.00f},
      {ImGuiCol_TextSelectedBg, &active, 0.43f},
   };

   ImVec4 resolved[sizeof(derived) / sizeof(derived[0])];

   for (size_t index = 0; index < sizeof(derived) / sizeof(derived[0]); index += 1) {
      resolved[index] = *derived[index].base;
      resolved[index].w = derived[index].alpha;
   }

   for (size_t index = 0; index < sizeof(derived) / sizeof(derived[0]); index += 1) {
      colors[derived[index].color] = resolved[index];
   }

   colors[ImGuiCol_Tab] = colors[ImGuiCol_Button];
   colors[ImGuiCol_TabSelected] = colors[ImGuiCol_ButtonActive];
   colors[ImGuiCol_TabSelectedOverline] = colors[ImGuiCol_TabSelected];
   colors[ImGuiCol_TabHovered] = colors[ImGuiCol_ButtonHovered];
   colors[ImGuiCol_TabDimmed] = ImLerp(colors[ImGuiCol_Tab], colors[ImGuiCol_TitleBg], 0.80f);
   colors[ImGuiCol_TabDimmedSelected] = ImLerp(colors[ImGuiCol_TabSelected], colors[ImGuiCol_TitleBg], 0.40f);
   colors[ImGuiCol_TabDimmedSelectedOverline] = colors[ImGuiCol_TabDimmedSelected];
}

void ps_theme_simple_palette(const ImVec4 &background, const ImVec4 &item_background, const ImVec4 &text,
                             const ImVec4 &active, ImVec4 *colors) {
   apply_default_colors(colors);

   colors[ImGuiCol_WindowBg] = background;
   colors[ImGuiCol_FrameBg] = item_background;
   colors[ImGuiCol_Text] = text;
   colors[ImGuiCol_ButtonActive] = active;

   ps_theme_derive_simple_colors(colors);
}

// The colours ReShade's Custom Simple style derives from its active item
// colour, plus the tabs copied from them. The accent replaces their hue and
// keeps each one's own opacity, so it works on top of any style.
static void apply_accent(ImVec4 *colors, const float *accent) {
   static const int kAccentColors[] = {
      ImGuiCol_FrameBgHovered, ImGuiCol_FrameBgActive, ImGuiCol_TitleBg, ImGuiCol_TitleBgCollapsed,
      ImGuiCol_TitleBgActive, ImGuiCol_ScrollbarGrab, ImGuiCol_ScrollbarGrabHovered, ImGuiCol_ScrollbarGrabActive,
      ImGuiCol_CheckMark, ImGuiCol_SliderGrab, ImGuiCol_SliderGrabActive, ImGuiCol_Button,
      ImGuiCol_ButtonHovered, ImGuiCol_ButtonActive, ImGuiCol_Header, ImGuiCol_HeaderHovered,
      ImGuiCol_HeaderActive, ImGuiCol_ResizeGrip, ImGuiCol_ResizeGripHovered, ImGuiCol_ResizeGripActive,
      ImGuiCol_PlotLinesHovered, ImGuiCol_PlotHistogramHovered, ImGuiCol_TextSelectedBg, ImGuiCol_Tab,
      ImGuiCol_TabHovered, ImGuiCol_TabSelected, ImGuiCol_TabSelectedOverline, ImGuiCol_TabDimmed,
      ImGuiCol_TabDimmedSelected, ImGuiCol_TabDimmedSelectedOverline,
   };

   for (int color : kAccentColors) {
      colors[color] = ImVec4(accent[0], accent[1], accent[2], colors[color].w);
   }
}

// Scales the gaps and paddings ReShade's layout is built from, before the
// style is scaled for the font.
static void apply_spacing(ImGuiStyle &style, float scale) {
   style.WindowPadding = ImVec2(style.WindowPadding.x * scale, style.WindowPadding.y * scale);
   style.FramePadding = ImVec2(style.FramePadding.x * scale, style.FramePadding.y * scale);
   style.ItemSpacing = ImVec2(style.ItemSpacing.x * scale, style.ItemSpacing.y * scale);
   style.ItemInnerSpacing = ImVec2(style.ItemInnerSpacing.x * scale, style.ItemInnerSpacing.y * scale);
}

static bool style_uses_custom_colors(int style_index) {
   return style_index == PS_STYLE_CUSTOM_SIMPLE || style_index == PS_STYLE_CUSTOM_ADVANCED;
}

void ps_theme_apply(const PSOverlayPrefs *prefs, float scale) {
   ImGuiStyle &style = ImGui::GetStyle();
   style = ImGuiStyle();
   g_palette = kReShadePalette;

   // ReShade disables rounding and the window border by default, and its
   // "Frame rounding" setting applies one radius to every rounded element.
   float rounding = prefs->frame_rounding;

   style.WindowRounding = rounding;
   style.ChildRounding = rounding;
   style.FrameRounding = rounding;
   style.PopupRounding = rounding;
   style.ScrollbarRounding = rounding;
   style.GrabRounding = rounding;
   style.TabRounding = rounding;
   style.WindowBorderSize = 0.0f;
   style.Alpha = prefs->global_alpha;

   bool is_material = prefs->style_index == PS_STYLE_MATERIAL;
   bool uses_custom = style_uses_custom_colors(prefs->style_index) && prefs->custom_colors_set;

   ps_material_set_from_prefs(*prefs);

   if (is_material) {
      ps_material_apply_style(style);
   } else if (uses_custom) {
      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         const float *color = prefs->custom_colors[index];
         style.Colors[index] = ImVec4(color[0], color[1], color[2], color[3]);
      }
   } else {
      ps_theme_preset_colors(style_uses_custom_colors(prefs->style_index) ? PS_STYLE_DEFAULT
                                                                          : prefs->style_index,
                             style.Colors);
   }

   // The Material style takes the accent as the seed of its scheme instead.
   if (prefs->accent_enabled && !is_material) {
      apply_accent(style.Colors, prefs->accent_color);
   }

   style.Colors[ImGuiCol_WindowBg].w *= prefs->window_opacity;

   if (prefs->borders) {
      style.WindowBorderSize = 1.0f;
      style.FrameBorderSize = 1.0f;
   }

   apply_spacing(style, prefs->spacing_scale);

   g_palette.accent = style.Colors[ImGuiCol_ButtonActive];
   g_palette.accent.w = 1.0f;

   if (is_material) {
      const PSMaterialRoles &roles = ps_material_roles();

      g_palette.text = roles.on_surface;
      g_palette.text_disabled = ps_material_alpha(roles.on_surface, 0.60f);
      g_palette.accent = roles.primary;
      g_palette.danger = roles.error;

      // Material has no green or amber role; these are Google's, light enough on dark and dark enough on light.
      g_palette.success = roles.dark ? ImVec4(0.506f, 0.788f, 0.584f, 1.0f) : ImVec4(0.094f, 0.502f, 0.220f, 1.0f);
      g_palette.warning = roles.dark ? ImVec4(0.992f, 0.839f, 0.388f, 1.0f) : ImVec4(0.890f, 0.455f, 0.0f, 1.0f);

      // Material is measured against a 16 px font; the other styles against ReShade's 13 px.
      scale *= 13.0f / 16.0f;
   }

   style.ScaleAllSizes(scale);
}
