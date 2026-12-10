// The old Home page for PrismShade's built-in effects, kept on its own page
// now that Home belongs to the ReShade FX runtime. Its layout follows
// ReShade's draw_gui_home, as the old Home did.

#include "PSLegacyPage.h"

#include <stdio.h>
#include <string.h>

#include "PSDiagnostics.h"
#include "PSEngine.h"
#include "PSOverlayIcons.h"
#include "PSOverlayPrefs.h"
#include "PSOverlayTheme.h"
#include "PSPanelRegistry.h"
#include "PSParamWidgets.h"
#include "PSPresetsPage.h"
#include "PSReShadeWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"

namespace {

constexpr int kMaxLegacyEffects = 32;

struct LegacyState {
   char effect_filter[64] = "";
   int display_order[kMaxLegacyEffects] = {};
   bool display_order_ready = false;
   int focused_effect = -1;
   int pinned_effect = -1;
   bool variable_height_dirty = false;

   // ReShade's expanded state: bit 1 is the target (expanded or collapsed) and
   // bit 0 asks the next frame to apply it to every effect section.
   unsigned int expanded_state = 2;
};

LegacyState &legacy() {
   static LegacyState *state = new LegacyState();

   return *state;
}

int effect_count(void) {
   int count = ps_effect_panel_count();

   return count < kMaxLegacyEffects ? count : kMaxLegacyEffects;
}

void display_order_initialise(void) {
   LegacyState &state = legacy();

   if (state.display_order_ready) {
      return;
   }

   state.display_order_ready = true;

   for (int index = 0; index < kMaxLegacyEffects; index++) {
      state.display_order[index] = index;
   }
}

// The list order is presentation only: the render coordinator owns the order
// the built-in effects are applied in.
void display_order_active_to_top(void) {
   LegacyState &state = legacy();
   int count = effect_count();
   int reordered[kMaxLegacyEffects];
   int written = 0;

   for (int pass = 0; pass < 2; pass++) {
      bool wants_enabled = pass == 0;

      for (int position = 0; position < count; position++) {
         int index = state.display_order[position];
         bool enabled = slot_flag(ps_effect_panel(index)->enable_slot);

         if (enabled == wants_enabled) {
            reordered[written] = index;
            written++;
         }
      }
   }

   memcpy(state.display_order, reordered, sizeof(int) * static_cast<size_t>(count));
}

bool effect_matches_filter(const PSEffectPanel *panel) {
   const char *filter = legacy().effect_filter;

   if (filter[0] == '\0') {
      return true;
   }

   bool label_matches = strcasestr(panel->label, filter) != NULL;
   bool source_matches = strcasestr(panel->source, filter) != NULL;

   return label_matches || source_matches;
}

// One line per panel that has actually been drawn, so a headless run can prove
// the panel's widgets ran rather than merely surviving the frame.
void record_panel_drawn(int index, const PSEffectPanel *panel) {
   static unsigned int drawn_panels = 0;
   unsigned int panel_bit = 1u << static_cast<unsigned int>(index);

   if ((drawn_panels & panel_bit) != 0) {
      return;
   }

   drawn_panels |= panel_bit;

   char line[96];
   snprintf(line, sizeof(line), "legacy panel drawn index=%d label=%s", index, panel->label);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

void legacy_notice(void) {
   ImGui::PushStyleColor(ImGuiCol_Text, ps_theme_palette().warning);
   ImGui::TextWrapped("Legacy effects: PrismShade's built-in Metal effects, including newer experimental "
                      "additions. ReShade effects are on Home.");
   ImGui::PopStyleColor();
}

void technique_row(int index, const PSEffectPanel *panel) {
   bool enabled = slot_flag(panel->enable_slot);

   ImGui::PushID(index);

   char label[160];
   snprintf(label, sizeof(label), "%s [%s]", panel->label, panel->source);

   ImGui::PushStyleColor(ImGuiCol_Text, ImGui::GetStyleColorVec4(enabled ? ImGuiCol_Text : ImGuiCol_TextDisabled));

   bool status = enabled;

   if (ps_md_checkbox(label, &status)) {
      ps_engine_set_param(panel->enable_slot, status ? 1.0f : 0.0f);
   }

   ImGui::PopStyleColor();

   bool has_tooltip = panel->tooltip != NULL && panel->tooltip[0] != '\0';

   if (has_tooltip) {
      ImGui::SetItemTooltip("%s", panel->tooltip);
   }

   if (ImGui::IsItemClicked()) {
      legacy().focused_effect = index;
   }

   ImGui::PopID();
}

void technique_editor(void) {
   LegacyState &state = legacy();
   int count = effect_count();

   for (int position = 0; position < count; position++) {
      int index = state.display_order[position];
      const PSEffectPanel *panel = ps_effect_panel(index);

      if (effect_matches_filter(panel)) {
         technique_row(index, panel);
      }
   }
}

// As in ReShade, only effects that are on show their settings, plus the one a
// launch probe selected.
bool effect_shows_variables(int index, const PSEffectPanel *panel) {
   return slot_flag(panel->enable_slot) || index == legacy().pinned_effect;
}

void variable_section(int index, const PSEffectPanel *panel) {
   record_panel_drawn(index, panel);
   panel->draw();
}

void variable_editor_tree(void) {
   LegacyState &state = legacy();
   int count = effect_count();

   for (int index = 0; index < count; index++) {
      const PSEffectPanel *panel = ps_effect_panel(index);

      if (!effect_shows_variables(index, panel)) {
         continue;
      }

      bool is_focused = state.focused_effect == index;
      bool applies_expanded_state = (state.expanded_state & 1u) != 0;

      if (is_focused || applies_expanded_state) {
         ImGui::SetNextItemOpen(is_focused || (state.expanded_state >> 1) != 0);
      }

      ImGui::PushID(index);

      if (ImGui::TreeNodeEx(panel->label, ImGuiTreeNodeFlags_DefaultOpen)) {
         if (is_focused) {
            ImGui::SetScrollHereY(0.0f);
            state.focused_effect = -1;
         }

         variable_section(index, panel);
         ImGui::TreePop();
      }

      ImGui::PopID();
   }
}

void variable_editor_tabs(void) {
   LegacyState &state = legacy();
   ImGuiTabBarFlags flags = ImGuiTabBarFlags_TabListPopupButton | ImGuiTabBarFlags_FittingPolicyScroll;

   if (!ImGui::BeginTabBar("##legacy_variables", flags)) {
      return;
   }

   int count = effect_count();

   for (int index = 0; index < count; index++) {
      const PSEffectPanel *panel = ps_effect_panel(index);

      if (!effect_shows_variables(index, panel)) {
         continue;
      }

      bool is_focused = state.focused_effect == index;
      ImGuiTabItemFlags tab_flags = is_focused ? ImGuiTabItemFlags_SetSelected : ImGuiTabItemFlags_None;

      ImGui::PushID(index);

      if (ImGui::BeginTabItem(panel->label, NULL, tab_flags)) {
         if (is_focused) {
            state.focused_effect = -1;
         }

         // A child per tab, so scrolling the settings never moves the tabs.
         ImGui::BeginChild("##tab");
         variable_section(index, panel);
         ImGui::EndChild();
         ImGui::EndTabItem();
      }

      ImGui::PopID();
   }

   ImGui::EndTabBar();
}

void variable_editor(bool use_tabs) {
   ImGui::BeginChild("##legacy_variables", ImVec2(0.0f, 0.0f), ImGuiChildFlags_NavFlattened);

   if (use_tabs) {
      variable_editor_tabs();
   } else {
      variable_editor_tree();
   }

   ImGui::EndChild();

   legacy().expanded_state &= 2u;
}

void search_row(float button_width, bool use_tabs) {
   LegacyState &state = legacy();
   ImGuiStyle &style = ImGui::GetStyle();
   float auto_save_button_spacing = 2.0f;
   float button_count = use_tabs ? 1.0f : 2.0f;
   float search_width = -(button_count * (style.ItemSpacing.x + 2.0f + button_width));

   if (rs_search_input_box(state.effect_filter, static_cast<int>(sizeof(state.effect_filter)), search_width)) {
      state.expanded_state = 3;
   }

   ImGui::SameLine();

   if (ps_md_button("Active to top", ImVec2(auto_save_button_spacing + button_width, 0.0f))) {
      display_order_active_to_top();
   }

   if (!use_tabs) {
      ImGui::SameLine();

      const char *expand_label = (state.expanded_state & 2u) != 0 ? "Collapse all" : "Expand all";

      if (ps_md_button(expand_label, ImVec2(auto_save_button_spacing + button_width, 0.0f))) {
         state.expanded_state = (~state.expanded_state & 2u) | 1u;
      }
   }
}

void splitter(PSOverlayPrefs *prefs) {
   LegacyState &state = legacy();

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

void bottom_row(float button_width) {
   ImGuiStyle &style = ImGui::GetStyle();
   float auto_save_button_spacing = 2.0f;

   // The checkbox keeps its full label; Reload takes the rest of the row.
   float checkbox_width = ImGui::GetFrameHeight() + style.ItemInnerSpacing.x
      + ImGui::CalcTextSize("Legacy effects enabled").x + style.ItemSpacing.x;
   float reserved_width = auto_save_button_spacing + button_width;

   if (reserved_width < checkbox_width) {
      reserved_width = checkbox_width;
   }

   ImGui::Spacing();

   if (ps_md_button(PS_ICON_REFRESH " Reload", ImVec2(-reserved_width, 0.0f))) {
      ps_presets_reload();
   }

   ImGui::SetItemTooltip("Reload the current legacy preset from disk.");
   ImGui::SameLine();

   bool effects_enabled = ps_engine_is_enabled() != 0;

   if (ps_md_checkbox("Legacy effects enabled", &effects_enabled)) {
      ps_engine_set_enabled(effects_enabled ? 1 : 0);
   }

   ImGui::SetItemTooltip("Turn every legacy effect on or off. ReShade effects on Home are not affected.");
}

}  // namespace

void ps_legacy_page_select_effect(int index) {
   bool is_valid = index >= 0 && index < ps_effect_panel_count();

   if (is_valid) {
      legacy().focused_effect = index;
      legacy().pinned_effect = index;
   }
}

void ps_legacy_page_draw(void) {
   display_order_initialise();

   PSOverlayPrefs *prefs = ps_overlay_prefs();
   ImGuiStyle &style = ImGui::GetStyle();

   bool use_tabs = prefs->variable_editor_tabs;

   // ReShade's buttons are 12.5 font sizes wide. A narrow window or a large
   // font shrinks them so the search box always keeps half the row.
   float row_width = ImGui::GetContentRegionAvail().x;
   float button_count = use_tabs ? 1.0f : 2.0f;
   float widest_button = (row_width * 0.5f) / button_count - style.ItemSpacing.x - 2.0f;
   float label_width = ImGui::CalcTextSize("Active to top").x + style.FramePadding.x * 2.0f;
   float button_width = ImMax(ImMin(12.5f * ImGui::GetFontSize(), widest_button), label_width);

   legacy_notice();

   ImGui::Spacing();

   ps_presets_bar_draw();

   ImGui::Spacing();
   ImGui::Separator();
   ImGui::Spacing();

   search_row(button_width, use_tabs);

   ImGui::Spacing();

   if (ps_engine_is_enabled() == 0) {
      ImGui::TextUnformatted("Legacy effects are off. Check 'Legacy effects enabled' below to turn them on.");
      ImGui::Spacing();
   }

   float variables_height = ImMax(prefs->variable_editor_height, 20.0f);
   float bottom_height = ImGui::GetFrameHeightWithSpacing() + style.ItemSpacing.y + 17.0f + variables_height;
   bottom_height = ImMin(bottom_height, ImGui::GetContentRegionAvail().y - 20.0f);

   if (ImGui::BeginChild("##legacy_techniques", ImVec2(0.0f, -bottom_height), ImGuiChildFlags_Borders)) {
      technique_editor();
   }

   ImGui::EndChild();

   splitter(prefs);

   float variables_bottom = ImGui::GetFrameHeightWithSpacing() + style.ItemSpacing.y;

   if (ImGui::BeginChild("##legacy_variables_frame", ImVec2(0.0f, -variables_bottom), ImGuiChildFlags_Borders)) {
      variable_editor(use_tabs);
   }

   ImGui::EndChild();

   bottom_row(button_width);
}
