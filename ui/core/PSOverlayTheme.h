#pragma once

#include "PSOverlayPrefs.h"
#include "imgui.h"

// Colour roles used outside the ImGui style itself: status text, warnings, and
// errors. The ImGui style carries everything else.
struct PSOverlayPalette {
   ImVec4 text;
   ImVec4 text_disabled;
   ImVec4 accent;
   ImVec4 success;
   ImVec4 warning;
   ImVec4 danger;
};

const PSOverlayPalette &ps_theme_palette(void);

// Fills colors (ImGuiCol_COUNT entries) with one of ReShade's preset styles.
// The custom styles fall back to ReShade's default colours.
void ps_theme_preset_colors(int style_index, ImVec4 *colors);

// ReShade's "Custom Simple" style: derives every colour from the background,
// item background, text, and active item colours already in colors.
void ps_theme_derive_simple_colors(ImVec4 *colors);

// Fills colors (ImGuiCol_COUNT entries) with a Custom Simple style built from
// the four base colours, starting from ReShade's default colours.
void ps_theme_simple_palette(const ImVec4 &background, const ImVec4 &item_background, const ImVec4 &text,
                             const ImVec4 &active, ImVec4 *colors);

// Resets the ImGui style to the chosen ReShade style, applies the global alpha
// and frame rounding settings and the quick style controls (accent, window
// opacity, borders, spacing), and scales sizes for the font.
void ps_theme_apply(const PSOverlayPrefs *prefs, float scale);
