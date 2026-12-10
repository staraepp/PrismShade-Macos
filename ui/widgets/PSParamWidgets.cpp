#include "PSParamWidgets.h"

#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>

#include "PSEngine.h"
#include "PSOverlayIcons.h"
#include "PSParamConvert.h"
#include "PSParams.h"
#include "PSReShadeWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"

typedef struct {
   unsigned int key;
   unsigned long long frame;
   float measured;
   float applied;
} PSLabelWidth;

static PSLabelWidth g_label_widths[32] = {};
static float g_ui_scale = 1.5f;

void ps_param_widgets_set_scale(float scale) {
   g_ui_scale = scale;
}

float ps_param_widgets_scale(void) {
   return g_ui_scale;
}

static unsigned int label_width_key(const char *name) {
   unsigned int hash = 2166136261u;

   for (const char *cursor = name; *cursor != '\0'; cursor += 1) {
      hash = (hash ^ static_cast<unsigned char>(*cursor)) * 16777619u;
   }

   return hash == 0u ? 1u : hash;
}

static PSLabelWidth *label_width_entry(const char *name) {
   unsigned int key = label_width_key(name);
   unsigned int start = key % 32u;

   for (unsigned int probe = 0; probe < 32u; probe += 1) {
      PSLabelWidth *entry = &g_label_widths[(start + probe) % 32u];
      bool matches = entry->key == key || entry->key == 0u;

      if (matches) {
         entry->key = key;

         return entry;
      }
   }

   return &g_label_widths[start];
}

static void label_width_record(const char *window_name, float width) {
   PSLabelWidth *entry = label_width_entry(window_name);
   unsigned long long frame = static_cast<unsigned long long>(ImGui::GetFrameCount());

   if (entry->frame != frame) {
      entry->frame = frame;
      entry->applied = entry->measured;
      entry->measured = 0.0f;
   }

   if (width > entry->measured) {
      entry->measured = width;
   }
}

float window_content_width(const char *window_name) {
   ImGuiStyle &style = ImGui::GetStyle();
   PSLabelWidth *entry = label_width_entry(window_name);
   float control_width = 210.0f * g_ui_scale;

   return entry->applied + control_width + style.WindowPadding.x * 2.0f
      + style.ItemSpacing.x * 2.0f;
}

void clamp_next_window_to_viewport(float minimum_width) {
   ImGuiViewport *viewport = ImGui::GetMainViewport();
   float margin = 32.0f * g_ui_scale;
   float widest = viewport->WorkSize.x - margin;
   float tallest = viewport->WorkSize.y - margin;

   if (minimum_width > widest) {
      minimum_width = widest;
   }

   ImGui::SetNextWindowSizeConstraints(ImVec2(minimum_width, 0.0f), ImVec2(widest, tallest));
}

float slot_value(int slot) {
   return ps_engine_get_param(slot);
}

bool slot_flag(int slot) {
   return ps_engine_get_param(slot) >= 0.5f;
}

// ReShade places a widget's label directly after it rather than right-aligned.
// The measured width still feeds window_content_width for advanced windows.
void slot_label_right(const char *label) {
   const char *label_end = std::strstr(label, "##");
   float text_width = ImGui::CalcTextSize(label, label_end).x;

   label_width_record(ImGui::GetCurrentWindow()->Name, text_width);

   ImGui::SameLine(0.0f, ImGui::GetStyle().ItemInnerSpacing.x);
   ImGui::TextUnformatted(label, label_end);
}

void slot_checkbox(const char *label, int slot) {
   bool enabled = slot_flag(slot);

   if (ps_md_checkbox(label, &enabled)) {
      ps_engine_set_param(slot, enabled ? 1.0f : 0.0f);
   }

   slot_reset_on_right_click(slot);
}

// ReShade opens a context menu with "Reset to default" on right-click. The popup
// id carries the slot, so two controls in one window never share a menu.
void slot_reset_on_right_click(int slot) {
   char popup_id[32];
   std::snprintf(popup_id, sizeof(popup_id), "##context_slot_%d", slot);

   if (!ImGui::BeginPopupContextItem(popup_id)) {
      return;
   }

   if (ps_md_button(PS_ICON_UNDO " Reset to default", ImVec2(18.0f * ImGui::GetFontSize(), 0.0f))) {
      ps_engine_set_param(slot, ps_params_default_slot(slot));
      ImGui::CloseCurrentPopup();
   }

   ImGui::EndPopup();
}

// ReShade derives the step buttons' increment from ui_step; slots carry no step,
// so it comes from the display precision of the format instead.
static float step_from_format(const char *format) {
   const char *dot = std::strchr(format, '.');
   int decimals = 3;

   if (dot != NULL && dot[1] >= '0' && dot[1] <= '9') {
      decimals = dot[1] - '0';
   }

   float step = 1.0f;

   for (int digit = 0; digit < decimals; digit += 1) {
      step *= 0.1f;
   }

   return step;
}

static void label_width_note(const char *label) {
   const char *label_end = std::strstr(label, "##");

   label_width_record(ImGui::GetCurrentWindow()->Name, ImGui::CalcTextSize(label, label_end).x);
}

