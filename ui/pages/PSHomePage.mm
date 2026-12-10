// Translated from ReShade source/runtime_gui.cpp (draw_gui_home,
// draw_technique_editor, and draw_variable_editor).
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
// See third_party/reshade/LICENSE.md.

#include "PSHomePage.h"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <cctype>
#include <cfloat>
#include <climits>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <filesystem>
#include <limits>
#include <string>
#include <utility>
#include <vector>

#include "PSDiagnostics.h"
#include "PSFXRuntime.h"
#include "PSFXKeys.h"
#include "PSFinder.h"
#include "PSInput.h"
#include "PSOverlayIcons.h"
#include "PSOverlayPrefs.h"
#include "PSOverlayTheme.h"
#include "PSReShadeWidgets.h"
#include "PSRecordingControls.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"

namespace fs = std::filesystem;

using Definitions = std::vector<std::pair<std::string, std::string>>;

namespace {

constexpr float kAutoSaveButtonSpacing = 2.0f;

struct HomeState {
   char effect_filter[64] = "";
   size_t focused_effect = SIZE_MAX;
   size_t pinned_effect = SIZE_MAX;
   size_t selected_position = SIZE_MAX;
   bool variable_height_dirty = false;

   // ReShade's expanded state: bit 1 is the target (expanded or collapsed)
   // and bit 0 asks the next frame to apply it to every effect section.
   unsigned int expanded_state = 2;

   Definitions global_definitions_edit;
   Definitions preset_definitions_edit;
   bool global_definitions_modified = false;
   bool preset_definitions_modified = false;
   bool definitions_popup_open = false;

   bool inherit_current_preset = true;
   char new_preset_name[260] = "";
   std::vector<fs::path> preset_files;

   std::string preset_name;
};

HomeState &home() {
   static HomeState *state = new HomeState();

   return *state;
}

// Reloads scan every search path and read every preset from disk, which takes
// too long for the render thread that draws the overlay.
void run_in_background(void (^work)(void)) {
   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), work);
}

bool effect_is_compiled(PSFXEffectStatus status) {
   return status != PSFXEffectStatus::discovered && status != PSFXEffectStatus::failed;
}

bool effect_is_loading(PSFXEffectStatus status) {
   return status == PSFXEffectStatus::compiling || status == PSFXEffectStatus::building;
}

// Effect errors name the full path of every file; the overlay shows the file
// name, as ReShade does.
std::string readable_errors(const std::string &errors) {
   std::string readable;
   size_t offset = 0;

   while (offset < errors.size()) {
      size_t end = errors.find('\n', offset);

      if (end == std::string::npos) {
         end = errors.size();
      }

      std::string line = errors.substr(offset, end - offset);
      size_t location = line.find('(');
      bool names_file = location != std::string::npos && location > 0 && line[0] == '/';

      if (names_file) {
         line = fs::path(line.substr(0, location)).filename().u8string() + line.substr(location);
      }

      if (!line.empty()) {
         readable += line + '\n';
      }

      offset = end + 1;
   }

   return readable;
}

const char *special_key_name(uint32_t code) {
   switch (code) {
      case 0x01: return "Left Mouse";
      case 0x02: return "Right Mouse";
      case 0x04: return "Middle Mouse";
      case 0x05: return "Mouse 4";
      case 0x06: return "Mouse 5";
      case 0x08: return "Backspace";
      case 0x09: return "Tab";
      case 0x0D: return "Enter";
      case 0x10: return "Shift";
      case 0x11: return "Control";
      case 0x12: return "Alt";
      case 0x13: return "Pause";
      case 0x14: return "Caps Lock";
      case 0x1B: return "Escape";
      case 0x20: return "Space";
      case 0x21: return "Page Up";
      case 0x22: return "Page Down";
      case 0x23: return "End";
      case 0x24: return "Home";
      case 0x25: return "Left Arrow";
      case 0x26: return "Up Arrow";
      case 0x27: return "Right Arrow";
      case 0x28: return "Down Arrow";
      case 0x2C: return "Print Screen";
      case 0x2D: return "Insert";
      case 0x2E: return "Delete";
      case 0x6A: return "Numpad *";
      case 0x6B: return "Numpad +";
      case 0x6D: return "Numpad -";
      case 0x6E: return "Numpad .";
      case 0x6F: return "Numpad /";
      case 0x90: return "Num Lock";
      case 0x91: return "Scroll Lock";
      case 0xBA: return ";";
      case 0xBB: return "=";
      case 0xBC: return ",";
      case 0xBD: return "-";
      case 0xBE: return ".";
      case 0xBF: return "/";
      case 0xC0: return "`";
      case 0xDB: return "[";
      case 0xDC: return "\\";
      case 0xDD: return "]";
      case 0xDE: return "'";
      default: return nullptr;
   }
}

// Key codes are Windows virtual-key codes, as presets store them.
std::string key_code_name(uint32_t code) {
   char name[32];
   bool is_digit = code >= 0x30 && code <= 0x39;
   bool is_letter = code >= 0x41 && code <= 0x5A;
   bool is_numpad = code >= 0x60 && code <= 0x69;
   bool is_function = code >= 0x70 && code <= 0x87;
   const char *special = special_key_name(code);

   if (is_digit || is_letter) {
      snprintf(name, sizeof(name), "%c", static_cast<char>(code));
   } else if (is_numpad) {
      snprintf(name, sizeof(name), "Numpad %u", code - 0x60);
   } else if (is_function) {
      snprintf(name, sizeof(name), "F%u", code - 0x6F);
   } else if (special != nullptr) {
      snprintf(name, sizeof(name), "%s", special);
   } else {
      snprintf(name, sizeof(name), "Key 0x%02X", code);
   }

   return name;
}

// ReShade's key data: the Windows virtual-key code, then Ctrl, Shift, and Alt.
std::string key_name(const uint32_t key[4]) {
   std::string name;

   if (key[1] != 0) {
      name += "Ctrl + ";
   }

   if (key[2] != 0) {
      name += "Shift + ";
   }

   if (key[3] != 0) {
      name += "Alt + ";
   }

   return name + key_code_name(key[0]);
}

// ReShade centres category labels in tree mode by padding them with spaces.
std::string centred_label(const std::string &label) {
   float space_width = ImGui::CalcTextSize(" ").x;
   float width = (ImGui::CalcItemWidth() - ImGui::CalcTextSize(label.c_str()).x - 45.0f) / 2.0f;
   size_t spaces = 0;

   for (float filled = 0.0f; filled < width && spaces < 200; filled += space_width) {
      spaces++;
   }

   return std::string(spaces, ' ') + label;
}

// Printf formats come from annotations; a lone '%' in them would read a
// missing argument.
std::string escaped_units(std::string_view units) {
   std::string escaped;

   for (char character : units) {
      escaped += character;

      if (character == '%') {
         escaped += '%';
      }
   }

   return escaped;
}

bool is_default_value(const PSFXVariable &variable, const reshadefx::constant &value) {
   const reshadefx::type &type = variable.info.type;
   const reshadefx::constant &initial = variable.info.initializer_value;
   size_t components = std::min<size_t>(type.components(), 16);

   if (type.is_boolean()) {
      for (size_t index = 0; index < components; index++) {
         if ((value.as_uint[index] != 0) != (initial.as_uint[index] != 0)) {
            return false;
         }
      }

      return true;
   }

   if (type.is_integral()) {
      return std::memcmp(value.as_int, initial.as_int, components * sizeof(int)) == 0;
   }

   float threshold = ps_fx_annotation_float(variable.info.annotations, "ui_step", 0, 0.001f) * 0.75f + FLT_EPSILON;

   for (size_t index = 0; index < components; index++) {
      if (std::abs(value.as_float[index] - initial.as_float[index]) >= threshold) {
         return false;
      }
   }

   return true;
}

void read_value(const PSFXUniformStore &store, size_t index, reshadefx::constant &value) {
   const reshadefx::type &type = store.variables()[index].info.type;
   size_t components = std::min<size_t>(type.components(), 16);

   if (type.is_floating_point()) {
      store.get_floats(index, value.as_float, components);
   } else if (type.is_signed()) {
      store.get_ints(index, value.as_int, components);
   } else {
      store.get_uints(index, value.as_uint, components);
   }
}

void write_value(PSFXUniformStore &store, size_t index, const reshadefx::constant &value) {
   const reshadefx::type &type = store.variables()[index].info.type;
   size_t components = std::min<size_t>(type.components(), 16);

   if (type.is_floating_point()) {
      store.set_floats(index, value.as_float, components);
   } else if (type.is_signed()) {
      store.set_ints(index, value.as_int, components);
   } else {
      store.set_uints(index, value.as_uint, components);
   }
}

bool resets_with_effect(const PSFXVariable &variable) {
   return variable.special == PSFXSpecial::none && ps_fx_annotation_uint(variable.info.annotations, "noreset") == 0;
}

// Effects such as qUINT mark ranged values "drag", which ReShade draws as a
// number box without a slider bar. With the interface preference on, a drag
// with both limits is drawn as ReShade's slider with step buttons instead.
bool drag_shows_as_slider(const std::vector<reshadefx::annotation> &annotations, std::string_view ui_type) {
   bool is_drag = ui_type == "drag";
   bool has_range = ps_fx_has_annotation(annotations, "ui_min") && ps_fx_has_annotation(annotations, "ui_max");

   return is_drag && has_range && ps_overlay_prefs()->drag_as_slider;
}

