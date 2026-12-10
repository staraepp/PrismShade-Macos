// Translated from ReShade source/imgui_widgets.cpp and source/runtime_gui.cpp.
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
// See third_party/reshade/LICENSE.md.

#include "PSReShadeWidgets.h"

#include <cfloat>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "PSOverlayIcons.h"
#include "PSStepValue.h"
#include "PSMaterialWidgets.h"
#include "imgui_internal.h"

bool rs_search_input_box(char *filter, int filter_size, float width) {
   bool changed = false;
   bool show_clear_button = filter[0] != '\0';

   if (width == 0.0f) {
      width = ImGui::GetContentRegionAvail().x;
   }

   float clear_width = show_clear_button ? ImGui::GetFrameHeight() + ImGui::GetStyle().ItemSpacing.x : 0.0f;

   float field_width = width - clear_width;

   ImGui::SetNextItemWidth(field_width);

   // A narrow field shows the icon alone rather than the word cut off beside half an icon. A negative width
   // is room left over, so the width the field really gets is asked of ImGui.
   const char *full_hint = "Search " PS_ICON_SEARCH;
   float room = ImGui::CalcItemWidth() - ImGui::GetStyle().FramePadding.x * 2.0f;
   const char *hint = ImGui::CalcTextSize(full_hint).x <= room ? full_hint : PS_ICON_SEARCH;

   if (ImGui::InputTextWithHint("##filter", hint, filter, static_cast<size_t>(filter_size),
                                ImGuiInputTextFlags_AutoSelectAll)) {
      changed = true;
   }

   if (show_clear_button) {
      ImGui::SameLine();

      if (ps_md_button(PS_ICON_CANCEL "##clear_filter", ImVec2(ImGui::GetFrameHeight(), 0.0f))) {
         filter[0] = '\0';
         changed = true;
      }
   }

   return changed;
}

bool rs_checkbox_tristate(const char *label, int *value) {
   bool mixed = *value > 1;
   bool checked = *value != 0;

   ImGui::PushItemFlag(ImGuiItemFlags_MixedValue, mixed);
   bool changed = ps_md_checkbox(label, &checked);

   if (changed) {
      *value = checked ? 1 : (mixed ? 0 : 2);
   }

   ImGui::PopItemFlag();

   return changed;
}

bool rs_folder_button(const char *id, float size) {
   std::string label = std::string(PS_ICON_FOLDER) + id;

   return ps_md_button(label.c_str(), ImVec2(size, size));
}

bool rs_popup_button(const char *label, float width) {
   if (ps_md_button(label, ImVec2(width, 0.0f))) {
      ImGui::OpenPopup(label);
   }

   return ImGui::BeginPopup(label);
}

bool rs_toggle_button(const char *label, bool *value, float width) {
   bool was_on = *value;

   if (was_on) {
      ImGui::PushStyleColor(ImGuiCol_Button, ImGui::GetStyle().Colors[ImGuiCol_ButtonActive]);
   }

   bool pressed = ps_md_button(label, ImVec2(width, 0.0f));

   if (was_on) {
      ImGui::PopStyleColor();
   }

   if (pressed) {
      *value = !*value;
   }

   return pressed;
}

bool rs_confirm_button(const char *label, float width, const char *message) {
   bool confirmed = false;

   if (!rs_popup_button(label, width)) {
      return false;
   }

   ImGui::TextUnformatted(message);

   // The two buttons are SameLine apart, which leaves ItemSpacing between them.
   // Measuring with any other gap makes the row wider than the popup it is in at
   // some scales, and an auto-sizing popup then grows a pixel every frame.
   float button_width = std::floor((ImGui::GetContentRegionAvail().x - ImGui::GetStyle().ItemSpacing.x) / 2.0f);

   if (ps_md_button(PS_ICON_OK " Yes", ImVec2(button_width, 0.0f))) {
      ImGui::CloseCurrentPopup();
      confirmed = true;
   }

   ImGui::SameLine();

   if (ps_md_button(PS_ICON_CANCEL " No", ImVec2(button_width, 0.0f))) {
      ImGui::CloseCurrentPopup();
   }

   ImGui::EndPopup();

   return confirmed;
}

