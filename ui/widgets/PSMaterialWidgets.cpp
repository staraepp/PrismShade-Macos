#include "PSMaterialWidgets.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

#include "PSMaterialTheme.h"
#include "PSOverlayIcons.h"
#include "imgui_internal.h"

namespace {

enum class ButtonKind {
   tonal,
   filled,
   outlined,
   text,
};

constexpr float kFullyRounded = 999.0f;

ImVec4 clear_colour() {
   return ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
}

ImVec4 mixed(const ImVec4 &from, const ImVec4 &to, float amount) {
   return ImVec4(from.x + (to.x - from.x) * amount, from.y + (to.y - from.y) * amount,
                 from.z + (to.z - from.z) * amount, from.w + (to.w - from.w) * amount);
}

bool material_button(const char *label, const ImVec2 &size, ButtonKind kind, ImGuiButtonFlags flags = ImGuiButtonFlags_None) {
   if (!ps_material_active()) {
      return ImGui::ButtonEx(label, size, flags);
   }

   const PSMaterialRoles &role = ps_material_roles();
   const ImGuiStyle &style = ImGui::GetStyle();

   ImVec4 container = role.secondary_container;
   ImVec4 content = role.on_secondary_container;

   if (kind == ButtonKind::filled) {
      container = role.primary;
      content = role.on_primary;
   } else if (kind == ButtonKind::outlined || kind == ButtonKind::text) {
      container = clear_colour();
      content = role.primary;
   }

   bool has_container = kind == ButtonKind::tonal || kind == ButtonKind::filled;
   ImVec4 hovered = has_container ? ps_material_state(container, content, kPSStateHover)
                                  : ps_material_alpha(content, kPSStateHover);
   ImVec4 pressed = has_container ? ps_material_state(container, content, kPSStatePressed)
                                  : ps_material_alpha(content, kPSStatePressed);

   ImGui::PushFont(ps_material_medium_font());

   // A button of a given width keeps the style's padding, but never more than leaves its label room to be
   // centred: ImGui puts a label wider than the padded button at the left padding edge, so a small round icon
   // button would show its icon off to one side.
   float padding_x = std::max(style.FramePadding.x, ps_dp(16.0f));

   if (size.x > 0.0f) {
      float label_width = ImGui::CalcTextSize(label, nullptr, true).x;

      padding_x = std::clamp((size.x - label_width) * 0.5f, 0.0f, style.FramePadding.x);
   }
   ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, kFullyRounded);
   ImGui::PushStyleVar(ImGuiStyleVar_FrameBorderSize, kind == ButtonKind::outlined ? 1.0f : 0.0f);
   ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(padding_x, style.FramePadding.y));
   ImGui::PushStyleColor(ImGuiCol_Button, container);
   ImGui::PushStyleColor(ImGuiCol_ButtonHovered, hovered);
   ImGui::PushStyleColor(ImGuiCol_ButtonActive, pressed);
   ImGui::PushStyleColor(ImGuiCol_Text, content);
   ImGui::PushStyleColor(ImGuiCol_Border, role.outline);

   bool pressed_now = ImGui::ButtonEx(label, size, flags);

   ImGui::PopStyleColor(5);
   ImGui::PopStyleVar(3);
   ImGui::PopFont();

   return pressed_now;
}

// The circle Material draws behind a checkbox, radio button, icon button or switch handle when it is
// hovered or pressed.
void draw_state_circle(ImDrawList *draw, ImVec2 centre, float radius, const ImVec4 &colour, bool hovered,
                       bool pressed) {
   if (!hovered && !pressed) {
      return;
   }

   float amount = pressed ? kPSStatePressed : kPSStateHover;

   draw->AddCircleFilled(centre, radius, ImGui::GetColorU32(ps_material_alpha(colour, amount)));
}

void push_invisible_frame() {
   ImGui::PushStyleColor(ImGuiCol_FrameBg, clear_colour());
   ImGui::PushStyleColor(ImGuiCol_FrameBgHovered, clear_colour());
   ImGui::PushStyleColor(ImGuiCol_FrameBgActive, clear_colour());
   ImGui::PushStyleColor(ImGuiCol_CheckMark, clear_colour());
   ImGui::PushStyleColor(ImGuiCol_Border, clear_colour());
   ImGui::PushStyleColor(ImGuiCol_SliderGrab, clear_colour());
   ImGui::PushStyleColor(ImGuiCol_SliderGrabActive, clear_colour());
}