bool draw_bool_widget(const PSFXVariable &variable, const char *label, std::string_view ui_type,
                      reshadefx::constant &value) {
   const auto &annotations = variable.info.annotations;
   int components = static_cast<int>(std::min<size_t>(variable.info.type.components(), 16));

   if (ui_type == "button") {
      if (ps_md_button(label, ImVec2(ImGui::CalcItemWidth(), 0.0f))) {
         value.as_uint[0] = 1;
         return true;
      }

      // A pressed button reads as true for one frame only.
      if (value.as_uint[0] != 0) {
         value.as_uint[0] = 0;
         return true;
      }

      return false;
   }

   if (ui_type == "combo") {
      bool checked = value.as_uint[0] != 0;
      bool changed = rs_combo_with_buttons(label, &checked);

      value.as_uint[0] = checked ? 1u : 0u;

      return changed;
   }

   return rs_checkbox_list(label, ps_fx_annotation_string(annotations, "ui_items"), value.as_uint, components);
}

bool draw_integer_widget(const PSFXVariable &variable, const char *label, std::string_view ui_type,
                         reshadefx::constant &value) {
   const reshadefx::type &type = variable.info.type;
   const auto &annotations = variable.info.annotations;
   bool is_slider = ui_type == "slider" || drag_shows_as_slider(annotations, ui_type);
   bool is_signed = type.is_signed();
   ImGuiDataType data_type = is_signed ? ImGuiDataType_S32 : ImGuiDataType_U32;
   int rows = static_cast<int>(std::max(1u, std::min(type.rows, 4u)));

   int signed_minimum = ps_fx_annotation_int(annotations, "ui_min", 0, is_slider ? 0 : INT_MIN);
   int signed_maximum = ps_fx_annotation_int(annotations, "ui_max", 0, is_slider ? 1 : INT_MAX);
   int signed_step = ps_fx_annotation_int(annotations, "ui_step", 0, 1);
   unsigned int unsigned_minimum = ps_fx_annotation_uint(annotations, "ui_min", 0, 0u);
   unsigned int unsigned_maximum = ps_fx_annotation_uint(annotations, "ui_max", 0, is_slider ? 1u : UINT_MAX);
   unsigned int unsigned_step = ps_fx_annotation_uint(annotations, "ui_step", 0, 1u);

   const void *minimum = is_signed ? static_cast<const void *>(&signed_minimum) : &unsigned_minimum;
   const void *maximum = is_signed ? static_cast<const void *>(&signed_maximum) : &unsigned_maximum;
   const void *step = is_signed ? static_cast<const void *>(&signed_step) : &unsigned_step;

   std::string format = std::string(is_signed ? "%d" : "%u")
      + escaped_units(ps_fx_annotation_string(annotations, "ui_units"));
   std::string_view items = ps_fx_annotation_string(annotations, "ui_items");

   if (is_slider) {
      return rs_slider_with_buttons(label, data_type, value.as_int, rows, step, minimum, maximum, format.c_str());
   }

   if (ui_type == "drag") {
      bool without_step = ps_fx_annotation_int(annotations, "ui_step") == 0;

      if (without_step) {
         return ImGui::DragScalarN(label, data_type, value.as_int, rows, 1.0f, minimum, maximum, format.c_str());
      }

      return rs_drag_with_buttons(label, data_type, value.as_int, rows, step, minimum, maximum, format.c_str());
   }

   if (ui_type == "list") {
      return rs_list_with_buttons(label, items, &value.as_int[0]);
   }

   if (ui_type == "combo") {
      return rs_combo_with_buttons(label, items, &value.as_int[0]);
   }

   if (ui_type == "radio") {
      return rs_radio_list(label, items, &value.as_int[0]);
   }

   if (type.is_matrix()) {
      bool changed = false;

      for (unsigned int row = 0; row < type.rows && row < 4; row++) {
         std::string row_label = std::string(label) + " [row " + std::to_string(row) + ']';
         changed |= ImGui::InputScalarN(row_label.c_str(), data_type, &value.as_int[type.cols * row],
                                        static_cast<int>(type.cols));
      }

      return changed;
   }

   return ImGui::InputScalarN(label, data_type, value.as_int, rows);
}

bool draw_float_widget(const PSFXVariable &variable, const char *label, std::string_view ui_type,
                       reshadefx::constant &value) {
   const reshadefx::type &type = variable.info.type;
   const auto &annotations = variable.info.annotations;
   bool is_slider = ui_type == "slider" || drag_shows_as_slider(annotations, ui_type);
   int rows = static_cast<int>(std::max(1u, std::min(type.rows, 4u)));

   float minimum = ps_fx_annotation_float(annotations, "ui_min", 0,
                                          is_slider ? 0.0f : std::numeric_limits<float>::lowest());
   float maximum = ps_fx_annotation_float(annotations, "ui_max", 0,
                                          is_slider ? 1.0f : std::numeric_limits<float>::max());
   float step = ps_fx_annotation_float(annotations, "ui_step", 0, 0.001f);

   // Display precision follows the step: "%.0f", "%.1f", "%.2f", ...
   std::string format = "%.0f";

   for (float scale = 1.0f; scale * step < 1.0f && format[2] < '9'; scale *= 10.0f) {
      format[2]++;
   }

   format += escaped_units(ps_fx_annotation_string(annotations, "ui_units"));

   if (is_slider) {
      return rs_slider_with_buttons(label, ImGuiDataType_Float, value.as_float, rows, &step, &minimum, &maximum,
                                    format.c_str());
   }

   if (ui_type == "drag") {
      bool without_step = ps_fx_annotation_float(annotations, "ui_step") == 0.0f;

      if (without_step) {
         return ImGui::DragScalarN(label, ImGuiDataType_Float, value.as_float, rows, step, &minimum, &maximum,
                                   format.c_str());
      }

      return rs_drag_with_buttons(label, ImGuiDataType_Float, value.as_float, rows, &step, &minimum, &maximum,
                                  format.c_str());
   }

   // Colours are edited unclamped: HDR effects take components above 1.
   if (ui_type == "color" && type.rows == 1) {
      return rs_slider_for_alpha_value(label, value.as_float);
   }

   if (ui_type == "color" && type.rows == 3) {
      return ImGui::ColorEdit3(label, value.as_float, ImGuiColorEditFlags_NoOptions | ImGuiColorEditFlags_HDR);
   }

   if (ui_type == "color" && type.rows == 4) {
      return ImGui::ColorEdit4(label, value.as_float,
                               ImGuiColorEditFlags_NoOptions | ImGuiColorEditFlags_AlphaBar | ImGuiColorEditFlags_HDR);
   }

   if (type.is_matrix()) {
      bool changed = false;

      for (unsigned int row = 0; row < type.rows && row < 4; row++) {
         std::string row_label = std::string(label) + " [row " + std::to_string(row) + ']';
         changed |= ImGui::InputScalarN(row_label.c_str(), ImGuiDataType_Float, &value.as_float[type.cols * row],
                                        static_cast<int>(type.cols));
      }

      return changed;
   }

   return ImGui::InputScalarN(label, ImGuiDataType_Float, value.as_float, rows);
}

// One uniform: spacing, text, the widget for its type, tooltip, context menu,
// and the reset button. Returns true when the value changed.
bool draw_variable(PSFXUniformStore &store, size_t index) {
   PSFXVariable &variable = store.variables()[index];
   const auto &annotations = variable.info.annotations;
   const reshadefx::type &type = variable.info.type;

   reshadefx::constant value = {};
   read_value(store, index, value);

   bool modified = false;

   for (int spacing = ps_fx_annotation_int(annotations, "ui_spacing"); spacing > 0; spacing--) {
      ImGui::Spacing();
   }

   std::string text(ps_fx_annotation_string(annotations, "ui_text"));

   if (!text.empty()) {
      ImGui::PushTextWrapPos();
      ImGui::TextUnformatted(text.c_str(), text.c_str() + text.size());
      ImGui::PopTextWrapPos();
   }

   ImGui::BeginDisabled(ps_fx_annotation_uint(annotations, "noedit") != 0);

   std::string label(ps_fx_annotation_string(annotations, "ui_label"));

   if (label.empty()) {
      label = variable.info.name;
   }

   std::string_view ui_type = ps_fx_annotation_string(annotations, "ui_type");

   if (type.is_boolean()) {
      modified = draw_bool_widget(variable, label.c_str(), ui_type, value);
   } else if (type.is_integral()) {
      modified = draw_integer_widget(variable, label.c_str(), ui_type, value);
   } else if (type.is_floating_point()) {
      modified = draw_float_widget(variable, label.c_str(), ui_type, value);
   }

   if (modified) {
      write_value(store, index, value);
   }

   ImGui::EndDisabled();

   std::string tooltip(ps_fx_annotation_string(annotations, "ui_tooltip"));
   bool shows_tooltip = !tooltip.empty()
      && ImGui::IsItemHovered(ImGuiHoveredFlags_ForTooltip | ImGuiHoveredFlags_AllowWhenDisabled);

   if (shows_tooltip && ImGui::BeginTooltip()) {
      ImGui::TextUnformatted(tooltip.c_str(), tooltip.c_str() + tooltip.size());
      ImGui::EndTooltip();
   }

   return modified;
}