static void label_after_widget(const char *label) {
   bool has_visible_label = ImGui::FindRenderedTextEnd(label) != label;

   if (has_visible_label) {
      ImGui::SameLine(0.0f, ImGui::GetStyle().ItemInnerSpacing.x);
      ps_md_text_fit(label, ImGui::FindRenderedTextEnd(label));
   }
}

bool rs_combo_with_buttons(const char *label, const char *const *items, int count, int *value) {
   bool changed = false;

   float button_size = ImGui::GetFrameHeight();
   float button_spacing = ImGui::GetStyle().ItemInnerSpacing.x;
   float item_width = ImGui::CalcItemWidth() - 2.0f * (button_spacing + button_size);

   bool has_value = *value >= 0 && *value < count;

   ImGui::BeginGroup();
   ImGui::PushID(label);
   ImGui::SetNextItemWidth(item_width);

   if (ImGui::BeginCombo("##value", has_value ? items[*value] : nullptr)) {
      for (int index = 0; index < count; index += 1) {
         ImGui::PushID(index);

         bool selected = *value == index;

         if (ImGui::Selectable(items[index], selected)) {
            *value = index;
            changed = true;
         }

         if (selected) {
            ImGui::SetItemDefaultFocus();
         }

         ImGui::PopID();
      }

      ImGui::EndCombo();
   }

   ImGui::BeginDisabled(count == 0);
   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_step_button(false, ImVec2(button_size, 0.0f))) {
      *value = *value <= 0 ? count - 1 : *value - 1;
      changed = true;
   }

   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_step_button(true, ImVec2(button_size, 0.0f))) {
      *value = *value >= count - 1 ? 0 : *value + 1;
      changed = true;
   }

   ImGui::EndDisabled();
   ImGui::PopID();
   label_after_widget(label);
   ImGui::EndGroup();

   return changed;
}

// ReShade's ui_items annotation lists entries separated by '\0'. A last entry
// without its terminator still counts, so a list written without the final
// "\0" loses nothing.
static std::vector<std::string> split_items(std::string_view items) {
   std::vector<std::string> entries;
   size_t offset = 0;

   while (offset < items.size()) {
      size_t next = items.find('\0', offset);

      if (next == std::string_view::npos) {
         next = items.size();
      }

      entries.emplace_back(items.substr(offset, next - offset));
      offset = next + 1;
   }

   return entries;
}

bool rs_radio_list(const char *label, std::string_view items, int *value) {
   bool changed = false;
   float item_width = ImGui::CalcItemWidth();
   std::vector<std::string> entries = split_items(items);

   ImGui::BeginGroup();

   for (size_t index = 0; index < entries.size(); index++) {
      changed |= ps_md_radio_button(entries[index].c_str(), value, static_cast<int>(index));
   }

   if (ImGui::FindRenderedTextEnd(label) != label) {
      ImGui::SameLine(item_width, ImGui::GetStyle().ItemInnerSpacing.x);
      ps_md_text_fit(label, ImGui::FindRenderedTextEnd(label));
   }

   ImGui::EndGroup();

   return changed;
}

