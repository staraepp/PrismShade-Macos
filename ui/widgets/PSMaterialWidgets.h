#pragma once

#include <string>

#include "imgui.h"

// Material 3 components for the overlay. Each takes the arguments of the ImGui widget it stands for and
// hands them straight to it unless the Material style is active, so a page calls these without checking.
// Colours come from the scheme in PSMaterialTheme.h; sizes are in dp (a sixteenth of the font height).

// Buttons, in Material's four emphasis levels. The plain one is a tonal button.
bool ps_md_button(const char *label, const ImVec2 &size = ImVec2(0.0f, 0.0f));
bool ps_md_button_filled(const char *label, const ImVec2 &size = ImVec2(0.0f, 0.0f));
bool ps_md_button_outlined(const char *label, const ImVec2 &size = ImVec2(0.0f, 0.0f));
bool ps_md_button_text(const char *label, const ImVec2 &size = ImVec2(0.0f, 0.0f));

// A tonal button that takes ImGui's button flags, for the ones that press on click or keep out of keyboard
// navigation.
bool ps_md_button_ex(const char *label, const ImVec2 &size, ImGuiButtonFlags flags);

// A small square button with only an icon, round, with the state layer Material draws around it.
bool ps_md_icon_button(const char *id, const char *icon);

// ImGui's arrow button without keyboard focus; a chevron in the Material style.
bool ps_md_arrow_button(const char *id, ImGuiDir direction, const ImVec2 &size);

// The "<" and ">" buttons that step a value: ImGui's own buttons, or round chevrons in the Material style. A
// height of zero is a frame tall.
bool ps_md_step_button(bool forward, const ImVec2 &size, ImGuiButtonFlags flags = ImGuiButtonFlags_None);

// A thin linear progress bar with its label above it (ImGui's bar with the label drawn over it otherwise).
void ps_md_progress_bar(float fraction, const char *label);

bool ps_md_checkbox(const char *label, bool *value);
bool ps_md_radio_button(const char *label, bool active);
bool ps_md_radio_button(const char *label, int *value, int button_value);

// A slider with a thin track that fills with the primary colour up to a round handle, and the value beside it.
bool ps_md_slider_scalar(const char *label, ImGuiDataType data_type, void *value, const void *minimum,
                         const void *maximum, const char *format = nullptr, ImGuiSliderFlags flags = 0);

// A drag field with a known range looks like the slider; without one it is ImGui's own.
bool ps_md_drag_scalar(const char *label, ImGuiDataType data_type, void *value, float speed, const void *minimum,
                       const void *maximum, const char *format = nullptr, ImGuiSliderFlags flags = 0);
bool ps_md_slider_float(const char *label, float *value, float minimum, float maximum,
                        const char *format = "%.3f", ImGuiSliderFlags flags = 0);
bool ps_md_slider_int(const char *label, int *value, int minimum, int maximum, const char *format = "%d",
                      ImGuiSliderFlags flags = 0);

// A switch and its label. Returns true when it flips.
bool ps_md_switch(const char *label, bool *value);

// Segmented buttons: one outlined row of choices, the chosen one filled. Returns true when the choice
// changes.
bool ps_md_segmented(const char *id, const char *const *labels, int count, int *value);

// The pieces the shell draws itself.
// An icon from the icon font, centred on `centre`, `size_dp` tall.
void ps_md_draw_icon(ImDrawList *draw, const char *icon, ImVec2 centre, float size_dp, ImU32 colour);

// A switch of Material's 52 by 32 dp, at `minimum`. `position` is 0 (off) to 1 (on) for the animation.
void ps_md_draw_switch(ImDrawList *draw, ImVec2 minimum, float position, bool hovered, bool pressed);
float ps_md_switch_width(void);
float ps_md_switch_height(void);

// Text on the current line that ends in an ellipsis instead of running off the window when it is wider than
// the room left. It is ImGui::TextUnformatted when it fits.
void ps_md_text_fit(const char *text, const char *text_end);

// `text` cut at a character boundary and ended with an ellipsis so it is at most `width` wide in the current
// font, for a label a button or field has a fixed room for.
std::string ps_md_fit_text(const std::string &text, float width);

// Text in the heavier weight, then back.
void ps_md_push_label_font(void);
void ps_md_pop_label_font(void);