void pop_invisible_frame() {
   ImGui::PopStyleColor(7);
}

bool value_as_double(ImGuiDataType data_type, const void *value, double *out) {
   if (data_type == ImGuiDataType_Float) {
      *out = static_cast<double>(*static_cast<const float *>(value));
   } else if (data_type == ImGuiDataType_Double) {
      *out = *static_cast<const double *>(value);
   } else if (data_type == ImGuiDataType_S32) {
      *out = static_cast<double>(*static_cast<const int *>(value));
   } else if (data_type == ImGuiDataType_U32) {
      *out = static_cast<double>(*static_cast<const unsigned int *>(value));
   } else {
      return false;
   }

   return true;
}

bool is_slider_type_known(ImGuiDataType data_type) {
   return data_type == ImGuiDataType_Float || data_type == ImGuiDataType_Double || data_type == ImGuiDataType_S32 ||
          data_type == ImGuiDataType_U32;
}

float slider_ratio(ImGuiDataType data_type, const void *value, const void *minimum, const void *maximum,
                   ImGuiSliderFlags flags) {
   double current = 0.0;
   double low = 0.0;
   double high = 1.0;

   value_as_double(data_type, value, &current);
   value_as_double(data_type, minimum, &low);
   value_as_double(data_type, maximum, &high);

   if (high < low) {
      std::swap(low, high);
   }

   if (high <= low) {
      return 0.0f;
   }

   bool is_logarithmic = (flags & ImGuiSliderFlags_Logarithmic) != 0 && low > 0.0 && current > 0.0;
   double ratio = is_logarithmic ? std::log(current / low) / std::log(high / low) : (current - low) / (high - low);

   return static_cast<float>(std::clamp(ratio, 0.0, 1.0));
}

const char *default_format(ImGuiDataType data_type) {
   return data_type == ImGuiDataType_Float || data_type == ImGuiDataType_Double ? "%.3f" : "%d";
}

enum class SliderKind {
   slider,
   drag,
};

// The same width for every slider, so the tracks line up down a page and a handle never moves under the
// pointer because a digit came or went: room for a sign, a digit and three decimals. A value with more
// digits than that grows to the left over the gap.
float value_column_width(float frame_width) {
   ImGui::PushFont(ps_material_medium_font());

   float reference = ImGui::CalcTextSize("-0.000").x;

   ImGui::PopFont();

   // A narrow slider must still leave the track most of the width.
   return std::min(std::max(reference, ps_dp(40.0f)), frame_width * 0.4f);
}