bool rs_checkbox_list(const char *label, std::string_view items, unsigned int *values, int components) {
   if (items.empty()) {
      bool checked = values[0] != 0;
      bool changed = ps_md_checkbox(label, &checked);

      if (changed) {
         values[0] = checked ? 1u : 0u;
      }

      return changed;
   }

   bool changed = false;
   float item_width = ImGui::CalcItemWidth();
   std::vector<std::string> entries = split_items(items);

   ImGui::BeginGroup();

   for (size_t index = 0; index < entries.size() && index < static_cast<size_t>(components); index++) {
      bool checked = values[index] != 0;

      if (ps_md_checkbox(entries[index].c_str(), &checked)) {
         values[index] = checked ? 1u : 0u;
         changed = true;
      }
   }

   if (ImGui::FindRenderedTextEnd(label) != label) {
      ImGui::SameLine(item_width, ImGui::GetStyle().ItemInnerSpacing.x);
      ps_md_text_fit(label, ImGui::FindRenderedTextEnd(label));
   }

   ImGui::EndGroup();

   return changed;
}

static bool step_through_items(int count, int *value, float button_size, float button_spacing) {
   bool changed = false;

   ImGui::BeginDisabled(count == 0);
   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_step_button(false, ImVec2(button_size, 0.0f))) {
      *value = *value <= 0 ? count - 1 : *value - 1;
      changed = true;
   }

   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_step_button(true, ImVec2(button_size, 0.0f))) {
      *value = *value >= count - 1 ? 0 : *value + 1;
      changed = true;
   }

   ImGui::EndDisabled();

   return changed;
}

static bool select_from_items(const std::vector<std::string> &entries, int *value) {
   bool changed = false;

   for (int index = 0; index < static_cast<int>(entries.size()); index++) {
      ImGui::PushID(index);

      bool selected = *value == index;

      if (ImGui::Selectable(entries[static_cast<size_t>(index)].c_str(), &selected)) {
         *value = index;
         changed = true;
      }

      if (selected) {
         ImGui::SetItemDefaultFocus();
      }

      ImGui::PopID();
   }

   return changed;
}

bool rs_list_with_buttons(const char *label, std::string_view items, int *value) {
   bool changed = false;

   float button_size = ImGui::GetFrameHeight();
   float button_spacing = ImGui::GetStyle().ItemInnerSpacing.x;
   float item_width = ImGui::CalcItemWidth() - 2.0f * (button_spacing + button_size);

   std::vector<std::string> entries = split_items(items);
   int count = static_cast<int>(entries.size());
   bool has_value = *value >= 0 && *value < count;

   ImGui::BeginGroup();
   ImGui::BeginGroup();
   ImGui::PushID(label);

   ImVec2 hover_position = ImGui::GetCursorScreenPos();
   hover_position.y += button_size;

   ImGui::SetNextItemWidth(item_width);

   if (ImGui::BeginCombo("##value", has_value ? entries[static_cast<size_t>(*value)].c_str() : nullptr,
                         ImGuiComboFlags_NoArrowButton)) {
      changed |= select_from_items(entries, value);
      ImGui::EndCombo();
   }

   changed |= step_through_items(count, value, button_size, button_spacing);

   ImGui::PopID();
   ImGui::EndGroup();

   bool is_hovered = ImGui::IsItemHovered();

   label_after_widget(label);
   ImGui::EndGroup();

   // ReShade shows the whole list under the widget while it is hovered.
   if (is_hovered) {
      const ImGuiStyle &style = ImGui::GetStyle();
      float list_height = (ImGui::GetFontSize() + style.ItemSpacing.y) * 8.0f - style.ItemSpacing.y
         + style.WindowPadding.y * 2.0f;

      ImGui::SetNextWindowPos(hover_position);
      ImGui::SetNextWindowSizeConstraints(ImVec2(item_width, 0.0f), ImVec2(FLT_MAX, list_height));
      ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(style.FramePadding.x, style.WindowPadding.y));
      ImGui::Begin("##spinner_items", nullptr,
                   ImGuiWindowFlags_NoInputs | ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoMove
                      | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoSavedSettings
                      | ImGuiWindowFlags_AlwaysAutoResize);
      ImGui::PopStyleVar();

      for (int index = 0; index < count; index++) {
         bool selected = *value == index;

         ImGui::Selectable(entries[static_cast<size_t>(index)].c_str(), selected);

         if (selected) {
            ImGui::SetScrollHereY();
         }
      }

      ImGui::End();
   }

   return changed;
}