// The body of one effect section: categories and every visible uniform, as
// ReShade's draw_variable_editor draws them. Runs with the runtime lock held.
bool draw_effect_variables(PSFXUniformStore &store, bool use_tabs) {
   std::vector<PSFXVariable> &variables = store.variables();
   bool any_modified = false;
   bool category_closed = false;
   bool category_visible = true;
   std::string current_category;

   size_t active_variable = 0;
   size_t active_variable_index = SIZE_MAX;
   size_t hovered_variable = 0;
   size_t hovered_variable_index = SIZE_MAX;

   for (size_t index = 0; index < variables.size(); index++) {
      const PSFXVariable &variable = variables[index];
      const auto &annotations = variable.info.annotations;
      bool is_hidden = ps_fx_annotation_int(annotations, "hidden") != 0;

      if (is_hidden || variable.special != PSFXSpecial::none) {
         if (variable.special == PSFXSpecial::overlay_active) {
            active_variable_index = index;
         } else if (variable.special == PSFXSpecial::overlay_hovered) {
            hovered_variable_index = index;
         }

         continue;
      }

      std::string category(ps_fx_annotation_string(annotations, "ui_category"));
      bool is_category_toggle = ps_fx_annotation_uint(annotations, "ui_category_toggle") != 0;

      if (category != current_category) {
         current_category = category;
         category_closed = false;
         category_visible = true;

         if (!current_category.empty()) {
            std::string category_label = current_category;

            if (!use_tabs) {
               // The id stays fixed while the padding changes, and is unique
               // when a category is started more than once.
               category_label = centred_label(current_category) + "###" + current_category + std::to_string(index);
            }

            if (is_category_toggle) {
               uint32_t shown = 0;
               store.get_uints(index, &shown, 1);
               category_visible = shown != 0;
            }

            if (category_visible) {
               ImGuiTreeNodeFlags flags = ImGuiTreeNodeFlags_NoTreePushOnOpen;

               if (ps_fx_annotation_int(annotations, "ui_category_closed") == 0) {
                  flags |= ImGuiTreeNodeFlags_DefaultOpen;
               }

               category_closed = !ImGui::TreeNodeEx(category_label.c_str(), flags);

               if (ImGui::BeginPopupContextItem(category_label.c_str())) {
                  std::string reset_label = PS_ICON_UNDO " Reset all in '" + current_category + "' to default";
                  std::string message = "Do you really want to reset all values in '" + current_category
                     + "' to their defaults?";

                  if (rs_confirm_button(reset_label.c_str(), ImGui::GetContentRegionAvail().x, message.c_str())) {
                     for (size_t other = 0; other < variables.size(); other++) {
                        bool same_category = ps_fx_annotation_string(variables[other].info.annotations,
                                                                     "ui_category") == category;

                        if (same_category && resets_with_effect(variables[other])) {
                           store.reset(other);
                           any_modified = true;
                        }
                     }
                  }

                  ImGui::EndPopup();
               }
            }
         }
      }

      if (category_closed || (!category_visible && !is_category_toggle)) {
         continue;
      }

      ImGui::PushID(static_cast<int>(index));

      bool modified = draw_variable(store, index);

      if (ImGui::IsItemActive()) {
         active_variable = index + 1;
      }

      if (ImGui::IsItemHovered()) {
         hovered_variable = index + 1;
      }

      if (ImGui::BeginPopupContextItem("##context")) {
         if (ps_md_button(PS_ICON_UNDO " Reset to default", ImVec2(18.0f * ImGui::GetFontSize(), 0.0f))) {
            store.reset(index);
            modified = true;
            ImGui::CloseCurrentPopup();
         }

         ImGui::EndPopup();
      }

      reshadefx::constant value = {};
      read_value(store, index, value);

      bool can_reset = !is_default_value(variables[index], value)
         && ps_fx_annotation_uint(annotations, "noreset") == 0;

      if (can_reset) {
         ImGui::SameLine();

         if (ImGui::SmallButton(PS_ICON_UNDO)) {
            store.reset(index);
            modified = true;
         }
      }

      if (variables[index].toggle_key[0] != 0) {
         ImGui::SameLine(ImGui::GetContentRegionAvail().x - 120.0f);
         ImGui::TextDisabled("%s", key_name(variables[index].toggle_key).c_str());
      }

      ImGui::PopID();

      bool saves = ps_fx_annotation_uint(annotations, "nosave") == 0;
      any_modified = any_modified || (modified && saves);
   }

   if (active_variable_index < variables.size()) {
      uint32_t active = static_cast<uint32_t>(active_variable);
      store.set_uints(active_variable_index, &active, 1);
   }

   if (hovered_variable_index < variables.size()) {
      uint32_t hovered = static_cast<uint32_t>(hovered_variable);
      store.set_uints(hovered_variable_index, &hovered, 1);
   }

   return any_modified;
}

Definitions::iterator find_definition(Definitions &definitions, const std::string &name) {
   return std::find_if(definitions.begin(), definitions.end(),
                       [&name](const std::pair<std::string, std::string> &definition) { return definition.first == name; });
}