// Material's slider: a thin track, filled with the primary colour up to a round handle, with the value in a
// column of its own at the right. It is ImGui's slider or drag field rebuilt from the same pieces (ids,
// keyboard focus, Ctrl+click typing, the behaviour that edits the value) so those work as they always did, but
// the pointer maps onto the track alone and the value is drawn beside it, not over it. The one thing not
// carried over is ConfigDragClickToInputText, which this overlay leaves off.
bool material_slider(const char *label, ImGuiDataType data_type, void *value, float speed, const void *minimum,
                     const void *maximum, const char *format, ImGuiSliderFlags flags, SliderKind kind) {
   ImGuiWindow *window = ImGui::GetCurrentWindow();

   if (window->SkipItems) {
      return false;
   }

   ImGuiContext &g = *GImGui;
   const ImGuiStyle &style = g.Style;
   const PSMaterialRoles &role = ps_material_roles();
   const ImGuiID id = window->GetID(label);
   const float width = ImGui::CalcItemWidth();
   const bool is_drag = kind == SliderKind::drag;

   const ImVec2 label_size = ImGui::CalcTextSize(label, nullptr, true);
   const ImVec2 origin = window->DC.CursorPos;
   const ImRect frame_bb(origin, ImVec2(origin.x + width, origin.y + label_size.y + style.FramePadding.y * 2.0f));
   const float label_extent = label_size.x > 0.0f ? style.ItemInnerSpacing.x + label_size.x : 0.0f;
   const ImRect total_bb(frame_bb.Min, ImVec2(frame_bb.Max.x + label_extent, frame_bb.Max.y));

   float value_width = value_column_width(width);
   const ImRect track_bb(frame_bb.Min, ImVec2(frame_bb.Max.x - value_width - ps_dp(12.0f), frame_bb.Max.y));

   const bool typing_allowed = (flags & ImGuiSliderFlags_NoInput) == 0;

   ImGui::ItemSize(total_bb, style.FramePadding.y);

   if (!ImGui::ItemAdd(total_bb, id, &frame_bb, typing_allowed ? ImGuiItemFlags_Inputable : 0)) {
      return false;
   }

   const bool hovered = ImGui::ItemHoverable(track_bb, id, g.LastItemData.ItemFlags);
   bool is_typing = typing_allowed && ImGui::TempInputIsActive(id);

   if (!is_typing) {
      const bool clicked = hovered && ImGui::IsMouseClicked(0, ImGuiInputFlags_None, id);
      const bool double_clicked =
         is_drag && hovered && g.IO.MouseClickedCount[0] == 2 && ImGui::TestKeyOwner(ImGuiKey_MouseLeft, id);
      const bool make_active = clicked || double_clicked || g.NavActivateId == id;
      const bool nav_prefers_input = g.NavActivateId == id && (g.NavActivateFlags & ImGuiActivateFlags_PreferInput);

      if (make_active && (clicked || double_clicked)) {
         ImGui::SetKeyOwner(ImGuiKey_MouseLeft, id);
      }

      if (make_active && typing_allowed && ((clicked && g.IO.KeyCtrl) || double_clicked || nav_prefers_input)) {
         is_typing = true;
      }

      if (make_active && !is_typing) {
         ImGui::SetActiveID(id, window);
         ImGui::SetFocusID(id, window);
         ImGui::FocusWindow(window);

         ImU32 arrow_keys = (1u << ImGuiDir_Left) | (1u << ImGuiDir_Right);

         g.ActiveIdUsingNavDirMask = is_drag ? arrow_keys : g.ActiveIdUsingNavDirMask | arrow_keys;
      }
   }

   if (is_typing) {
      bool clamp_enabled = (flags & ImGuiSliderFlags_ClampOnInput) != 0;

      return ImGui::TempInputScalar(frame_bb, id, label, data_type, value, format, clamp_enabled ? minimum : nullptr,
                                    clamp_enabled ? maximum : nullptr);
   }

   const float handle_radius = ps_dp(10.0f);
   bool changed = false;
   ImRect grab_bb;

   if (is_drag) {
      changed = ImGui::DragBehavior(id, data_type, value, speed, minimum, maximum, format, flags);
   } else {
      // The handle is as wide as the grab, so the handle's centre travels the range the pointer maps onto.
      ImGui::PushStyleVar(ImGuiStyleVar_GrabMinSize, handle_radius * 2.0f);
      changed = ImGui::SliderBehavior(track_bb, id, data_type, value, minimum, maximum, format, flags, &grab_bb);
      ImGui::PopStyleVar();
   }

   if (changed) {
      ImGui::MarkItemEdited(id);
   }

   const bool held = g.ActiveId == id;
   ImDrawList *draw = window->DrawList;

   ImGui::RenderNavCursor(frame_bb, id);

   float centre_y = std::floor((track_bb.Min.y + track_bb.Max.y) * 0.5f);
   float half_track = ps_dp(2.0f);
   float ratio = slider_ratio(data_type, value, minimum, maximum, flags);
   bool has_grab = !is_drag && grab_bb.Max.x > grab_bb.Min.x;
   float handle_x = has_grab ? (grab_bb.Min.x + grab_bb.Max.x) * 0.5f
                             : track_bb.Min.x + handle_radius + (track_bb.GetWidth() - handle_radius * 2.0f) * ratio;

   ImU32 inactive = ImGui::GetColorU32(role.secondary_container);
   ImU32 active = ImGui::GetColorU32(role.primary);

   draw->AddRectFilled(ImVec2(track_bb.Min.x, centre_y - half_track), ImVec2(track_bb.Max.x, centre_y + half_track),
                       inactive, half_track);
   draw->AddRectFilled(ImVec2(track_bb.Min.x, centre_y - half_track), ImVec2(handle_x, centre_y + half_track), active,
                       half_track);

   ImVec2 handle_centre = ImVec2(handle_x, centre_y);

   draw_state_circle(draw, handle_centre, ps_dp(20.0f), role.primary, hovered, held);
   draw->AddCircleFilled(handle_centre, handle_radius, active);

   char text[64];
   int length = ImGui::DataTypeFormatString(text, IM_ARRAYSIZE(text), data_type, value, format);

   ImGui::PushFont(ps_material_medium_font());

   ImVec2 text_size = ImGui::CalcTextSize(text, text + length);
   ImVec2 text_position = ImVec2(frame_bb.Max.x - text_size.x, frame_bb.Min.y + (frame_bb.GetHeight() - text_size.y) * 0.5f);

   draw->AddText(text_position, ImGui::GetColorU32(held ? role.primary : role.on_surface), text, text + length);

   ImGui::PopFont();

   if (label_size.x > 0.0f) {
      ImGui::RenderText(ImVec2(frame_bb.Max.x + style.ItemInnerSpacing.x, frame_bb.Min.y + style.FramePadding.y), label);
   }

   return changed;
}

}  // namespace

