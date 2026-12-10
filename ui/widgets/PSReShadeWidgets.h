#pragma once

#include <string>
#include <string_view>
#include <vector>

#include "imgui.h"

// Translations of ReShade's overlay widgets (source/imgui_widgets.cpp), so
// PrismShade controls look and behave like ReShade's, icon glyphs included.

// Search box with a clear button while it holds text. Returns true on change.
bool rs_search_input_box(char *filter, int filter_size, float width);

// Checkbox with a third, filled state. Values are 0 (off), 1 (checked), and 2
// (filled). Returns true on change.
bool rs_checkbox_tristate(const char *label, int *value);

// Square button showing ReShade's folder icon. `id` is a "##" identifier.
bool rs_folder_button(const char *id, float size);

// Button that opens a popup. Returns true while the popup is open; call
// ImGui::EndPopup when it does.
bool rs_popup_button(const char *label, float width);

// Button with a visible on state. Returns true on the frame it flips.
bool rs_toggle_button(const char *label, bool *value, float width);

// Button that asks for confirmation. Returns true once Yes is pressed.
bool rs_confirm_button(const char *label, float width, const char *message);

// Combo followed by previous/next buttons and the label, as ReShade shows
// enumerated uniforms.
bool rs_combo_with_buttons(const char *label, const char *const *items, int count, int *value);

// Slider followed by step buttons and the label, as ReShade shows ui_type
// "slider" uniforms. Holding Ctrl lets the buttons step past the limits.
bool rs_slider_float_with_buttons(const char *label, float *value, float step, float minimum,
                                  float maximum, const char *format);
bool rs_slider_int_with_buttons(const char *label, int *value, int step, int minimum, int maximum);

// The widgets ReShade's variable editor draws for uniforms. `items` is a
// ui_items annotation: entries separated by '\0'. Scalar widgets take
// ImGuiDataType_S32, U32 or Float and one widget per component.
bool rs_radio_list(const char *label, std::string_view items, int *value);
bool rs_checkbox_list(const char *label, std::string_view items, unsigned int *values, int components);
bool rs_list_with_buttons(const char *label, std::string_view items, int *value);
bool rs_combo_with_buttons(const char *label, std::string_view items, int *value);
bool rs_combo_with_buttons(const char *label, bool *value);
bool rs_slider_with_buttons(const char *label, ImGuiDataType data_type, void *value, int components,
                            const void *step, const void *minimum, const void *maximum, const char *format);
bool rs_drag_with_buttons(const char *label, ImGuiDataType data_type, void *value, int components,
                          const void *step, const void *minimum, const void *maximum, const char *format);
bool rs_slider_for_alpha_value(const char *label, float *value);

// ReShade's path_list: one editable row per path with a remove button, and an
// add button below. ReShade's add button opens a folder dialog; this one adds
// an empty row and focuses it. Returns true when the list changed.
bool rs_path_list(const char *label, std::vector<std::string> &paths);

// ReShade's ui_category header: a centred tree node that does not indent.
// Returns true while open.
bool rs_category_header(const char *label);