void slot_slider(const char *label, int slot, float low, float high, const char *format) {
   float value = slot_value(slot);

   ImGui::PushID(label);

   if (rs_slider_float_with_buttons(label, &value, step_from_format(format), low, high, format)) {
      ps_engine_set_param(slot, value);
   }

   slot_reset_on_right_click(slot);
   ImGui::PopID();
   label_width_note(label);
}

void slot_slider_int(const char *label, int slot, int low, int high) {
   int value = ps_param_int(slot_value(slot) + 0.5f);

   ImGui::PushID(label);

   if (rs_slider_int_with_buttons(label, &value, 1, low, high)) {
      ps_engine_set_param(slot, static_cast<float>(value));
   }

   slot_reset_on_right_click(slot);
   ImGui::PopID();
   label_width_note(label);
}

void slot_combo(const char *label, int slot, const char *const *items, int count) {
   int index = ps_param_int(slot_value(slot) + 0.5f);
   bool index_is_valid = index >= 0 && index < count;

   if (!index_is_valid) {
      index = 0;
   }

   ImGui::PushID(label);

   if (rs_combo_with_buttons(label, items, count, &index)) {
      ps_engine_set_param(slot, static_cast<float>(index));
   }

   slot_reset_on_right_click(slot);
   ImGui::PopID();
   label_width_note(label);
}

void slot_render_scale_combo(const char *label, int slot) {
   static const char *labels[] = {"Full", "Three quarter", "Half", "Quarter"};
   static const float scales[] = {1.0f, 0.75f, 0.5f, 0.25f};

   float current = slot_value(slot);
   int index = 0;

   for (int option = 1; option < 4; option += 1) {
      bool closer = std::fabs(current - scales[option]) < std::fabs(current - scales[index]);

      if (closer) {
         index = option;
      }
   }

   ImGui::PushID(label);

   if (rs_combo_with_buttons(label, labels, 4, &index)) {
      ps_engine_set_param(slot, scales[index]);
   }

   slot_reset_on_right_click(slot);
   ImGui::PopID();
   label_width_note(label);
}

int preset_row(const char *id, const char *const *labels, int count) {
   ImGuiStyle &style = ImGui::GetStyle();
   float available = ImGui::GetContentRegionAvail().x;
   float spacing = style.ItemSpacing.x * static_cast<float>(count - 1);
   float width = (available - spacing) / static_cast<float>(count);
   int clicked = -1;

   ImGui::PushID(id);

   for (int option = 0; option < count; option += 1) {
      if (option > 0) {
         ImGui::SameLine();
      }

      ImGui::PushID(option);

      if (ps_md_button(labels[option], ImVec2(width, 0.0f))) {
         clicked = option;
      }

      ImGui::PopID();
   }

   ImGui::PopID();

   return clicked;
}

bool section_header(const char *label) {
   return rs_category_header(label);
}

// The effect's own switch lives in the effect list, as ReShade's technique
// checkboxes do, so the editor row carries only ReShade's "Reset all to
// default" and access to the advanced window.
bool feature_header_row(const char *label, int slot, const char *window_id,
                        bool *advanced_open, void (*reset)(void)) {
   (void)label;

   ImGuiStyle &style = ImGui::GetStyle();
   float advanced_width = ImGui::CalcTextSize("Advanced").x + style.FramePadding.x * 2.0f;

   char reset_id[96];
   char advanced_id[96];
   std::snprintf(reset_id, sizeof(reset_id), PS_ICON_UNDO " Reset all to default##%s", window_id);
   std::snprintf(advanced_id, sizeof(advanced_id), "Advanced##%s", window_id);

   ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(style.FramePadding.x, 0.0f));

   if (rs_confirm_button(reset_id, ImGui::CalcItemWidth(),
                         "Do you really want to reset all values to their defaults?")) {
      reset();
   }

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   rs_toggle_button(advanced_id, advanced_open, advanced_width);
   ImGui::PopStyleVar();

   return slot_flag(slot);
}

bool begin_advanced_window(const char *title, bool *open) {
   if (!*open) {
      return false;
   }

   ImGuiViewport *viewport = ImGui::GetMainViewport();
   ImVec2 center = viewport->GetCenter();

   ImGui::SetNextWindowPos(ImVec2(center.x + 340.0f, center.y), ImGuiCond_FirstUseEver,
                           ImVec2(0.5f, 0.5f));
   ImGui::SetNextWindowSize(ImVec2(window_content_width(title), 440.0f * g_ui_scale),
                            ImGuiCond_FirstUseEver);
   clamp_next_window_to_viewport(window_content_width(title));

   if (!ImGui::Begin(title, open, ImGuiWindowFlags_NoSavedSettings)) {
      ImGui::End();

      return false;
   }

   return true;
}

void stat_row(const char *label, const char *value, const ImVec4 *color) {
   ImGui::TextUnformatted(label);

   float value_width = ImGui::CalcTextSize(value).x;

   ImGui::SameLine();
   ImGui::SetCursorPosX(ImGui::GetCursorPosX() + ImGui::GetContentRegionAvail().x - value_width);

   if (color != NULL) {
      ImGui::TextColored(*color, "%s", value);
   } else {
      ImGui::TextUnformatted(value);
   }
}

void stat_row_fmt(const char *label, const ImVec4 *color, const char *format, ...) {
   char value[64];
   va_list arguments;
   va_start(arguments, format);
   std::vsnprintf(value, sizeof(value), format, arguments);
   va_end(arguments);

   stat_row(label, value, color);
}