bool ps_md_button(const char *label, const ImVec2 &size) {
   return material_button(label, size, ButtonKind::tonal);
}

bool ps_md_button_filled(const char *label, const ImVec2 &size) {
   return material_button(label, size, ButtonKind::filled);
}

bool ps_md_button_outlined(const char *label, const ImVec2 &size) {
   return material_button(label, size, ButtonKind::outlined);
}

bool ps_md_button_text(const char *label, const ImVec2 &size) {
   return material_button(label, size, ButtonKind::text);
}

bool ps_md_button_ex(const char *label, const ImVec2 &size, ImGuiButtonFlags flags) {
   return material_button(label, size, ButtonKind::tonal, flags);
}

bool ps_md_icon_button(const char *id, const char *icon) {
   float side = ImGui::GetFrameHeight();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, ImVec2(side, side));

   if (!ps_material_active()) {
      ImGui::GetWindowDrawList()->AddText(ImVec2(origin.x + (side - ImGui::CalcTextSize(icon).x) * 0.5f,
                                                 origin.y + (side - ImGui::GetFontSize()) * 0.5f),
                                          ImGui::GetColorU32(ImGuiCol_Text), icon);

      return pressed;
   }

   const PSMaterialRoles &role = ps_material_roles();
   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 centre = ImVec2(origin.x + side * 0.5f, origin.y + side * 0.5f);

   draw_state_circle(draw, centre, side * 0.5f, role.on_surface_variant, ImGui::IsItemHovered(), ImGui::IsItemActive());
   ps_md_draw_icon(draw, icon, centre, 20.0f, ImGui::GetColorU32(role.on_surface_variant));

   return pressed;
}

bool ps_md_arrow_button(const char *id, ImGuiDir direction, const ImVec2 &size) {
   if (!ps_material_active()) {
      return ImGui::ArrowButtonEx(id, direction, size, ImGuiButtonFlags_NoNavFocus);
   }

   const PSMaterialRoles &role = ps_material_roles();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(id, size, ImGuiButtonFlags_NoNavFocus);
   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 centre = ImVec2(origin.x + size.x * 0.5f, origin.y + size.y * 0.5f);
   const char *icon = PS_ICON_CHEVRON;

   if (direction == ImGuiDir_Left) {
      icon = PS_ICON_CHEVRON_LEFT;
   } else if (direction == ImGuiDir_Up) {
      icon = PS_ICON_COLLAPSE;
   } else if (direction == ImGuiDir_Down) {
      icon = PS_ICON_EXPAND;
   }

   draw_state_circle(draw, centre, std::min(size.x, size.y) * 0.5f, role.on_surface_variant, ImGui::IsItemHovered(),
                     ImGui::IsItemActive());
   ps_md_draw_icon(draw, icon, centre, 24.0f, ImGui::GetColorU32(role.on_surface_variant));

   return pressed;
}