bool rs_combo_with_buttons(const char *label, std::string_view items, int *value) {
   bool changed = false;

   float button_size = ImGui::GetFrameHeight();
   float button_spacing = ImGui::GetStyle().ItemInnerSpacing.x;
   float item_width = ImGui::CalcItemWidth() - 2.0f * (button_spacing + button_size);

   std::vector<std::string> entries = split_items(items);
   int count = static_cast<int>(entries.size());
   bool has_value = *value >= 0 && *value < count;

   ImGui::BeginGroup();
   ImGui::PushID(label);
   ImGui::SetNextItemWidth(item_width);

   if (ImGui::BeginCombo("##value", has_value ? entries[static_cast<size_t>(*value)].c_str() : nullptr)) {
      changed |= select_from_items(entries, value);
      ImGui::EndCombo();
   }

   changed |= step_through_items(count, value, button_size, button_spacing);

   ImGui::PopID();
   label_after_widget(label);
   ImGui::EndGroup();

   return changed;
}

bool rs_combo_with_buttons(const char *label, bool *value) {
   static const char kOffOn[] = "Off\0On\0";
   int current = *value ? 1 : 0;
   bool changed = rs_combo_with_buttons(label, std::string_view(kOffOn, sizeof(kOffOn) - 1), &current);

   *value = current != 0;

   return changed;
}

// ReShade's slider_with_buttons and drag_with_buttons: one widget per
// component, each with step buttons when the row is wide enough, otherwise a
// single pair of buttons stepping every component. Holding Ctrl lets the
// buttons step past the limits; holding Shift hides the per-component
// buttons.
template <typename T>
static bool scalar_with_buttons(bool drag, const char *label, ImGuiDataType data_type, T *value, int components,
                                T step, T minimum, T maximum, const char *format) {
   bool changed = false;

   float button_size = ImGui::GetFrameHeight();
   float button_spacing = ImGui::GetStyle().ItemInnerSpacing.x;
   float item_width = ImGui::CalcItemWidth();
   float item_width_with_buttons = item_width - static_cast<float>(components) * 2.0f * (button_spacing + button_size);

   bool with_buttons = item_width_with_buttons > 50.0f * static_cast<float>(components) && !ImGui::GetIO().KeyShift;
   bool ignore_limits = ImGui::GetIO().KeyCtrl;

   auto step_down = [&](int component) {
      value[component] = ps_step_value(value[component], step, false, minimum, maximum, ignore_limits);
   };

   auto step_up = [&](int component) {
      value[component] = ps_step_value(value[component], step, true, minimum, maximum, ignore_limits);
   };

   ImGui::BeginGroup();
   ImGui::PushID(label);
   ImGui::PushMultiItemsWidths(components,
                               with_buttons ? item_width_with_buttons : item_width - 2.0f * (button_spacing + button_size));

   for (int component = 0; component < components; component++) {
      ImGui::PushID(component);

      if (component > 0) {
         ImGui::SameLine(0.0f, button_spacing);
      }

      if (drag) {
         changed |= ps_md_drag_scalar("##value", data_type, value + component, static_cast<float>(step), &minimum,
                                      &maximum, format);
      } else {
         changed |= ps_md_slider_scalar("##value", data_type, value + component, &minimum, &maximum, format);
      }

      ImGui::PopItemWidth();

      if (with_buttons) {
         ImGui::PushItemFlag(ImGuiItemFlags_ButtonRepeat, true);
         ImGui::SameLine(0.0f, button_spacing);

         bool can_step_down = ignore_limits || value[component] > minimum;

         if (ps_md_step_button(false, ImVec2(button_size, 0.0f), ImGuiButtonFlags_PressedOnClick) && can_step_down) {
            step_down(component);
            changed = true;
         }

         ImGui::SameLine(0.0f, button_spacing);

         bool can_step_up = ignore_limits || value[component] < maximum;

         if (ps_md_step_button(true, ImVec2(button_size, 0.0f), ImGuiButtonFlags_PressedOnClick) && can_step_up) {
            step_up(component);
            changed = true;
         }

         ImGui::PopItemFlag();
      }

      ImGui::PopID();
   }

   if (!with_buttons) {
      ImGui::PushItemFlag(ImGuiItemFlags_ButtonRepeat, true);
      ImGui::SameLine(0.0f, button_spacing);

      bool can_step_down = ignore_limits || value[0] > minimum;

      if (ps_md_step_button(false, ImVec2(button_size, 0.0f), ImGuiButtonFlags_PressedOnClick) && can_step_down) {
         for (int component = 0; component < components; component++) {
            step_down(component);
         }

         changed = true;
      }

      ImGui::SameLine(0.0f, button_spacing);

      bool can_step_up = ignore_limits || value[0] < maximum;

      if (ps_md_step_button(true, ImVec2(button_size, 0.0f), ImGuiButtonFlags_PressedOnClick) && can_step_up) {
         for (int component = 0; component < components; component++) {
            step_up(component);
         }

         changed = true;
      }

      ImGui::PopItemFlag();
   }

   ImGui::PopID();
   label_after_widget(label);
   ImGui::EndGroup();

   return changed;
}