// The per-effect "Preprocessor definitions" list: the value an effect preset
// sets, else the preset-wide one, else the global one; the hint is the value
// the effect was compiled with. Enter applies; an empty value removes the
// effect's own definition. Changing one recompiles the effect.
void draw_effect_definitions(const PSFXEffectView &effect, bool use_tabs, const Definitions &global_definitions,
                             const Definitions &preset_definitions) {
   if (effect.used_definitions.empty()) {
      return;
   }

   std::string category_label = "Preprocessor definitions";

   if (!use_tabs) {
      category_label = centred_label(category_label) + "###ppdefinitions";
   }

   if (!ImGui::TreeNodeEx(category_label.c_str(), ImGuiTreeNodeFlags_NoTreePushOnOpen | ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   Definitions effect_definitions = effect.preset_definitions;
   Definitions preset_wide = preset_definitions;
   bool effect_changed = false;
   bool preset_changed = false;

   for (const std::pair<std::string, std::string> &definition : effect.used_definitions) {
      auto effect_it = find_definition(effect_definitions, definition.first);
      auto preset_it = find_definition(preset_wide, definition.first);
      auto global_it = std::find_if(global_definitions.begin(), global_definitions.end(),
                                    [&definition](const std::pair<std::string, std::string> &item) {
                                       return item.first == definition.first;
                                    });

      bool in_effect = effect_it != effect_definitions.end();
      bool in_preset = !in_effect && preset_it != preset_wide.end();
      bool in_global = !in_effect && !in_preset && global_it != global_definitions.end();

      char value[256] = "";

      if (in_effect) {
         snprintf(value, sizeof(value), "%s", effect_it->second.c_str());
      } else if (in_preset) {
         snprintf(value, sizeof(value), "%s", preset_it->second.c_str());
      } else if (in_global) {
         snprintf(value, sizeof(value), "%s", global_it->second.c_str());
      }

      ImGui::PushID(definition.first.c_str());

      bool entered = ImGui::InputTextWithHint(definition.first.c_str(), definition.second.c_str(), value, sizeof(value),
                                              ImGuiInputTextFlags_AutoSelectAll | ImGuiInputTextFlags_EnterReturnsTrue);

      if (entered) {
         bool removes = value[0] == '\0';

         if (removes && in_effect) {
            effect_definitions.erase(effect_it);
            effect_changed = true;
         } else if (!removes && in_effect) {
            effect_it->second = value;
            effect_changed = true;
         } else if (!removes) {
            effect_definitions.emplace_back(definition.first, value);
            effect_changed = true;
         }
      }

      bool edited = effect_changed || preset_changed;

      if (!edited && ImGui::BeginPopupContextItem()) {
         if (ps_md_button(PS_ICON_UNDO " Reset to default", ImVec2(18.0f * ImGui::GetFontSize(), 0.0f))) {
            if (in_effect) {
               effect_definitions.erase(effect_it);
               effect_changed = true;
            } else if (in_preset) {
               preset_wide.erase(preset_it);
               preset_changed = true;
            }

            ImGui::CloseCurrentPopup();
         }

         ImGui::EndPopup();
      }

      if (!edited && in_effect) {
         ImGui::SameLine();

         if (ImGui::SmallButton(PS_ICON_UNDO)) {
            effect_definitions.erase(effect_it);
            effect_changed = true;
         }
      }

      ImGui::PopID();

      if (effect_changed || preset_changed) {
         break;
      }
   }

   if (effect_changed) {
      ps_fx_set_effect_definitions(effect.index, effect_definitions);
   }

   if (preset_changed) {
      ps_fx_set_preset_definitions(preset_wide);
   }
}

// ReShade's "Reset all to default": every resettable uniform, the effect's own
// definitions, and preset-wide definitions the effect uses.
void reset_effect_to_defaults(const PSFXEffectView &effect, const Definitions &preset_definitions) {
   ps_fx_edit_uniforms(effect.index, [](PSFXUniformStore &store) {
      for (size_t index = 0; index < store.variables().size(); index++) {
         if (resets_with_effect(store.variables()[index])) {
            store.reset(index);
         }
      }

      return true;
   });

   Definitions preset_wide = preset_definitions;
   size_t before = preset_wide.size();

   for (const std::pair<std::string, std::string> &used : effect.used_definitions) {
      preset_wide.erase(std::remove_if(preset_wide.begin(), preset_wide.end(),
                                       [&used](const std::pair<std::string, std::string> &item) {
                                          return item.first == used.first;
                                       }),
                        preset_wide.end());
   }

   if (preset_wide.size() != before) {
      ps_fx_set_preset_definitions(preset_wide);
   }

   if (!effect.preset_definitions.empty()) {
      ps_fx_set_effect_definitions(effect.index, Definitions());
   }
}

// One line per effect section that has actually been drawn, so a headless run
// can prove the variable editor ran rather than merely surviving the frame.
void record_effect_drawn(const PSFXEffectView &effect) {
   static std::vector<std::string> *drawn = new std::vector<std::string>();

   if (std::find(drawn->begin(), drawn->end(), effect.name) != drawn->end()) {
      return;
   }

   drawn->push_back(effect.name);

   char line[320];
   snprintf(line, sizeof(line), "effect drawn index=%zu name=%s uniforms=%zu", effect.index + 1, effect.name.c_str(),
            effect.uniform_count);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

void variable_section(const PSFXEffectView &effect, bool use_tabs, const Definitions &global_definitions,
                      const Definitions &preset_definitions) {
   HomeState &state = home();

   if (state.focused_effect == effect.index) {
      ImGui::SetScrollHereY(0.0f);
      state.focused_effect = SIZE_MAX;
   }

   record_effect_drawn(effect);

   ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(ImGui::GetStyle().FramePadding.x, 0.0f));

   std::string message = "Do you really want to reset all values in '" + effect.name + "' to their defaults?";
   float reset_width = use_tabs ? ImGui::GetContentRegionAvail().x : ImGui::CalcItemWidth();

   if (rs_confirm_button(PS_ICON_UNDO " Reset all to default", reset_width, message.c_str())) {
      reset_effect_to_defaults(effect, preset_definitions);
   }

   ImGui::PopStyleVar();

   ps_fx_edit_uniforms(effect.index, [use_tabs](PSFXUniformStore &store) {
      return draw_effect_variables(store, use_tabs);
   });

   draw_effect_definitions(effect, use_tabs, global_definitions, preset_definitions);
}

// PS_FX_SHOW_ALL_VARIABLES=1 is a headless probe: every compiled effect shows
// its variables and the editor scrolls one page per frame, so a preview run
// draws every widget of a whole effect library.
bool shows_all_variables(void) {
   static int probe = -1;

   if (probe < 0) {
      const char *value = getenv("PS_FX_SHOW_ALL_VARIABLES");
      probe = value != nullptr && value[0] == '1' ? 1 : 0;
   }

   return probe == 1;
}

void scroll_variables_for_probe(void) {
   static bool reported = false;
   float scroll = ImGui::GetScrollY();
   float maximum = ImGui::GetScrollMaxY();

   if (maximum > 0.0f && scroll >= maximum && !reported) {
      reported = true;

      char line[96];
      snprintf(line, sizeof(line), "variables probe reached end height=%.0f", maximum);
      ps_diag_write("/tmp/prismshade_ui.txt", line);
   }

   ImGui::SetScrollY(std::min(scroll + ImGui::GetWindowHeight() * 0.9f, maximum));
}

// ReShade lists the variables of effects that are rendering. An effect picked
// by the PS_OVERLAY_TAB probe shows too, so headless runs reach it.
bool effect_shows_variables(const PSFXEffectView &effect) {
   bool is_pinned = effect.index == home().pinned_effect || shows_all_variables();
   bool has_content = effect.uniform_count > 0 || !effect.used_definitions.empty();

   return (effect.has_enabled_technique || is_pinned) && effect_is_compiled(effect.status) && has_content;
}

void variable_editor_tree(const std::vector<PSFXEffectView> &effects, const Definitions &global_definitions,
                          const Definitions &preset_definitions) {
   HomeState &state = home();

   for (const PSFXEffectView &effect : effects) {
      if (!effect_shows_variables(effect)) {
         continue;
      }

      bool is_focused = state.focused_effect == effect.index;
      bool applies_expanded_state = (state.expanded_state & 1u) != 0;

      if (is_focused || applies_expanded_state) {
         ImGui::SetNextItemOpen(is_focused || (state.expanded_state >> 1) != 0);
      }

      ImGui::PushID(static_cast<int>(effect.index));

      if (ImGui::TreeNodeEx(effect.name.c_str(), ImGuiTreeNodeFlags_DefaultOpen)) {
         variable_section(effect, false, global_definitions, preset_definitions);
         ImGui::TreePop();
      }

      ImGui::PopID();
   }
}

void variable_editor_tabs(const std::vector<PSFXEffectView> &effects, const Definitions &global_definitions,
                          const Definitions &preset_definitions) {
   HomeState &state = home();
   ImGuiTabBarFlags flags = ImGuiTabBarFlags_TabListPopupButton | ImGuiTabBarFlags_FittingPolicyScroll;

   if (!ImGui::BeginTabBar("##variables", flags)) {
      return;
   }

   for (const PSFXEffectView &effect : effects) {
      if (!effect_shows_variables(effect)) {
         continue;
      }

      bool is_focused = state.focused_effect == effect.index;
      ImGuiTabItemFlags tab_flags = is_focused ? ImGuiTabItemFlags_SetSelected : ImGuiTabItemFlags_None;

      ImGui::PushID(static_cast<int>(effect.index));

      if (ImGui::BeginTabItem(effect.name.c_str(), nullptr, tab_flags)) {
         // A child per tab, so scrolling the variables never moves the tabs.
         ImGui::BeginChild("##tab");
         variable_section(effect, true, global_definitions, preset_definitions);
         ImGui::EndChild();
         ImGui::EndTabItem();
      }

      ImGui::PopID();
   }

   ImGui::EndTabBar();
}

int definition_name_filter(ImGuiInputTextCallbackData *data) {
   bool is_name_character = data->EventChar == '_' || (data->EventChar < 128 && isalnum(data->EventChar) != 0);

   return is_name_character ? 0 : 1;
}

// Returns true when the list changed.
bool definition_list(Definitions &definitions, float content_width) {
   ImGuiStyle &style = ImGui::GetStyle();
   float button_size = ImGui::GetFrameHeight();
   float button_spacing = style.ItemInnerSpacing.x;
   bool modified = false;

   ImGui::Dummy(ImVec2());
   ImGui::SameLine(0.0f, button_spacing);
   ImGui::TextUnformatted("Name");
   ImGui::SameLine(content_width * 0.66666666f, button_spacing);
   ImGui::TextUnformatted("Value");

   for (size_t index = 0; index < definitions.size();) {
      char name[128];
      char value[256];
      snprintf(name, sizeof(name), "%s", definitions[index].first.c_str());
      snprintf(value, sizeof(value), "%s", definitions[index].second.c_str());

      ImGui::PushID(static_cast<int>(index));

      bool changed = false;

      ImGui::SetNextItemWidth(content_width * 0.66666666f - button_spacing);
      changed |= ImGui::InputText("##name", name, sizeof(name),
                                  ImGuiInputTextFlags_CharsNoBlank | ImGuiInputTextFlags_CallbackCharFilter,
                                  definition_name_filter);
      ImGui::SameLine(0.0f, button_spacing);
      ImGui::SetNextItemWidth(content_width * 0.33333333f - (button_spacing + button_size));
      changed |= ImGui::InputText("##value", value, sizeof(value));
      ImGui::SameLine(0.0f, button_spacing);

      std::string message = std::string("Do you really want to remove the preprocessor definition '") + name + "'?";
      bool removed = rs_confirm_button(PS_ICON_MINUS, button_size, message.c_str());

      ImGui::PopID();

      if (removed) {
         definitions.erase(definitions.begin() + static_cast<std::ptrdiff_t>(index));
         modified = true;
         continue;
      }

      if (changed) {
         definitions[index] = {name, value};
         modified = true;
      }

      index++;
   }

   ImGui::Dummy(ImVec2());
   ImGui::SameLine(0.0f, content_width - button_size);

   if (ps_md_button(PS_ICON_PLUS, ImVec2(button_size, 0.0f))) {
      definitions.emplace_back();
      modified = true;
   }

   return modified;
}

// Definitions with an empty name are rows still being typed; ReShade writes
// them out as they are, which leaves "=value" entries in the files.
Definitions named_definitions(const Definitions &definitions) {
   Definitions named;

   for (const auto &definition : definitions) {
      if (!definition.first.empty()) {
         named.push_back(definition);
      }
   }

   return named;
}

void apply_edited_definitions(void) {
   HomeState &state = home();

   if (state.global_definitions_modified) {
      Definitions global = named_definitions(state.global_definitions_edit);

      run_in_background(^{
         PSFXSettings settings = ps_fx_settings();
         settings.global_definitions = global;
         ps_fx_apply_settings(settings);
      });
   }

   if (state.preset_definitions_modified) {
      ps_fx_set_preset_definitions(named_definitions(state.preset_definitions_edit));
   }

   state.global_definitions_modified = false;
   state.preset_definitions_modified = false;
}

// ReShade applies the definitions when the popup closes, so typing a name
// does not recompile every effect on each key.
void definitions_popup(void) {
   HomeState &state = home();
   ImVec2 cursor = ImGui::GetCursorScreenPos();
   ImVec2 popup_position(cursor.x + std::max(0.0f, ImGui::GetContentRegionAvail().x * 0.5f - 200.0f),
                         cursor.y + ImGui::GetFrameHeightWithSpacing());

   if (!rs_popup_button("Edit global preprocessor definitions", ImGui::GetContentRegionAvail().x)) {
      if (state.definitions_popup_open) {
         state.definitions_popup_open = false;
         apply_edited_definitions();
      }

      return;
   }

   if (!state.definitions_popup_open) {
      state.definitions_popup_open = true;
      state.global_definitions_edit = ps_fx_settings().global_definitions;
      state.preset_definitions_edit = ps_fx_preset_definitions();
   }

   ImGui::SetWindowPos(popup_position);

   size_t rows = std::max(state.global_definitions_edit.size(), state.preset_definitions_edit.size()) + 3;
   float popup_height = static_cast<float>(rows) * ImGui::GetFrameHeightWithSpacing();
   popup_height = std::min(popup_height, ImGui::GetIO().DisplaySize.y - popup_position.y - 20.0f);
   popup_height = std::max(popup_height, 42.0f);

   ImGui::BeginChild("##definitions", ImVec2(30.0f * ImGui::GetFontSize(), popup_height));

   float content_width = ImGui::GetContentRegionAvail().x;

   if (ImGui::BeginTabBar("##definition_types", ImGuiTabBarFlags_NoTooltip)) {
      if (ImGui::BeginTabItem("Global")) {
         state.global_definitions_modified |= definition_list(state.global_definitions_edit, content_width);
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Current Preset")) {
         state.preset_definitions_modified |= definition_list(state.preset_definitions_edit, content_width);
         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::EndChild();

   float apply_width = 8.0f * ImGui::GetFontSize();

   ImGui::Dummy(ImVec2());
   ImGui::SameLine(0.0f, content_width - apply_width);

   if (ps_md_button(PS_ICON_OK " Apply", ImVec2(apply_width, 0.0f))) {
      ImGui::CloseCurrentPopup();
   }

   ImGui::EndPopup();
}

void variable_editor(const std::vector<PSFXEffectView> &effects, bool use_tabs) {
   HomeState &state = home();
   Definitions global_definitions = ps_fx_settings().global_definitions;
   Definitions preset_definitions = ps_fx_preset_definitions();

   definitions_popup();

   ImGui::BeginChild("##variables", ImVec2(0.0f, 0.0f), ImGuiChildFlags_NavFlattened);

   if (use_tabs) {
      variable_editor_tabs(effects, global_definitions, preset_definitions);
   } else {
      variable_editor_tree(effects, global_definitions, preset_definitions);
   }

   if (shows_all_variables() && !use_tabs) {
      scroll_variables_for_probe();
   }

   ImGui::EndChild();

   state.expanded_state &= 2u;
}

bool technique_matches_filter(const PSFXTechniqueView &technique) {
   const char *filter = home().effect_filter;

   if (filter[0] == '\0') {
      return true;
   }

   return strcasestr(technique.label.c_str(), filter) != nullptr
      || strcasestr(technique.effect_name.c_str(), filter) != nullptr;
}

void failed_effect_row(const PSFXEffectView &effect, size_t row_id) {
   ImGui::PushID(static_cast<int>(row_id));
   ImGui::PushStyleColor(ImGuiCol_Text, ps_theme_palette().danger);
   ImGui::PushItemFlag(ImGuiItemFlags_Disabled, true);

   std::string label = "[" + effect.name + "] failed to compile";
   bool value = false;
   ps_md_checkbox(label.c_str(), &value);

   ImGui::PopItemFlag();

   bool shows_errors = !effect.errors.empty()
      && ImGui::IsItemHovered(ImGuiHoveredFlags_AllowWhenDisabled | ImGuiHoveredFlags_ForTooltip);

   if (shows_errors && ImGui::BeginTooltip()) {
      std::string errors = readable_errors(effect.errors);
      ImGui::TextUnformatted(errors.c_str(), errors.c_str() + errors.size());
      ImGui::EndTooltip();
   }

   ImGui::PopStyleColor();

   bool opens_menu = ImGui::IsMouseReleased(ImGuiMouseButton_Right)
      && ImGui::IsItemHovered(ImGuiHoveredFlags_AllowWhenBlockedByPopup | ImGuiHoveredFlags_AllowWhenDisabled);

   if (opens_menu) {
      ImGui::OpenPopup("##context", ImGuiPopupFlags_MouseButtonRight);
   }

   if (ImGui::BeginPopup("##context")) {
      if (ps_md_button(PS_ICON_FOLDER " Show in Finder", ImVec2(18.0f * ImGui::GetFontSize(), 0.0f))) {
         ps_finder_reveal_file(effect.path.c_str());
      }

      ImGui::EndPopup();
   }

   ImGui::PopID();
}

std::vector<size_t> technique_ids(const std::vector<PSFXTechniqueView> &techniques) {
   std::vector<size_t> ids;

   ids.reserve(techniques.size());

   for (const PSFXTechniqueView &technique : techniques) {
      ids.push_back(technique.index);
   }

   return ids;
}

void move_in_order(std::vector<size_t> &ids, size_t from, size_t to) {
   size_t id = ids[from];

   ids.erase(ids.begin() + static_cast<std::ptrdiff_t>(from));
   ids.insert(ids.begin() + static_cast<std::ptrdiff_t>(to), id);
}

bool g_key_capture_requested = false;

// ReShade's key_input_box for a technique: click the field, then press the
// key, holding Ctrl, Shift or Alt as wanted. Backspace removes the key.
bool toggle_key_input_box(const char *label, uint32_t key[4]) {
   char name[48];
   std::string current = key[0] != 0 ? key_name(key) : std::string();
   std::snprintf(name, sizeof(name), "%s", current.c_str());

   ImGuiInputTextFlags flags = ImGuiInputTextFlags_ReadOnly | ImGuiInputTextFlags_NoUndoRedo
      | ImGuiInputTextFlags_NoHorizontalScroll;

   ImGui::InputTextWithHint(label, "Click to set keyboard shortcut", name, sizeof(name), flags);

   if (!ImGui::IsItemActive()) {
      ImGui::SetItemTooltip("Click in the field and press any key to change the shortcut to that key or "
                            "press backspace to remove the shortcut.");

      return false;
   }

   g_key_capture_requested = true;

   int code = 0;
   int modifiers = 0;

   if (ps_input_take_captured_key(&code, &modifiers) == 0) {
      return false;
   }

   uint32_t virtual_key = code < 0 ? 0 : ps_fx_virtual_key_from_mac(static_cast<uint16_t>(code));
   bool clears = code < 0;

   if (!clears && virtual_key == 0) {
      return false;
   }

   key[0] = virtual_key;
   key[1] = !clears && (modifiers & PS_KEY_MOD_CTRL) != 0 ? 1u : 0u;
   key[2] = !clears && (modifiers & PS_KEY_MOD_SHIFT) != 0 ? 1u : 0u;
   key[3] = !clears && (modifiers & PS_KEY_MOD_ALT) != 0 ? 1u : 0u;
   ImGui::ClearActiveID();

   return true;
}

// Returns true when the order changed, since the list drawn this frame is
// then stale.
bool technique_row(const std::vector<PSFXTechniqueView> &techniques, const std::vector<PSFXEffectView> &effects,
                   size_t position, size_t &hovered_position) {
   HomeState &state = home();
   const PSFXTechniqueView &technique = techniques[position];
   const PSFXEffectView &effect = effects[technique.effect];
   bool reordered = false;

   ImGui::PushID(static_cast<int>(position));

   bool draw_border = state.selected_position == position;

   if (draw_border) {
      ImGui::Separator();
   }

   ImGui::PushStyleColor(ImGuiCol_Text, ImGui::GetStyleColorVec4(technique.enabled ? ImGuiCol_Text : ImGuiCol_TextDisabled));

   std::string label = technique.label + " [" + technique.effect_name + "]";
   bool status = technique.enabled;
   bool is_blocked = !technique.blocked.empty();

   ImGui::BeginDisabled(is_blocked);

   if (ps_md_checkbox(label.c_str(), &status) && !technique.forced) {
      ps_fx_set_technique_enabled(technique.index, status);
   }

   ImGui::EndDisabled();
   ImGui::PopStyleColor();

   bool has_tooltip = !technique.tooltip.empty() || is_blocked;
   bool shows_tooltip = has_tooltip
      && ImGui::IsItemHovered(ImGuiHoveredFlags_ForTooltip | ImGuiHoveredFlags_AllowWhenDisabled);

   if (shows_tooltip && ImGui::BeginTooltip()) {
      if (is_blocked) {
         ImGui::TextUnformatted(technique.blocked.c_str(), technique.blocked.c_str() + technique.blocked.size());
      }

      if (!technique.tooltip.empty()) {
         ImGui::TextUnformatted(technique.tooltip.c_str(), technique.tooltip.c_str() + technique.tooltip.size());
      }

      ImGui::EndTooltip();
   }

   if (ImGui::IsItemActive()) {
      state.selected_position = position;
   }

   if (ImGui::IsItemClicked()) {
      state.focused_effect = technique.effect;
   }

   if (ImGui::IsItemHovered(ImGuiHoveredFlags_RectOnly | ImGuiHoveredFlags_AllowWhenDisabled)) {
      hovered_position = position;
   }

   if (ImGui::BeginPopupContextItem("##context")) {
      ImGui::TextUnformatted(technique.name.c_str(), technique.name.c_str() + technique.name.size());
      ImGui::Separator();

      uint32_t toggle_key[4];
      std::memcpy(toggle_key, technique.toggle_key, sizeof(toggle_key));
      ImGui::SetNextItemWidth(18.0f * ImGui::GetFontSize());

      if (!technique.forced && toggle_key_input_box("##toggle_key", toggle_key)) {
         ps_fx_set_technique_toggle_key(technique.index, toggle_key);
      }

      bool is_not_top = position > 0;
      bool is_not_bottom = position + 1 < techniques.size();
      float button_width = 18.0f * ImGui::GetFontSize();

      if (is_not_top && ps_md_button("Move to top", ImVec2(button_width, 0.0f))) {
         std::vector<size_t> ids = technique_ids(techniques);
         move_in_order(ids, position, 0);
         ps_fx_set_technique_order(ids);
         reordered = true;
         ImGui::CloseCurrentPopup();
      }

      if (is_not_bottom && ps_md_button("Move to bottom", ImVec2(button_width, 0.0f))) {
         std::vector<size_t> ids = technique_ids(techniques);
         move_in_order(ids, position, ids.size() - 1);
         ps_fx_set_technique_order(ids);
         reordered = true;
         ImGui::CloseCurrentPopup();
      }

      if (is_not_top || is_not_bottom) {
         ImGui::Separator();
      }

      if (ps_md_button(PS_ICON_FOLDER " Show in Finder", ImVec2(button_width, 0.0f))) {
         ps_finder_reveal_file(effect.path.c_str());
      }

      ImGui::EndPopup();
   }

   bool is_loading = technique.enabled && effect_is_loading(technique.status);

   if (is_blocked) {
      ImGui::SameLine();
      ImGui::TextColored(ps_theme_palette().warning, "(blocked)");
   } else if (technique.toggle_key[0] != 0) {
      ImGui::SameLine(ImGui::GetContentRegionAvail().x - 10.0f * ImGui::GetFontSize());
      ImGui::TextDisabled("%s", key_name(technique.toggle_key).c_str());
   } else if (is_loading) {
      ImGui::SameLine();
      ImGui::TextDisabled("(loading)");
   }

   if (draw_border) {
      ImGui::Separator();
   }

   ImGui::PopID();

   return reordered;
}

void no_effects_message(void) {
   PSFXSettings settings = ps_fx_settings();
   bool has_paths = !settings.effect_search_paths.empty();

   ImGui::PushStyleColor(ImGuiCol_Text, ps_theme_palette().warning);
   ImGui::TextWrapped("No effect files (.fx) found in the configured effect search paths%c", has_paths ? ':' : '.');

   for (const std::string &path : settings.effect_search_paths) {
      ImGui::Text("  %s", path.c_str());
   }

   ImGui::Spacing();
   ImGui::TextWrapped("Set 'EffectSearchPaths' in ReShade.ini to the folders containing effect files, then hit 'Reload'.");
   ImGui::PopStyleColor();
}

void technique_editor(const std::vector<PSFXTechniqueView> &techniques, const std::vector<PSFXEffectView> &effects,
                      const PSFXRuntimeSummary &summary) {
   HomeState &state = home();

   if (summary.started && effects.empty()) {
      no_effects_message();
      return;
   }

   for (const PSFXEffectView &effect : effects) {
      if (effect.status == PSFXEffectStatus::failed) {
         failed_effect_row(effect, techniques.size() + effect.index);
      }
   }

   std::vector<size_t> visible_positions;
   visible_positions.reserve(techniques.size());

   for (size_t position = 0; position < techniques.size(); position++) {
      const PSFXTechniqueView &technique = techniques[position];
      bool effect_known = technique.effect < effects.size();
      bool is_visible = effect_known && !technique.hidden && technique.status != PSFXEffectStatus::failed
         && technique_matches_filter(technique);

      if (is_visible) {
         visible_positions.push_back(position);
      }
   }

   size_t hovered_position = SIZE_MAX;
   bool dragging_row = state.selected_position < techniques.size();

   // A large library lists hundreds of techniques, so only the rows on screen
   // are drawn. While a row is dragged every row draws, so the row under the
   // mouse is known wherever the list has scrolled.
   if (dragging_row) {
      for (size_t position : visible_positions) {
         if (technique_row(techniques, effects, position, hovered_position)) {
            return;
         }
      }
   } else {
      ImGuiListClipper clipper;
      clipper.Begin(static_cast<int>(visible_positions.size()));

      while (clipper.Step()) {
         for (int row = clipper.DisplayStart; row < clipper.DisplayEnd; row++) {
            if (technique_row(techniques, effects, visible_positions[static_cast<size_t>(row)], hovered_position)) {
               return;
            }
         }
      }
   }

   // Dragging a technique moves it to the row under the mouse.
   bool is_dragging = state.selected_position < techniques.size() && ImGui::IsMouseDragging(ImGuiMouseButton_Left);

   if (!is_dragging) {
      state.selected_position = SIZE_MAX;
      return;
   }

   bool moves = hovered_position < techniques.size() && hovered_position != state.selected_position;

   if (moves) {
      std::vector<size_t> ids = technique_ids(techniques);
      move_in_order(ids, state.selected_position, hovered_position);
      ps_fx_set_technique_order(ids);
      state.selected_position = hovered_position;
   }
}

void active_to_top(const std::vector<PSFXTechniqueView> &techniques) {
   std::vector<size_t> ids;

   for (const PSFXTechniqueView &technique : techniques) {
      if (technique.enabled || technique.toggle_key[0] != 0) {
         ids.push_back(technique.index);
      }
   }

   ps_fx_set_technique_order(ids);
}

void search_row(const std::vector<PSFXTechniqueView> &techniques, float button_width, bool use_tabs) {
   HomeState &state = home();
   ImGuiStyle &style = ImGui::GetStyle();
   float button_count = use_tabs ? 1.0f : 2.0f;
   float search_width = -(button_count * (style.ItemSpacing.x + 2.0f + button_width));

   if (rs_search_input_box(state.effect_filter, static_cast<int>(sizeof(state.effect_filter)), search_width)) {
      state.expanded_state = 3;
   }

   ImGui::SameLine();

   if (ps_md_button("Active to top", ImVec2(kAutoSaveButtonSpacing + button_width, 0.0f))) {
      active_to_top(techniques);
   }

   if (!use_tabs) {
      ImGui::SameLine();

      const char *expand_label = (state.expanded_state & 2u) != 0 ? "Collapse all" : "Expand all";

      if (ps_md_button(expand_label, ImVec2(kAutoSaveButtonSpacing + button_width, 0.0f))) {
         state.expanded_state = (~state.expanded_state & 2u) | 1u;
      }
   }
}

void refresh_preset_files(void) {
   home().preset_files = ps_fx_preset_files();
}

void step_preset(int step) {
   std::vector<fs::path> files = ps_fx_preset_files();

   if (files.empty()) {
      return;
   }

   fs::path current = ps_fx_preset_path();
   auto found = std::find(files.begin(), files.end(), current);
   size_t count = files.size();
   size_t next = 0;

   if (found == files.end()) {
      next = step < 0 ? count - 1 : 0;
   } else {
      size_t position = static_cast<size_t>(found - files.begin());
      next = step < 0 ? (position + count - 1) % count : (position + 1) % count;
   }

   ps_fx_load_preset(files[next]);
}

void browse_popup(float width) {
   HomeState &state = home();

   ImGui::SetNextWindowSize(ImVec2(width, 0.0f));

   if (!ImGui::BeginPopup("##browse")) {
      return;
   }

   fs::path current = ps_fx_preset_path();

   if (state.preset_files.empty()) {
      ImGui::TextDisabled("No presets in %s", current.parent_path().u8string().c_str());
   }

   for (const fs::path &file : state.preset_files) {
      bool is_current = file == current;

      if (ImGui::Selectable(file.filename().u8string().c_str(), is_current)) {
         ps_fx_load_preset(file);
         ImGui::CloseCurrentPopup();
      }
   }

   ImGui::EndPopup();
}

bool is_invalid_file_name_character(ImWchar character) {
   return character == '/' || character == ':' || character == '\\' || character < 32;
}

int file_name_filter(ImGuiInputTextCallbackData *data) {
   return is_invalid_file_name_character(data->EventChar) ? 1 : 0;
}

void create_popup(void) {
   HomeState &state = home();

   if (!ImGui::BeginPopup("##create")) {
      return;
   }

   ps_md_checkbox("Inherit current preset", &state.inherit_current_preset);

   if (ImGui::IsWindowAppearing()) {
      ImGui::SetKeyboardFocusHere();
   }

   bool entered = ImGui::InputText("Preset name", state.new_preset_name, sizeof(state.new_preset_name),
                                   ImGuiInputTextFlags_EnterReturnsTrue | ImGuiInputTextFlags_CallbackCharFilter,
                                   file_name_filter);

   if (entered && state.new_preset_name[0] != '\0') {
      fs::path path = ps_fx_preset_path().parent_path() / fs::u8path(state.new_preset_name);

      if (path.extension() != ".ini" && path.extension() != ".txt") {
         path += ".ini";
      }

      std::error_code error;
      bool exists = fs::exists(path, error);
      bool created = false;

      if (fs::is_directory(path, error)) {
         created = false;
      } else if (!exists && state.inherit_current_preset) {
         created = ps_fx_save_preset_as(path);
      } else {
         created = ps_fx_load_preset(path);
      }

      if (created) {
         state.new_preset_name[0] = '\0';
         ImGui::CloseCurrentPopup();
      } else {
         ImGui::SetKeyboardFocusHere(-1);
      }
   }

   ImGui::EndPopup();
}

void preset_bar(float search_button_width) {
   ImGuiStyle &style = ImGui::GetStyle();
   float button_height = ImGui::GetFrameHeight();
   float button_spacing = style.ItemInnerSpacing.x;
   fs::path current = ps_fx_preset_path();

   // A narrow window shrinks the search row's buttons; this row keeps room
   // for the whole "Auto Save on" label beside the save and add buttons.
   float auto_save_label_width = ImGui::CalcTextSize("Auto Save on").x + style.FramePadding.x * 2.0f;
   float button_width = std::max(search_button_width,
                                 auto_save_label_width + (button_spacing + button_height) * 2.0f);

   if (ps_md_arrow_button("<", ImGuiDir_Left, ImVec2(button_height, button_height))) {
      step_preset(-1);
   }

   ImGui::SetItemTooltip("Previous preset");
   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_arrow_button(">", ImGuiDir_Right, ImVec2(button_height, button_height))) {
      step_preset(1);
   }

   ImGui::SetItemTooltip("Next preset");
   ImGui::SameLine();

   ImVec2 browse_position = ImGui::GetCursorScreenPos();
   float browse_width = ImGui::GetContentRegionAvail().x
      - (button_height + button_spacing + style.ItemSpacing.x + kAutoSaveButtonSpacing + button_width);
   std::string browse_name = current.empty() ? std::string("(no preset)") : current.stem().u8string();
   std::string browse_label = ps_md_fit_text(browse_name, browse_width - style.FramePadding.x * 2.0f)
      + "###browse_button";

   ImGui::PushStyleVar(ImGuiStyleVar_ButtonTextAlign, ImVec2(0.0f, 0.5f));

   if (ImGui::ButtonEx(browse_label.c_str(), ImVec2(browse_width, 0.0f), ImGuiButtonFlags_NoNavFocus)) {
      refresh_preset_files();
      ImGui::OpenPopup("##browse");
   }

   ImGui::PopStyleVar();
   ImGui::SameLine(0.0f, button_spacing);

   if (rs_folder_button("##preset_folder", button_height)) {
      ps_finder_reveal_file(current.c_str());
   }

   ImGui::SetItemTooltip("Show the preset in Finder.");
   ImGui::SameLine();

   // Every change is written to the preset shortly after it happens, so auto
   // save is always on.
   bool auto_save = true;
   float toggle_width = button_width - (button_spacing + button_height) * 2.0f;

   ImGui::BeginDisabled();
   rs_toggle_button("Auto Save on###auto_save", &auto_save, toggle_width);
   ImGui::EndDisabled();
   ImGui::SetItemTooltip("Changes are saved to the current preset automatically.");
   ImGui::SameLine(0.0f, button_spacing + kAutoSaveButtonSpacing);

   if (ps_md_button_ex(PS_ICON_FLOPPY, ImVec2(button_height, button_height), ImGuiButtonFlags_NoNavFocus)) {
      ps_fx_save_preset();
   }

   ImGui::SetItemTooltip("Save the current preset now.");
   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_button_ex(PS_ICON_PLUS, ImVec2(button_height, button_height),
                       ImGuiButtonFlags_NoNavFocus | ImGuiButtonFlags_PressedOnClick)) {
      ImGui::OpenPopup("##create");
   }

   ImGui::SetItemTooltip("Add a new preset.");

   ImGui::SetNextWindowPos(ImVec2(browse_position.x - style.WindowPadding.x,
                                  browse_position.y + ImGui::GetFrameHeightWithSpacing()));
   browse_popup(std::max(browse_width, 450.0f));
   create_popup();
}

void status_lines(const PSFXRuntimeSummary &summary, const std::vector<PSFXEffectView> &effects) {
   const PSOverlayPalette &palette = ps_theme_palette();

   ps_recording_home_notice();

   if (!summary.started) {
      ImGui::TextDisabled("Effects load when the game renders its first frame.");
      ImGui::Spacing();
      return;
   }

   if (summary.compiling_count > 0 && summary.effect_count > 0) {
      float done = static_cast<float>(summary.effect_count - std::min(summary.compiling_count, summary.effect_count));
      char overlay[96];
      snprintf(overlay, sizeof(overlay), "Loading effects: %zu remaining", summary.compiling_count);
      ps_md_progress_bar(done / static_cast<float>(summary.effect_count), overlay);
      ImGui::Spacing();
   }

   if (!summary.fault_notice.empty()) {
      ImGui::PushTextWrapPos();
      ImGui::PushStyleColor(ImGuiCol_Text, palette.danger);
      ImGui::TextUnformatted(summary.fault_notice.c_str());
      ImGui::PopStyleColor();
      ImGui::PopTextWrapPos();
      ImGui::Spacing();
   }

   if (!summary.save_notice.empty()) {
      ImGui::PushTextWrapPos();
      ImGui::PushStyleColor(ImGuiCol_Text, palette.danger);
      ImGui::TextUnformatted(summary.save_notice.c_str());
      ImGui::PopStyleColor();
      ImGui::PopTextWrapPos();
      ImGui::Spacing();
   }

   if (!summary.blocked_notice.empty()) {
      ImGui::PushTextWrapPos();
      ImGui::PushStyleColor(ImGuiCol_Text, palette.warning);
      ImGui::TextUnformatted(summary.blocked_notice.c_str());
      ImGui::PopStyleColor();
      ImGui::PopTextWrapPos();
      ImGui::Spacing();
   }

   if (summary.failed_count > 0) {
      ImGui::PushTextWrapPos();
      ImGui::PushStyleColor(ImGuiCol_Text, palette.danger);
      ImGui::TextUnformatted("There were errors loading some effects.");
      ImGui::TextUnformatted("Hover the cursor over any red entries below to see the related error messages.");
      ImGui::PopStyleColor();
      ImGui::PopTextWrapPos();
      ImGui::Spacing();
   }

   if (summary.preset_incomplete) {
      ImGui::PushTextWrapPos();
      ImGui::PushStyleColor(ImGuiCol_Text, palette.warning);
      ImGui::TextUnformatted("The selected preset uses unknown effects. Please install all required effect files!");
      ImGui::PopStyleColor();
      ImGui::PopTextWrapPos();
      ImGui::Spacing();
   }

   if (!summary.effects_enabled) {
      ImGui::TextUnformatted("Effects are disabled. Check 'Effects enabled' below to enable them again.");
      ImGui::Spacing();
   } else if (!summary.bypass_reason.empty() && summary.enabled_count > 0) {
      ImGui::TextDisabled("Not rendering: %s", summary.bypass_reason.c_str());
      ImGui::Spacing();
   }

   // Effects SkipLoadingDisabledEffects left unloaded, as ReShade's
   // "Force load all effects" button offers them.
   size_t skipped = 0;

   for (const PSFXEffectView &effect : effects) {
      skipped += effect.status == PSFXEffectStatus::discovered ? 1 : 0;
   }

   bool can_force_load = skipped > 0 && summary.frame_width > 0 && summary.compiling_count == 0;

   if (can_force_load) {
      char label[96];
      snprintf(label, sizeof(label), "Force load all effects (%zu remaining)###force_reload_button", skipped);

      if (ImGui::ButtonEx(label, ImVec2(ImGui::GetContentRegionAvail().x, 0.0f))) {
         for (const PSFXEffectView &effect : effects) {
            if (effect.status == PSFXEffectStatus::discovered) {
               ps_fx_request_effect(effect.index);
            }
         }
      }
   }
}

void splitter(PSOverlayPrefs *prefs) {
   HomeState &state = home();

   ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(0.0f, 0.0f));
   ImGui::ButtonEx("##splitter", ImVec2(ImGui::GetContentRegionAvail().x, 5.0f));
   ImGui::PopStyleVar();

   if (ImGui::IsItemHovered()) {
      ImGui::SetMouseCursor(ImGuiMouseCursor_ResizeNS);
   }

   if (ImGui::IsItemActive()) {
      float height = prefs->variable_editor_height - ImGui::GetIO().MouseDelta.y;

      prefs->variable_editor_height = height > 0.0f ? height : 0.0f;
      state.variable_height_dirty = true;
   } else if (state.variable_height_dirty) {
      state.variable_height_dirty = false;
      ps_overlay_prefs_save();
   }
}

float checkbox_width(const char *label) {
   return ImGui::GetFrameHeight() + ImGui::GetStyle().ItemInnerSpacing.x + ImGui::CalcTextSize(label).x;
}

// The checkboxes of the bottom row, in order. They flow onto as many lines as the width needs.
constexpr const char *kBottomCheckboxes[] = {
   "Performance Mode", "Effects over UI", "Effects enabled", "Frame generation", "Steady effects",
};

int checkbox_lines(float available) {
   float spacing = ImGui::GetStyle().ItemSpacing.x;
   float used = 0.0f;
   int lines = 1;

   for (const char *label : kBottomCheckboxes) {
      float width = checkbox_width(label);
      bool fits = used == 0.0f || used + spacing + width <= available;

      if (!fits) {
         lines += 1;
         used = 0.0f;
      }

      used += (used == 0.0f ? 0.0f : spacing) + width;
   }

   return lines;
}

// Keeps the next checkbox on this line when it fits before the window's right edge.
void same_line_if_fits(const char *label) {
   float right_edge = ImGui::GetWindowPos().x + ImGui::GetWindowContentRegionMax().x;
   float next_x = ImGui::GetItemRectMax().x + ImGui::GetStyle().ItemSpacing.x;

   if (next_x + checkbox_width(label) <= right_edge) {
      ImGui::SameLine();
   }
}

float bottom_checkboxes_width() {
   return checkbox_width("Performance Mode") + checkbox_width("Effects over UI") + checkbox_width("Effects enabled")
      + ImGui::GetStyle().ItemSpacing.x * 2.0f;
}

// The checkboxes keep their full labels; Reload takes the rest of the row.
float bottom_row_reserved_width(float button_width) {
   float checkboxes_width = bottom_checkboxes_width() + ImGui::GetStyle().ItemSpacing.x;

   return std::max(kAutoSaveButtonSpacing + button_width, checkboxes_width);
}

// A narrow window or wide spacing leaves Reload too little room beside the
// checkboxes, so it takes a line of its own above them. Narrower still, the
// last checkbox takes a line of its own.
int bottom_row_lines(float button_width) {
   float available = ImGui::GetContentRegionAvail().x;
   float reload_width = ImGui::CalcTextSize(PS_ICON_REFRESH " Reload").x + ImGui::GetStyle().FramePadding.x * 2.0f;

   bool reload_fits_beside = available - bottom_row_reserved_width(button_width) >= reload_width;
   bool checkboxes_fit_one_line = available >= bottom_checkboxes_width();

   if (reload_fits_beside) {
      return 1;
   }

   return checkboxes_fit_one_line ? 2 : 3;
}

void bottom_row(float button_width) {
   int lines = bottom_row_lines(button_width);
   float reload_width = lines > 1 ? -FLT_MIN : -bottom_row_reserved_width(button_width);

   ImGui::Spacing();

   if (ps_md_button(PS_ICON_REFRESH " Reload", ImVec2(reload_width, 0.0f))) {
      run_in_background(^{
         ps_fx_reload();
      });
   }

   ImGui::SetItemTooltip("Reload ReShade.ini, the preset, and every effect.");

   if (lines == 1) {
      ImGui::SameLine();
   }

   bool performance_mode = ps_fx_performance_mode();

   if (ps_md_checkbox("Performance Mode", &performance_mode)) {
      ps_fx_set_performance_mode(performance_mode);
   }

   ImGui::SetItemTooltip("Reload all effects into a more optimal representation that can give a performance boost,\n"
                         "but disables variable tweaking.");
   ImGui::SameLine();

   bool after_ui = ps_fx_after_ui();

   if (ps_md_checkbox("Effects over UI", &after_ui)) {
      ps_fx_set_after_ui(after_ui);
   }

   ImGui::SetItemTooltip("Off (default): effects run on the 3D scene only, beneath Roblox's UI and before\n"
                         "Roblox's tone mapping. Menus, text and the HUD stay untouched.\n"
                         "\n"
                         "On: effects run on the finished frame, UI included, the way ReShade does on Windows.\n"
                         "The image changes noticeably between the two:\n"
                         "- Colors match ReShade, so Windows presets look closer to their screenshots.\n"
                         "- The UI gets the effects too: fog, bloom, color grading and depth of field\n"
                         "  also land on menus, text and the HUD.\n"
                         "- Effects work on the 8-bit final image instead of Roblox's 10-bit scene,\n"
                         "  so smooth gradients such as the sky can show more banding.");

   same_line_if_fits("Effects enabled");

   bool effects_enabled = ps_fx_effects_enabled();

   if (ps_md_checkbox("Effects enabled", &effects_enabled)) {
      ps_fx_set_effects_enabled(effects_enabled);
   }

   ImGui::SetItemTooltip("Turn every effect on or off.");
   same_line_if_fits("Frame generation");

   bool frame_generation = ps_fx_frame_generation();

   if (ps_md_checkbox("Frame generation", &frame_generation)) {
      ps_fx_set_frame_generation(frame_generation);
   }

   ImGui::SetItemTooltip("Shows a frame made between each two of Roblox's, so motion looks smoother on a display\n"
                         "faster than the game. Not recommended below 20 or above 60 frames a second.\n"
                         "\n"
                         "It runs only while the game is slower than the display, costs GPU time, and pauses\n"
                         "while this menu is open.");
   same_line_if_fits("Steady effects");

   bool steady_effects = ps_fx_steady_effects();

   if (ps_md_checkbox("Steady effects", &steady_effects)) {
      ps_fx_set_steady_effects(steady_effects);
   }

   ImGui::SetItemTooltip("Smooths the grain and shimmer of ambient occlusion, reflection and illumination effects,\n"
                         "such as MXAO and SSR, without changing the effects or the preset. Fine detail in\n"
                         "reflections softens a little, and it costs some GPU time.");
}

}  // namespace