bool ps_md_step_button(bool forward, const ImVec2 &size, ImGuiButtonFlags flags) {
   ImVec2 button_size = ImVec2(size.x, size.y > 0.0f ? size.y : ImGui::GetFrameHeight());

   if (!ps_material_active()) {
      return ImGui::ButtonEx(forward ? ">" : "<", size, flags);
   }

   const PSMaterialRoles &role = ps_material_roles();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   bool pressed = ImGui::InvisibleButton(forward ? ">" : "<", button_size, flags);
   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 centre = ImVec2(origin.x + button_size.x * 0.5f, origin.y + button_size.y * 0.5f);

   draw->AddCircleFilled(centre, std::min(button_size.x, button_size.y) * 0.5f, ImGui::GetColorU32(role.secondary_container));
   draw_state_circle(draw, centre, std::min(button_size.x, button_size.y) * 0.5f, role.on_secondary_container,
                     ImGui::IsItemHovered(), ImGui::IsItemActive());
   ps_md_draw_icon(draw, forward ? PS_ICON_CHEVRON : PS_ICON_CHEVRON_LEFT, centre, 20.0f,
                   ImGui::GetColorU32(role.on_secondary_container));

   return pressed;
}

void ps_md_progress_bar(float fraction, const char *label) {
   if (!ps_material_active()) {
      ImGui::ProgressBar(fraction, ImVec2(-1.0f, 0.0f), label);

      return;
   }

   const PSMaterialRoles &role = ps_material_roles();
   float width = ImGui::GetContentRegionAvail().x;
   float track = std::max(2.0f, ps_dp(4.0f));
   bool has_label = label != nullptr && label[0] != '\0';

   if (has_label) {
      ImGui::PushStyleColor(ImGuiCol_Text, role.on_surface_variant);
      ImGui::TextUnformatted(label);
      ImGui::PopStyleColor();
   }

   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImGui::Dummy(ImVec2(width, track + ps_dp(4.0f)));

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 maximum = ImVec2(origin.x + width, origin.y + track);
   float filled = std::clamp(fraction, 0.0f, 1.0f) * width;

   draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(role.secondary_container), kFullyRounded);

   if (filled > 0.0f) {
      draw->PushClipRect(origin, ImVec2(origin.x + filled, maximum.y), true);
      draw->AddRectFilled(origin, maximum, ImGui::GetColorU32(role.primary), kFullyRounded);
      draw->PopClipRect();
   }
}

bool ps_md_checkbox(const char *label, bool *value) {
   if (!ps_material_active()) {
      return ImGui::Checkbox(label, value);
   }

   const PSMaterialRoles &role = ps_material_roles();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   float square = ImGui::GetFrameHeight();

   push_invisible_frame();
   bool changed = ImGui::Checkbox(label, value);
   pop_invisible_frame();

   if (!ImGui::IsItemVisible()) {
      return changed;
   }

   bool hovered = ImGui::IsItemHovered();
   bool held = ImGui::IsItemActive();
   bool mixed_value = (ImGui::GetCurrentContext()->LastItemData.ItemFlags & ImGuiItemFlags_MixedValue) != 0;
   bool on = *value || mixed_value;

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 centre = ImVec2(origin.x + square * 0.5f, origin.y + square * 0.5f);
   float half = ps_dp(9.0f);
   float stroke = std::max(1.0f, ps_dp(2.0f));

   draw_state_circle(draw, centre, ps_dp(20.0f), on ? role.primary : role.on_surface, hovered, held);

   ImVec2 minimum = ImVec2(centre.x - half, centre.y - half);
   ImVec2 maximum = ImVec2(centre.x + half, centre.y + half);

   if (on) {
      draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(role.primary), ps_dp(2.0f));

      ImU32 mark = ImGui::GetColorU32(role.on_primary);

      if (mixed_value) {
         draw->AddLine(ImVec2(centre.x - half * 0.5f, centre.y), ImVec2(centre.x + half * 0.5f, centre.y), mark, stroke);
      } else {
         ImVec2 points[3] = {ImVec2(centre.x - half * 0.50f, centre.y + half * 0.02f),
                             ImVec2(centre.x - half * 0.12f, centre.y + half * 0.42f),
                             ImVec2(centre.x + half * 0.52f, centre.y - half * 0.34f)};

         draw->AddPolyline(points, 3, mark, ImDrawFlags_None, stroke);
      }
   } else {
      float inset = stroke * 0.5f;

      draw->AddRect(ImVec2(minimum.x + inset, minimum.y + inset), ImVec2(maximum.x - inset, maximum.y - inset),
                    ImGui::GetColorU32(role.on_surface_variant), ps_dp(2.0f), ImDrawFlags_None, stroke);
   }

   return changed;
}