static bool typed_scalar_with_buttons(bool drag, const char *label, ImGuiDataType data_type, void *value,
                                      int components, const void *step, const void *minimum, const void *maximum,
                                      const char *format) {
   switch (data_type) {
      case ImGuiDataType_S32:
         return scalar_with_buttons<ImS32>(drag, label, data_type, static_cast<ImS32 *>(value), components,
                                           *static_cast<const ImS32 *>(step), *static_cast<const ImS32 *>(minimum),
                                           *static_cast<const ImS32 *>(maximum), format);
      case ImGuiDataType_U32:
         return scalar_with_buttons<ImU32>(drag, label, data_type, static_cast<ImU32 *>(value), components,
                                           *static_cast<const ImU32 *>(step), *static_cast<const ImU32 *>(minimum),
                                           *static_cast<const ImU32 *>(maximum), format);
      case ImGuiDataType_Float:
         return scalar_with_buttons<float>(drag, label, data_type, static_cast<float *>(value), components,
                                           *static_cast<const float *>(step), *static_cast<const float *>(minimum),
                                           *static_cast<const float *>(maximum), format);
      default:
         return false;
   }
}

bool rs_slider_with_buttons(const char *label, ImGuiDataType data_type, void *value, int components,
                            const void *step, const void *minimum, const void *maximum, const char *format) {
   return typed_scalar_with_buttons(false, label, data_type, value, components, step, minimum, maximum, format);
}

bool rs_drag_with_buttons(const char *label, ImGuiDataType data_type, void *value, int components,
                          const void *step, const void *minimum, const void *maximum, const char *format) {
   return typed_scalar_with_buttons(true, label, data_type, value, components, step, minimum, maximum, format);
}

bool rs_slider_float_with_buttons(const char *label, float *value, float step, float minimum,
                                  float maximum, const char *format) {
   return scalar_with_buttons<float>(false, label, ImGuiDataType_Float, value, 1, step, minimum, maximum, format);
}

bool rs_slider_int_with_buttons(const char *label, int *value, int step, int minimum, int maximum) {
   return scalar_with_buttons<int>(false, label, ImGuiDataType_S32, value, 1, step, minimum, maximum, "%d");
}

