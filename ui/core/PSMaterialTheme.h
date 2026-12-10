#pragma once

#include "PSMaterialColor.h"
#include "PSOverlayPrefs.h"
#include "imgui.h"

// Material 3 in the overlay: the colour roles the scheme gives ImGui, the shape and spacing a Material
// style sets, and the unit everything is measured in. Widgets that draw Material components read the
// roles from here, so one scheme drives the style, the shell and the widgets.

// The roles the overlay uses, as ImGui colours with full alpha.
struct PSMaterialRoles {
   ImVec4 primary;
   ImVec4 on_primary;
   ImVec4 primary_container;
   ImVec4 on_primary_container;
   ImVec4 secondary;
   ImVec4 secondary_container;
   ImVec4 on_secondary_container;
   ImVec4 tertiary;
   ImVec4 tertiary_container;
   ImVec4 on_tertiary_container;
   ImVec4 error;
   ImVec4 on_error;
   ImVec4 error_container;
   ImVec4 on_error_container;
   ImVec4 surface;
   ImVec4 on_surface;
   ImVec4 on_surface_variant;
   ImVec4 outline;
   ImVec4 outline_variant;
   ImVec4 surface_container_lowest;
   ImVec4 surface_container_low;
   ImVec4 surface_container;
   ImVec4 surface_container_high;
   ImVec4 surface_container_highest;
   ImVec4 inverse_surface;
   ImVec4 inverse_on_surface;
   ImVec4 scrim;
   bool dark = true;
};

// The seed colour of the scheme: the accent the devs chose, or the overlay's own blue.
uint32_t ps_material_seed_from_prefs(const PSOverlayPrefs &prefs);

// Builds the scheme for the prefs and stores its roles. Called by the theme whenever the style is
// rebuilt, before any widget draws.
void ps_material_set_from_prefs(const PSOverlayPrefs &prefs);

// The fonts Material widgets draw with besides the main one: a heavier weight for labels, a larger one for
// page titles, and the icon font. Either is null until the atlas is built (and in tests), in which case the main font is used.
void ps_material_set_fonts(ImFont *medium, ImFont *headline, ImFont *icons);
ImFont *ps_material_medium_font(void);
ImFont *ps_material_headline_font(void);
ImFont *ps_material_icon_font(void);

// The roles of the scheme set last.
const PSMaterialRoles &ps_material_roles(void);

// Whether the overlay is drawing Material 3: the style is the Material one.
bool ps_material_active(void);

// Fills an ImGui style with Material 3 colours, shapes and spacing, in dp (see ps_dp): scale the style by
// the font's size over 16 afterwards so one set of sizes works at every font size.
void ps_material_apply_style(ImGuiStyle &style);

// One dp is a sixteenth of the font height: Material's 16 dp body text maps to the font as drawn.
float ps_dp(float value);

// A role colour with an alpha, as an ImGui colour, and as the packed value the draw list takes.
ImVec4 ps_material_alpha(const ImVec4 &color, float alpha);
ImU32 ps_material_u32(const ImVec4 &color);

// A state layer: `content` over `surface` at `amount` (see kPSStateHover and the others).
ImVec4 ps_material_state(const ImVec4 &surface, const ImVec4 &content, float amount);