bool ps_md_radio_button(const char *label, bool active) {
   if (!ps_material_active()) {
      return ImGui::RadioButton(label, active);
   }

   const PSMaterialRoles &role = ps_material_roles();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   float square = ImGui::GetFrameHeight();

   push_invisible_frame();
   bool pressed = ImGui::RadioButton(label, active);
   pop_invisible_frame();

   if (!ImGui::IsItemVisible()) {
      return pressed;
   }

   bool hovered = ImGui::IsItemHovered();
   bool held = ImGui::IsItemActive();

   ImDrawList *draw = ImGui::GetWindowDrawList();
   ImVec2 centre = ImVec2(origin.x + square * 0.5f, origin.y + square * 0.5f);
   float stroke = std::max(1.0f, ps_dp(2.0f));
   float radius = ps_dp(10.0f);

   draw_state_circle(draw, centre, ps_dp(20.0f), active ? role.primary : role.on_surface, hovered, held);
   draw->AddCircle(centre, radius - stroke * 0.5f, ImGui::GetColorU32(active ? role.primary : role.on_surface_variant),
                   0, stroke);

   if (active) {
      draw->AddCircleFilled(centre, ps_dp(5.0f), ImGui::GetColorU32(role.primary));
   }

   return pressed;
}

bool ps_md_radio_button(const char *label, int *value, int button_value) {
   bool pressed = ps_md_radio_button(label, *value == button_value);

   if (pressed) {
      *value = button_value;
   }

   return pressed;
}

bool ps_md_slider_scalar(const char *label, ImGuiDataType data_type, void *value, const void *minimum,
                         const void *maximum, const char *format, ImGuiSliderFlags flags) {
   if (!ps_material_active() || !is_slider_type_known(data_type)) {
      return ImGui::SliderScalar(label, data_type, value, minimum, maximum, format, flags);
   }

   if (format == nullptr) {
      format = default_format(data_type);
   }

   return material_slider(label, data_type, value, 0.0f, minimum, maximum, format, flags, SliderKind::slider);
}

bool ps_md_drag_scalar(const char *label, ImGuiDataType data_type, void *value, float speed, const void *minimum,
                       const void *maximum, const char *format, ImGuiSliderFlags flags) {
   bool has_range = minimum != nullptr && maximum != nullptr;

   if (!ps_material_active() || !is_slider_type_known(data_type) || !has_range) {
      return ImGui::DragScalar(label, data_type, value, speed, minimum, maximum, format, flags);
   }

   if (format == nullptr) {
      format = default_format(data_type);
   }

   return material_slider(label, data_type, value, speed, minimum, maximum, format, flags, SliderKind::drag);
}

bool ps_md_slider_float(const char *label, float *value, float minimum, float maximum, const char *format,
                        ImGuiSliderFlags flags) {
   return ps_md_slider_scalar(label, ImGuiDataType_Float, value, &minimum, &maximum, format, flags);
}

bool ps_md_slider_int(const char *label, int *value, int minimum, int maximum, const char *format,
                      ImGuiSliderFlags flags) {
   return ps_md_slider_scalar(label, ImGuiDataType_S32, value, &minimum, &maximum, format, flags);
}

float ps_md_switch_width(void) {
   return ps_dp(52.0f);
}

float ps_md_switch_height(void) {
   return ps_dp(32.0f);
}