bool rs_slider_for_alpha_value(const char *label, float *value) {
   float button_size = ImGui::GetFrameHeight();
   float button_spacing = ImGui::GetStyle().ItemInnerSpacing.x;

   ImGui::BeginGroup();
   ImGui::PushID(label);

   ImGui::SetNextItemWidth(ImGui::CalcItemWidth() - (button_spacing + button_size));
   bool changed = ps_md_slider_float("##value", value, 0.0f, 1.0f);

   ImGui::SameLine(0.0f, button_spacing);
   ImGui::ColorButton("##preview", ImVec4(1.0f, 1.0f, 1.0f, *value),
                      ImGuiColorEditFlags_NoOptions | ImGuiColorEditFlags_NoPicker);

   ImGui::PopID();
   label_after_widget(label);
   ImGui::EndGroup();

   return changed;
}

bool rs_path_list(const char *label, std::vector<std::string> &paths) {
   static ImGuiID focus_list = 0;

   bool changed = false;
   float button_size = ImGui::GetFrameHeight();
   float button_spacing = ImGui::GetStyle().ItemInnerSpacing.x;
   float item_width = ImGui::CalcItemWidth();
   float item_height = ImGui::GetFrameHeightWithSpacing();

   ImGui::BeginGroup();
   ImGui::PushID(label);

   ImGuiID list_id = ImGui::GetID("##paths");
   float list_height = static_cast<float>(paths.size() + 1) * item_height;

   if (ImGui::BeginChild("##paths", ImVec2(item_width, list_height), ImGuiChildFlags_None,
                         ImGuiWindowFlags_NoScrollWithMouse)) {
      for (int index = 0; index < static_cast<int>(paths.size()); index++) {
         ImGui::PushID(index);

         char buffer[1024];
         std::snprintf(buffer, sizeof(buffer), "%s", paths[static_cast<size_t>(index)].c_str());

         bool focuses_new_row = focus_list == list_id && index + 1 == static_cast<int>(paths.size());

         if (focuses_new_row) {
            ImGui::SetKeyboardFocusHere();
            focus_list = 0;
         }

         ImGui::SetNextItemWidth(ImGui::GetContentRegionAvail().x - (button_spacing + button_size));

         if (ImGui::InputText("##path", buffer, sizeof(buffer))) {
            paths[static_cast<size_t>(index)] = buffer;
            changed = true;
         }

         ImGui::SameLine(0.0f, button_spacing);

         if (ps_md_button(PS_ICON_MINUS, ImVec2(button_size, 0.0f))) {
            paths.erase(paths.begin() + index);
            index--;
            changed = true;
         }

         ImGui::PopID();
      }

      ImGui::Dummy(ImVec2(0.0f, 0.0f));
      ImGui::SameLine(0.0f, ImGui::GetContentRegionAvail().x - button_size);

      if (ps_md_button(PS_ICON_PLUS, ImVec2(button_size, 0.0f))) {
         paths.emplace_back();
         focus_list = list_id;
         changed = true;
      }
   }

   ImGui::EndChild();
   ImGui::PopID();
   label_after_widget(label);
   ImGui::EndGroup();

   return changed;
}

// ReShade centres a category label by padding it with spaces to the item width
// and keeps the widget id stable with "###" so the padding can change freely.
bool rs_category_header(const char *label) {
   const char *label_end = ImGui::FindRenderedTextEnd(label);
   float label_width = ImGui::CalcTextSize(label, label_end).x;
   float space_width = ImGui::CalcTextSize(" ").x;
   float padding_width = (ImGui::CalcItemWidth() - label_width - 45.0f) / 2.0f;

   int space_count = 0;

   for (float filled = 0.0f; filled < padding_width && space_count < 120; filled += space_width) {
      space_count += 1;
   }

   char padded[256];
   std::snprintf(padded, sizeof(padded), "%*s%.*s###%s", space_count, "",
                 static_cast<int>(label_end - label), label, label);

   return ImGui::TreeNodeEx(padded, ImGuiTreeNodeFlags_NoTreePushOnOpen | ImGuiTreeNodeFlags_DefaultOpen);
}