// The effect list may still be loading, so the index is kept as asked and
// only matches once an effect with it exists.
void ps_home_page_select_effect(int index) {
   HomeState &state = home();

   if (index >= 0) {
      state.focused_effect = static_cast<size_t>(index);
      state.pinned_effect = static_cast<size_t>(index);
      ps_fx_request_effect(static_cast<size_t>(index));
   }
}

void ps_home_page_step_preset(int step) {
   if (step != 0) {
      step_preset(step);
   }
}

void ps_home_page_draw_effect_settings(const PSFXEffectView &effect) {
   record_effect_drawn(effect);

   std::string message = "Do you really want to reset all values in '" + effect.name + "' to their defaults?";

   if (rs_confirm_button(PS_ICON_UNDO " Reset all to default", ImGui::GetContentRegionAvail().x, message.c_str())) {
      reset_effect_to_defaults(effect, ps_fx_preset_definitions());
   }

   ps_fx_edit_uniforms(effect.index, [](PSFXUniformStore &store) {
      return draw_effect_variables(store, false);
   });
}

const char *ps_home_page_preset_name(void) {
   HomeState &state = home();

   state.preset_name = ps_fx_preset_path().stem().u8string();

   return state.preset_name.c_str();
}

void ps_home_page_draw(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();
   ImGuiStyle &style = ImGui::GetStyle();

   bool use_tabs = prefs->variable_editor_tabs;

   // ReShade's buttons are 12.5 font sizes wide. A narrow window or a large
   // font shrinks them so the search box always keeps half the row.
   float row_width = ImGui::GetContentRegionAvail().x;
   float button_count = use_tabs ? 1.0f : 2.0f;
   float widest_button = (row_width * 0.5f) / button_count - style.ItemSpacing.x - 2.0f;
   float label_width = ImGui::CalcTextSize("Active to top").x + style.FramePadding.x * 2.0f;
   float button_width = std::max(std::min(12.5f * ImGui::GetFontSize(), widest_button), label_width);

   PSFXRuntimeSummary summary = ps_fx_summary();
   std::vector<PSFXEffectView> effects = ps_fx_effects();
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();

   preset_bar(button_width);

   ImGui::Spacing();
   ImGui::Separator();
   ImGui::Spacing();

   search_row(techniques, button_width, use_tabs);

   ImGui::Spacing();

   status_lines(summary, effects);

   // Performance Mode compiles the values in, so ReShade drops the variable
   // editor and gives the techniques its room.
   bool shows_variables = !ps_fx_performance_mode();
   float variables_height = std::max(prefs->variable_editor_height, 20.0f);
   // Reload shares the first line or takes its own; the checkboxes flow under it.
   int reload_lines = bottom_row_lines(button_width) == 1 ? 0 : 1;
   float checkbox_room = ImGui::GetContentRegionAvail().x;
   float bottom_rows = static_cast<float>(reload_lines + checkbox_lines(checkbox_room));
   float bottom_row_height = ImGui::GetFrameHeightWithSpacing() * bottom_rows;
   float bottom_height = bottom_row_height + style.ItemSpacing.y
      + (shows_variables ? 17.0f + variables_height : 0.0f);
   bottom_height = std::min(bottom_height, ImGui::GetContentRegionAvail().y - 20.0f);

   if (ImGui::BeginChild("##techniques", ImVec2(0.0f, -bottom_height), ImGuiChildFlags_Borders)) {
      technique_editor(techniques, effects, summary);
   }

   ImGui::EndChild();

   if (shows_variables) {
      splitter(prefs);

      float variables_bottom = bottom_row_height + style.ItemSpacing.y;

      if (ImGui::BeginChild("##variables_frame", ImVec2(0.0f, -variables_bottom), ImGuiChildFlags_Borders)) {
         variable_editor(effects, use_tabs);
      }

      ImGui::EndChild();
   }

   bottom_row(button_width);
}

bool ps_home_page_take_key_capture(void) {
   bool requested = g_key_capture_requested;
   g_key_capture_requested = false;

   return requested;
}