void ps_md_draw_switch(ImDrawList *draw, ImVec2 minimum, float position, bool hovered, bool pressed) {
   const PSMaterialRoles &role = ps_material_roles();
   float width = ps_md_switch_width();
   float height = ps_md_switch_height();
   float outline = std::max(1.0f, ps_dp(2.0f));

   ImVec2 maximum = ImVec2(minimum.x + width, minimum.y + height);
   ImVec4 track_off = role.surface_container_highest;
   ImVec4 track = mixed(track_off, role.primary, position);

   draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(track), kFullyRounded);

   if (position < 0.99f) {
      float inset = outline * 0.5f;

      draw->AddRect(ImVec2(minimum.x + inset, minimum.y + inset), ImVec2(maximum.x - inset, maximum.y - inset),
                    ImGui::GetColorU32(ps_material_alpha(role.outline, 1.0f - position)), kFullyRounded,
                    ImDrawFlags_None, outline);
   }

   float off_diameter = ps_dp(16.0f);
   float on_diameter = ps_dp(24.0f);
   float diameter = off_diameter + (on_diameter - off_diameter) * position;

   if (pressed) {
      diameter = ps_dp(28.0f);
   }

   float travel = width - height;
   float centre_x = minimum.x + height * 0.5f + travel * position;
   ImVec2 centre = ImVec2(centre_x, minimum.y + height * 0.5f);

   draw_state_circle(draw, centre, ps_dp(20.0f), position > 0.5f ? role.primary : role.on_surface, hovered, pressed);

   ImVec4 handle = mixed(role.outline, role.on_primary, position);

   draw->AddCircleFilled(centre, diameter * 0.5f, ImGui::GetColorU32(handle));
}

bool ps_md_switch(const char *label, bool *value) {
   if (!ps_material_active()) {
      return ImGui::Checkbox(label, value);
   }

   const PSMaterialRoles &role = ps_material_roles();
   float width = ImGui::GetContentRegionAvail().x;
   float height = std::max(ps_md_switch_height(), ImGui::GetFrameHeight());
   ImVec2 origin = ImGui::GetCursorScreenPos();

   bool pressed = ImGui::InvisibleButton(label, ImVec2(width, height));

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
   const char *label_end = ImGui::FindRenderedTextEnd(label);
   ImVec2 label_size = ImGui::CalcTextSize(label, label_end);

   draw->AddText(ImVec2(origin.x, origin.y + (height - label_size.y) * 0.5f), ImGui::GetColorU32(role.on_surface), label,
                 label_end);
   ps_md_draw_switch(draw, ImVec2(origin.x + width - ps_md_switch_width(), origin.y + (height - ps_md_switch_height()) * 0.5f),
                     shown, ImGui::IsItemHovered(), ImGui::IsItemActive());

   return pressed;
}

bool ps_md_segmented(const char *id, const char *const *labels, int count, int *value) {
   const PSMaterialRoles &role = ps_material_roles();
   bool changed = false;

   if (!ps_material_active()) {
      for (int index = 0; index < count; index += 1) {
         if (index > 0) {
            ImGui::SameLine();
         }

         if (ImGui::RadioButton(labels[index], value, index)) {
            changed = true;
         }
      }

      return changed;
   }

   ImGui::PushID(id);

   float height = ImGui::GetFrameHeight();
   ImDrawList *draw = ImGui::GetWindowDrawList();
   float outline = std::max(1.0f, ps_dp(1.0f));
   float widths[16];
   float total = 0.0f;
   int shown = std::min(count, 16);

   ImGui::PushFont(ps_material_medium_font());

   for (int index = 0; index < shown; index += 1) {
      widths[index] = ImGui::CalcTextSize(labels[index]).x + ps_dp(40.0f);
      total += widths[index];
   }

   ImVec2 origin = ImGui::GetCursorScreenPos();
   float left = origin.x;

   for (int index = 0; index < shown; index += 1) {
      ImGui::SetCursorScreenPos(ImVec2(left, origin.y));
      ImGui::PushID(index);

      bool pressed = ImGui::InvisibleButton("##segment", ImVec2(widths[index], height));
      bool selected = *value == index;
      bool hovered = ImGui::IsItemHovered();

      if (pressed && !selected) {
         *value = index;
         changed = true;
         selected = true;
      }

      ImVec2 minimum = ImVec2(left, origin.y);
      ImVec2 maximum = ImVec2(left + widths[index], origin.y + height);
      ImDrawFlags corners = index == 0 ? ImDrawFlags_RoundCornersLeft
                                       : (index == shown - 1 ? ImDrawFlags_RoundCornersRight : ImDrawFlags_RoundCornersNone);
      ImVec4 content = selected ? role.on_secondary_container : role.on_surface;
      ImVec4 container = selected ? role.secondary_container : clear_colour();

      if (selected) {
         draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(container), kFullyRounded, corners);
      }

      if (hovered) {
         draw->AddRectFilled(minimum, maximum, ImGui::GetColorU32(ps_material_alpha(content, kPSStateHover)), kFullyRounded,
                             corners);
      }

      ImVec2 text_size = ImGui::CalcTextSize(labels[index]);
      float text_x = minimum.x + (widths[index] - text_size.x) * 0.5f;

      if (selected) {
         ps_md_draw_icon(draw, PS_ICON_OK, ImVec2(minimum.x + ps_dp(14.0f), minimum.y + height * 0.5f), 18.0f,
                         ImGui::GetColorU32(content));
         text_x += ps_dp(8.0f);
      }

      draw->AddText(ImVec2(text_x, minimum.y + (height - text_size.y) * 0.5f), ImGui::GetColorU32(content), labels[index]);

      ImGui::PopID();
      left += widths[index];
   }

   draw->AddRect(ImVec2(origin.x + outline * 0.5f, origin.y + outline * 0.5f),
                 ImVec2(origin.x + total - outline * 0.5f, origin.y + height - outline * 0.5f),
                 ImGui::GetColorU32(role.outline), kFullyRounded, ImDrawFlags_None, outline);

   for (int index = 1; index < shown; index += 1) {
      float x = origin.x;

      for (int before = 0; before < index; before += 1) {
         x += widths[before];
      }

      draw->AddLine(ImVec2(x, origin.y), ImVec2(x, origin.y + height), ImGui::GetColorU32(role.outline), outline);
   }

   ImGui::PopFont();
   ImGui::SetCursorScreenPos(origin);
   ImGui::Dummy(ImVec2(total, height));
   ImGui::PopID();

   return changed;
}

void ps_md_draw_icon(ImDrawList *draw, const char *icon, ImVec2 centre, float size_dp, ImU32 colour) {
   ImFont *font = ps_material_icon_font();
   float size = ps_dp(size_dp);
   ImVec2 extent = font->CalcTextSizeA(size, FLT_MAX, 0.0f, icon);

   draw->AddText(font, size, ImVec2(centre.x - extent.x * 0.5f, centre.y - extent.y * 0.5f), colour, icon);
}

void ps_md_text_fit(const char *text, const char *text_end) {
   ImGuiWindow *window = ImGui::GetCurrentWindow();

   if (window->SkipItems) {
      return;
   }

   if (text_end == nullptr) {
      text_end = text + std::strlen(text);
   }

   ImVec2 size = ImGui::CalcTextSize(text, text_end);
   float room = ImGui::GetContentRegionAvail().x;
   bool fits = size.x <= room || room <= 0.0f;

   if (fits) {
      ImGui::TextUnformatted(text, text_end);

      return;
   }

   ImVec2 position = ImVec2(window->DC.CursorPos.x, window->DC.CursorPos.y + window->DC.CurrLineTextBaseOffset);
   ImRect bounds(position, ImVec2(position.x + room, position.y + size.y));

   ImGui::ItemSize(size, 0.0f);

   if (!ImGui::ItemAdd(bounds, 0)) {
      return;
   }

   ImGui::RenderTextEllipsis(window->DrawList, bounds.Min, bounds.Max, bounds.Max.x, bounds.Max.x, text, text_end,
                             &size);
}

std::string ps_md_fit_text(const std::string &text, float width) {
   if (ImGui::CalcTextSize(text.c_str()).x <= width) {
      return text;
   }

   // A font without the ellipsis character (a pixel font, one the devs added) would draw a question mark.
   bool has_ellipsis = ImGui::GetFont()->FindGlyphNoFallback(static_cast<ImWchar>(0x2026)) != nullptr;
   const char *ellipsis = has_ellipsis ? "\xE2\x80\xA6" : "...";
   std::string cut = text;

   while (!cut.empty()) {
      // Drop one whole UTF-8 character: its continuation bytes, then its first byte.
      while (!cut.empty() && (static_cast<unsigned char>(cut.back()) & 0xC0) == 0x80) {
         cut.pop_back();
      }

      if (!cut.empty()) {
         cut.pop_back();
      }

      if (ImGui::CalcTextSize((cut + ellipsis).c_str()).x <= width) {
         break;
      }
   }

   return cut + ellipsis;
}

void ps_md_push_label_font(void) {
   ImGui::PushFont(ps_material_medium_font());
}

void ps_md_pop_label_font(void) {
   ImGui::PopFont();
}
