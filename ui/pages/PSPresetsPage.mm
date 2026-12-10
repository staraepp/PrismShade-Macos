#include "PSPresetsPage.h"

#include <float.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSConfig.h"
#include "PSConfigValue.h"
#include "PSDiagnostics.h"
#include "PSFinder.h"
#include "PSOverlayPages.h"
#include "PSOverlayTheme.h"
#include "PSParamWidgets.h"
#include "PSReShadeWidgets.h"
#include "PSSettingsPage.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"

static PSConfigEntry g_config_entries[PS_CONFIG_MAX];
static int g_config_count = 0;
static bool g_config_scanned = false;
static char g_config_selected[PS_CONFIG_NAME_MAX] = "";
static char g_config_name_field[PS_CONFIG_NAME_MAX] = "";
static char g_config_status[192] = "";
static bool g_config_status_ok = true;
static double g_config_status_time = -100.0;

// The preset the effects currently came from, as the preset bar shows it.
// Loading, saving, and creating a preset make it active.
static char g_preset_active[PS_CONFIG_NAME_MAX] = "";
static bool g_preset_active_initialised = false;

static void preset_set_active(const char *name) {
   snprintf(g_preset_active, sizeof(g_preset_active), "%s", name);
}

static void preset_initialise(void);

static void config_rescan(void) {
   g_config_count = ps_config_list(g_config_entries, PS_CONFIG_MAX);
   g_config_scanned = true;

   bool still_there = false;

   for (int index = 0; index < g_config_count; index++) {
      if (strcmp(g_config_entries[index].name, g_config_selected) == 0) {
         still_there = true;
      }
   }

   if (!still_there) {
      g_config_selected[0] = '\0';
   }
}

static void config_status(bool ok, const char *format, ...) {
   va_list args;

   va_start(args, format);
   vsnprintf(g_config_status, sizeof(g_config_status), format, args);
   va_end(args);

   g_config_status_ok = ok;
   g_config_status_time = ImGui::GetTime();
}

static const PSConfigEntry *config_selected_entry(void) {
   for (int index = 0; index < g_config_count; index++) {
      if (strcmp(g_config_entries[index].name, g_config_selected) == 0) {
         return &g_config_entries[index];
      }
   }

   return NULL;
}

static void config_select(const char *name) {
   snprintf(g_config_selected, sizeof(g_config_selected), "%s", name);
   snprintf(g_config_name_field, sizeof(g_config_name_field), "%s", name);
}

// The name a typed one is saved under: the characters a file name can't keep
// are dropped, so the selection and status match the file written.
static bool config_saved_name(const char *typed, char *out, size_t capacity) {
   return ps_config_sanitize_name(typed, out, capacity) != 0;
}

static bool config_do_save(const char *typed) {
   char name[PS_CONFIG_NAME_MAX];

   if (!config_saved_name(typed, name, sizeof(name))) {
      config_status(false, "Use letters, digits, spaces, '-', '_' or '.' in the name");

      return false;
   }

   if (ps_config_save(name)) {
      config_rescan();
      config_select(name);
      preset_set_active(name);
      config_status(true, "Saved '%s'", name);

      return true;
   }

   config_status(false, "%s", ps_config_last_error());

   return false;
}

static bool config_do_create_from_defaults(const char *name) {
   if (ps_config_create_from_defaults(name)) {
      config_rescan();
      config_select(name);
      preset_set_active(name);
      config_status(true, "Created '%s' from the defaults", name);

      return true;
   }

   config_status(false, "%s", ps_config_last_error());

   return false;
}

static void config_do_load(const char *name) {
   PSConfigReport report;

   if (!ps_config_load(name, &report)) {
      config_status(false, "%s", ps_config_last_error());

      return;
   }

   preset_set_active(name);
   config_status(true, "Loaded '%s': %d applied, %d on defaults, %d not in this build",
                 name, report.applied, report.missing, report.unknown);
}

static PSConfigDetail g_config_detail;
static char g_config_detail_pending[PS_CONFIG_NAME_MAX] = "";
static char g_config_detail_filter[64] = "";
static bool g_config_show_present = true;
static bool g_config_show_missing = true;
static bool g_config_show_unknown = true;
static bool g_config_show_ignored = true;

static float g_config_detail_width = 0.0f;

static const ImVec4 kConfigPresentColor = ImVec4(0.40f, 0.85f, 0.45f, 1.0f);
static const ImVec4 kConfigMissingColor = ImVec4(0.95f, 0.75f, 0.30f, 1.0f);
static const ImVec4 kConfigUnknownColor = ImVec4(0.90f, 0.35f, 0.35f, 1.0f);

static bool config_field_visible(const PSConfigField *field) {
   bool shown = false;

   if (field->state == PS_CONFIG_FIELD_PRESENT) {
      shown = g_config_show_present;
   } else if (field->state == PS_CONFIG_FIELD_MISSING) {
      shown = g_config_show_missing;
   } else if (field->state == PS_CONFIG_FIELD_UNKNOWN) {
      shown = g_config_show_unknown;
   } else {
      shown = g_config_show_ignored;
   }

   if (!shown) {
      return false;
   }

   bool filtered = g_config_detail_filter[0] != '\0';

   if (filtered && strcasestr(field->key, g_config_detail_filter) == NULL) {
      return false;
   }

   return true;
}

static const char *kConfigToggleLabels[] = {"In file", "Not configured",
                                            "Not in this build", "Engine owned"};

static const ImVec4 kConfigIgnoredColor = ImVec4(0.64f, 0.70f, 0.78f, 1.0f);

static float config_toggle_width(const char *label, int count) {
   ImGuiStyle &style = ImGui::GetStyle();

   char number[16];
   snprintf(number, sizeof(number), "%d", count);

   return ImGui::GetFrameHeight() + style.ItemInnerSpacing.x + ImGui::CalcTextSize(label).x +
          style.ItemInnerSpacing.x + ImGui::CalcTextSize(number).x;
}

// Counts double as the filter switches, so the summary line is also how the
// table is narrowed down to one kind of row. The four sit on an even rhythm:
// each count binds tight to its own label and the leftover width is split
// equally between the groups, so the row reads as four units rather than eight.
static void config_detail_summary(void) {
   const PSConfigDetail *detail = &g_config_detail;

   ImGui::TextDisabled("Saved %s   format %d   %d line%s",
                       detail->saved[0] != '\0' ? detail->saved : "unknown", detail->format,
                       detail->count, detail->count == 1 ? "" : "s");

   ImGui::Spacing();

   ImGuiStyle &style = ImGui::GetStyle();

   bool *flags[] = {&g_config_show_present, &g_config_show_missing,
                    &g_config_show_unknown, &g_config_show_ignored};
   const int counts[] = {detail->present, detail->missing, detail->unknown, detail->ignored};
   const ImVec4 colors[] = {kConfigPresentColor, kConfigMissingColor,
                            kConfigUnknownColor, kConfigIgnoredColor};

   float widths[4];
   float total = 0.0f;

   for (int index = 0; index < 4; index++) {
      widths[index] = config_toggle_width(kConfigToggleLabels[index], counts[index]);
      total += widths[index];
   }

   float avail = ImGui::GetContentRegionAvail().x;
   float gap = (avail - total) / 3.0f;

   if (gap < style.ItemSpacing.x) {
      gap = style.ItemSpacing.x;
   }

   float cursor = ImGui::GetCursorPosX();

   for (int index = 0; index < 4; index++) {
      if (index > 0) {
         ImGui::SameLine();
      }

      ImGui::SetCursorPosX(cursor);

      ImGui::PushStyleColor(ImGuiCol_Text, colors[index]);
      ps_md_checkbox(kConfigToggleLabels[index], flags[index]);
      ImGui::PopStyleColor();

      ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
      ImGui::TextDisabled("%d", counts[index]);

      cursor += widths[index] + gap;
   }

   ImGui::SetNextItemWidth(-FLT_MIN);
   ImGui::InputTextWithHint("##config_detail_filter", "Filter parameters",
                            g_config_detail_filter, sizeof(g_config_detail_filter));
}

static void config_detail_row(const PSConfigField *field) {
   ImVec4 row_tint = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);

   if (field->state == PS_CONFIG_FIELD_MISSING) {
      row_tint = ImVec4(kConfigMissingColor.x, kConfigMissingColor.y, kConfigMissingColor.z, 0.10f);
   } else if (field->state == PS_CONFIG_FIELD_UNKNOWN) {
      row_tint = ImVec4(kConfigUnknownColor.x, kConfigUnknownColor.y, kConfigUnknownColor.z, 0.13f);
   }

   ImGui::TableNextRow();

   if (row_tint.w > 0.0f) {
      ImGui::TableSetBgColor(ImGuiTableBgTarget_RowBg0, ImGui::GetColorU32(row_tint));
   }

   ImGui::TableSetColumnIndex(0);

   if (field->state == PS_CONFIG_FIELD_UNKNOWN) {
      ImGui::TextColored(kConfigUnknownColor, "%s", field->key);
   } else if (field->state == PS_CONFIG_FIELD_IGNORED) {
      ImGui::TextDisabled("%s", field->key);
   } else {
      ImGui::TextUnformatted(field->key);
   }

   ImGui::TableSetColumnIndex(1);

   if (field->state == PS_CONFIG_FIELD_MISSING) {
      ImGui::TextDisabled("not set");
   } else {
      ImGui::Text("%.3f", field->value);
   }

   ImGui::TableSetColumnIndex(2);

   if (field->state == PS_CONFIG_FIELD_UNKNOWN) {
      ImGui::TextDisabled("no slot");
   } else {
      ImGui::Text("%.3f", field->current);
   }

   ImGui::TableSetColumnIndex(3);

   if (field->state == PS_CONFIG_FIELD_UNKNOWN) {
      ImGui::TextColored(kConfigUnknownColor, "dropped, this build has no such parameter");
   } else if (field->state == PS_CONFIG_FIELD_IGNORED) {
      ImGui::TextDisabled("skipped, the engine owns this slot");
   } else if (field->state == PS_CONFIG_FIELD_MISSING) {
      ImGui::TextColored(kConfigMissingColor, "falls back to its default %.3f", field->value);
   } else if (fabsf(field->value - field->current) > 0.0005f) {
      ImGui::TextColored(kConfigPresentColor, "%.3f -> %.3f", field->current, field->value);
   } else {
      ImGui::TextDisabled("already at this value");
   }
}

static void config_detail_table(void) {
   ImGuiStyle &style = ImGui::GetStyle();

   ImGuiTableFlags flags = ImGuiTableFlags_ScrollY | ImGuiTableFlags_RowBg |
                           ImGuiTableFlags_BordersOuter | ImGuiTableFlags_BordersInnerV |
                           ImGuiTableFlags_SizingStretchProp;

   float footer_height = ImGui::GetFrameHeightWithSpacing() + style.ItemSpacing.y;

   if (!ImGui::BeginTable("config_detail", 4, flags, ImVec2(0.0f, -footer_height))) {
      return;
   }

   ImGui::TableSetupScrollFreeze(0, 1);
   ImGui::TableSetupColumn("Parameter", ImGuiTableColumnFlags_WidthStretch, 0.30f);
   ImGui::TableSetupColumn("In config", ImGuiTableColumnFlags_WidthStretch, 0.15f);
   ImGui::TableSetupColumn("Live now", ImGuiTableColumnFlags_WidthStretch, 0.15f);
   ImGui::TableSetupColumn("On load", ImGuiTableColumnFlags_WidthStretch, 0.40f);
   ImGui::TableHeadersRow();

   const PSConfigField *visible[PS_CONFIG_FIELD_MAX];
   int shown = 0;

   for (int index = 0; index < g_config_detail.count; index++) {
      const PSConfigField *field = &g_config_detail.fields[index];

      if (config_field_visible(field)) {
         visible[shown] = field;
         shown++;
      }
   }

   if (shown == 0) {
      ImGui::TableNextRow();
      ImGui::TableSetColumnIndex(0);
      ImGui::TextDisabled("Nothing matches those filters");
   } else {
      ImGuiListClipper clipper;
      clipper.Begin(shown);

      while (clipper.Step()) {
         for (int row = clipper.DisplayStart; row < clipper.DisplayEnd; row++) {
            config_detail_row(visible[row]);
         }
      }
   }

   ImGui::EndTable();
}

// The panel's font and style are scaled, so a fixed pixel size clips its own
// content. Measure what the modal actually needs once per open and size to that.
static void config_detail_measure(void) {
   ImGuiStyle &style = ImGui::GetStyle();
   const PSConfigDetail *detail = &g_config_detail;

   const int counts[] = {detail->present, detail->missing, detail->unknown, detail->ignored};

   float summary = style.ItemSpacing.x * 3.0f;

   for (int index = 0; index < 4; index++) {
      summary += config_toggle_width(kConfigToggleLabels[index], counts[index]);
   }

   float key_width = ImGui::CalcTextSize("Parameter").x;

   for (int index = 0; index < detail->count; index++) {
      float width = ImGui::CalcTextSize(detail->fields[index].key).x;

      if (width > key_width) {
         key_width = width;
      }
   }

   float value_width = ImGui::CalcTextSize("-0000.000").x;
   float verdict_width = ImGui::CalcTextSize("dropped, this build has no such parameter").x;

   float table = key_width + value_width * 2.0f + verdict_width;

   table += style.CellPadding.x * 8.0f + style.ScrollbarSize;

   float content = summary > table ? summary : table;

   g_config_detail_width = content + style.WindowPadding.x * 2.0f;

   char line[160];
   snprintf(line, sizeof(line), "inspect modal width=%.0f summary=%.0f table=%.0f scale=%.2f",
            g_config_detail_width, summary, table, ps_param_widgets_scale());
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

// Reading a config before applying it: every parameter this build has, every key
// the file carries, and what a load would do with each one.
static void config_detail_popup(void) {
   ImGuiViewport *viewport = ImGui::GetMainViewport();
   ImVec2 center = viewport->GetCenter();

   float margin = 48.0f * ps_param_widgets_scale();
   float widest = viewport->WorkSize.x - margin;
   float tallest = viewport->WorkSize.y - margin;

   float width = g_config_detail_width;

   if (width > widest) {
      width = widest;
   }

   float height = 560.0f * ps_param_widgets_scale();

   if (height > tallest) {
      height = tallest;
   }

   ImGui::SetNextWindowPos(center, ImGuiCond_Appearing, ImVec2(0.5f, 0.5f));
   ImGui::SetNextWindowSize(ImVec2(width, height), ImGuiCond_Always);
   ImGui::SetNextWindowSizeConstraints(ImVec2(width, 240.0f * ps_param_widgets_scale()),
                                       ImVec2(widest, tallest));

   if (!ImGui::BeginPopupModal("Inspect config", NULL, 0)) {
      return;
   }

   ImGui::Text("%s", g_config_detail.name);

   // Positive control for the sizing: what the window actually handed the
   // content, measured from inside it rather than assumed.
   static float reported_region = 0.0f;
   float region = ImGui::GetContentRegionAvail().x;

   if (fabsf(region - reported_region) > 0.5f) {
      reported_region = region;

      char line[128];
      snprintf(line, sizeof(line), "inspect modal region=%.0f needed=%.0f",
               region, g_config_detail_width - ImGui::GetStyle().WindowPadding.x * 2.0f);
      ps_diag_write("/tmp/prismshade_ui.txt", line);
   }

   config_detail_summary();
   ImGui::Spacing();
   config_detail_table();

   ImGuiStyle &style = ImGui::GetStyle();
   float load_width = ImGui::CalcTextSize("Load this config").x + style.FramePadding.x * 4.0f;
   float close_width = ImGui::CalcTextSize("Close").x + style.FramePadding.x * 4.0f;

   if (ps_md_button("Load this config", ImVec2(load_width, 0.0f))) {
      config_do_load(g_config_detail.name);
      ImGui::CloseCurrentPopup();
   }

   ImGui::SameLine();
   ImGui::SetCursorPosX(ImGui::GetCursorPosX() + ImGui::GetContentRegionAvail().x - close_width);

   if (ps_md_button("Close##inspect", ImVec2(close_width, 0.0f))) {
      ImGui::CloseCurrentPopup();
   }

   ImGui::EndPopup();
}

// The list is the only place a config's name is authoritative, so every action
// reads the selection back out of it rather than trusting the text field.
static void config_list_box(void) {
   float row_height = ImGui::GetTextLineHeightWithSpacing();

   if (!ImGui::BeginListBox("##config_list", ImVec2(-FLT_MIN, row_height * 6.0f))) {
      return;
   }

   if (g_config_count == 0) {
      ImGui::TextDisabled("No presets yet. Type a name below and press Save.");
   }

   for (int index = 0; index < g_config_count; index++) {
      const PSConfigEntry *entry = &g_config_entries[index];
      bool selected = strcmp(entry->name, g_config_selected) == 0;

      char label[PS_CONFIG_NAME_MAX + 16];
      snprintf(label, sizeof(label), "%s%s##config_%d", entry->startup ? "* " : "", entry->name, index);

      if (ImGui::Selectable(label, selected)) {
         config_select(entry->name);
      }

      if (ImGui::IsItemHovered() && ImGui::IsMouseDoubleClicked(ImGuiMouseButton_Left)) {
         snprintf(g_config_detail_pending, sizeof(g_config_detail_pending), "%s", entry->name);
      }

      if (entry->saved[0] != '\0') {
         float date_width = ImGui::CalcTextSize(entry->saved).x;

         ImGui::SameLine();
         ImGui::SetCursorPosX(ImGui::GetCursorPosX() + ImGui::GetContentRegionAvail().x - date_width);
         ImGui::TextDisabled("%s", entry->saved);
      }
   }

   ImGui::EndListBox();
}

static void config_name_row(void) {
   ImGuiStyle &style = ImGui::GetStyle();

   float save_width = ImGui::CalcTextSize("Save").x + style.FramePadding.x * 4.0f;
   float field_width = ImGui::GetContentRegionAvail().x - save_width - style.ItemSpacing.x;

   ImGui::SetNextItemWidth(field_width);
   bool submitted = ImGui::InputTextWithHint("##config_name", "Preset name", g_config_name_field,
                                             sizeof(g_config_name_field),
                                             ImGuiInputTextFlags_EnterReturnsTrue);

   char name[PS_CONFIG_NAME_MAX];
   bool typed = g_config_name_field[0] != '\0';
   bool named = config_saved_name(g_config_name_field, name, sizeof(name));

   ImGui::SameLine();

   if (!named) {
      ImGui::BeginDisabled();
   }

   bool pressed = ps_md_button("Save", ImVec2(save_width, 0.0f));

   if (!named) {
      ImGui::EndDisabled();
   }

   if (typed && !named) {
      ImGui::TextDisabled("Use letters, digits, spaces, '-', '_' or '.'.");
   }

   bool wants_save = named && (pressed || submitted);

   if (wants_save) {
      if (ps_config_exists(name)) {
         ImGui::OpenPopup("Overwrite config");
      } else {
         config_do_save(name);
      }
   }
}

static void config_action_rows(void) {
   const PSConfigEntry *entry = config_selected_entry();
   bool has_selection = entry != NULL;

   if (!has_selection) {
      ImGui::BeginDisabled();
   }

   static const char *actions[] = {"Load", "Rename", "Duplicate"};
   int action = preset_row("config_actions", actions, 3);

   const char *startup_label = has_selection && entry->startup ? "Unset startup" : "Set startup";
   const char *manage[] = {"Delete", startup_label, "Open folder"};
   int manage_action = preset_row("config_manage", manage, 3);

   if (!has_selection) {
      ImGui::EndDisabled();
   }

   if (action == 0) {
      config_do_load(g_config_selected);
   } else if (action == 1) {
      char renamed[PS_CONFIG_NAME_MAX];
      bool renamed_named = config_saved_name(g_config_name_field, renamed, sizeof(renamed));

      if (renamed_named && ps_config_rename(g_config_selected, renamed)) {

         bool was_active = strcmp(g_preset_active, g_config_selected) == 0;

         config_rescan();
         config_select(renamed);

         if (was_active) {
            preset_set_active(renamed);
         }

         config_status(true, "Renamed to '%s'", renamed);
      } else if (!renamed_named) {
         config_status(false, "Use letters, digits, spaces, '-', '_' or '.' in the name");
      } else {
         config_status(false, "%s", ps_config_last_error());
      }
   } else if (action == 2) {
      char copy[PS_CONFIG_NAME_MAX];
      bool copy_named = config_saved_name(g_config_name_field, copy, sizeof(copy));

      if (copy_named && ps_config_duplicate(g_config_selected, copy)) {
         config_rescan();
         config_select(copy);
         config_status(true, "Duplicated to '%s'", copy);
      } else if (!copy_named) {
         config_status(false, "Use letters, digits, spaces, '-', '_' or '.' in the name");
      } else {
         config_status(false, "%s", ps_config_last_error());
      }
   }

   if (manage_action == 0) {
      ImGui::OpenPopup("Delete config");
   } else if (manage_action == 1) {
      bool already = entry != NULL && entry->startup;

      ps_config_set_startup(already ? "" : g_config_selected);
      config_rescan();
      config_status(true, already ? "Cleared the startup config" : "'%s' loads at startup",
                    g_config_selected);
   } else if (manage_action == 2) {
      ps_finder_open_directory(ps_config_directory());
   }
}

static void config_confirm_popups(void) {
   ImVec2 center = ImGui::GetMainViewport()->GetCenter();

   ImGui::SetNextWindowPos(center, ImGuiCond_Appearing, ImVec2(0.5f, 0.5f));

   clamp_next_window_to_viewport(0.0f);

   if (ImGui::BeginPopupModal("Overwrite config", NULL, ImGuiWindowFlags_AlwaysAutoResize)) {
      char name[PS_CONFIG_NAME_MAX];
      config_saved_name(g_config_name_field, name, sizeof(name));

      ImGui::Text("'%s' already exists. Replace it with the current settings?", name);
      ImGui::Spacing();

      if (ps_md_button("Overwrite", ImVec2(140.0f, 0.0f))) {
         config_do_save(name);
         ImGui::CloseCurrentPopup();
      }

      ImGui::SameLine();

      if (ps_md_button("Cancel##overwrite", ImVec2(140.0f, 0.0f))) {
         ImGui::CloseCurrentPopup();
      }

      ImGui::EndPopup();
   }

   ImGui::SetNextWindowPos(center, ImGuiCond_Appearing, ImVec2(0.5f, 0.5f));

   clamp_next_window_to_viewport(0.0f);

   if (ImGui::BeginPopupModal("Delete config", NULL, ImGuiWindowFlags_AlwaysAutoResize)) {
      ImGui::Text("Delete '%s'? This cannot be undone.", g_config_selected);
      ImGui::Spacing();

      bool confirmed = ps_md_button("Delete", ImVec2(140.0f, 0.0f));

      if (confirmed) {
         char deleted[PS_CONFIG_NAME_MAX];
         snprintf(deleted, sizeof(deleted), "%s", g_config_selected);

         if (ps_config_delete(deleted)) {
            if (strcmp(g_preset_active, deleted) == 0) {
               g_preset_active[0] = '\0';
            }

            config_rescan();
            config_status(true, "Deleted '%s'", deleted);
         } else {
            config_status(false, "%s", ps_config_last_error());
         }

         ImGui::CloseCurrentPopup();
      }

      ImGui::SameLine();

      if (ps_md_button("Cancel##delete", ImVec2(140.0f, 0.0f))) {
         ImGui::CloseCurrentPopup();
      }

      ImGui::EndPopup();
   }

   ImGui::SetNextWindowPos(center, ImGuiCond_Appearing, ImVec2(0.5f, 0.5f));

   clamp_next_window_to_viewport(0.0f);

   if (ImGui::BeginPopupModal("Reset parameters", NULL, ImGuiWindowFlags_AlwaysAutoResize)) {
      ImGui::TextUnformatted("Return every parameter to its built-in default?");
      ImGui::Spacing();

      if (ps_md_button("Reset", ImVec2(140.0f, 0.0f))) {
         ps_config_reset_defaults();
         config_status(true, "Every parameter is back on its default");
         ImGui::CloseCurrentPopup();
      }

      ImGui::SameLine();

      if (ps_md_button("Cancel##reset", ImVec2(140.0f, 0.0f))) {
         ImGui::CloseCurrentPopup();
      }

      ImGui::EndPopup();
   }
}

// Configs are named snapshots of the whole parameter vector, keyed by parameter
// name rather than by slot, so a file saved before a feature existed still
// restores everything that does exist and quietly ignores what no longer does.
void ps_presets_page_draw(void) {
   preset_initialise();

   if (!g_config_scanned) {
      config_rescan();
      snprintf(g_config_name_field, sizeof(g_config_name_field), "%s", ps_config_startup_name());

      // Headless probe, same shape as PS_OVERLAY_VISIBLE: opens the inspector on
      // a named config at launch so the table renders without a live double-click.
      const char *inspect_env = getenv("PS_CONFIG_INSPECT");

      if (inspect_env != NULL && inspect_env[0] != '\0') {
         snprintf(g_config_detail_pending, sizeof(g_config_detail_pending), "%s", inspect_env);
      }
   }

   config_list_box();

   if (g_config_detail_pending[0] != '\0') {
      if (ps_config_inspect(g_config_detail_pending, &g_config_detail)) {
         config_detail_measure();
         ImGui::OpenPopup("Inspect config");
      } else {
         config_status(false, "%s", ps_config_last_error());
      }

      g_config_detail_pending[0] = '\0';
   }

   config_name_row();
   config_action_rows();

   ImGui::Spacing();

   ImGuiStyle &style = ImGui::GetStyle();
   float reset_width = ImGui::CalcTextSize("Reset to defaults").x + style.FramePadding.x * 4.0f;
   float refresh_width = ImGui::CalcTextSize("Rescan").x + style.FramePadding.x * 4.0f;

   if (ps_md_button("Reset to defaults", ImVec2(reset_width, 0.0f))) {
      ImGui::OpenPopup("Reset parameters");
   }

   ImGui::SameLine();
   ImGui::SetCursorPosX(ImGui::GetCursorPosX() + ImGui::GetContentRegionAvail().x - refresh_width);

   if (ps_md_button("Rescan", ImVec2(refresh_width, 0.0f))) {
      config_rescan();
      config_status(true, "Found %d config%s", g_config_count, g_config_count == 1 ? "" : "s");
   }

   config_confirm_popups();
   config_detail_popup();

   if (g_config_status[0] != '\0') {
      const PSOverlayPalette &palette = ps_theme_palette();
      ImVec4 ok_color = palette.success;
      ImVec4 bad_color = palette.danger;

      ImGui::PushTextWrapPos(0.0f);
      ImGui::TextColored(g_config_status_ok ? ok_color : bad_color, "%s", g_config_status);
      ImGui::PopTextWrapPos();
   }

   ImGui::PushTextWrapPos(0.0f);
   ImGui::TextDisabled("%s", ps_config_directory());
   ImGui::PopTextWrapPos();

   ImGui::Spacing();
}

static void preset_initialise(void) {
   if (g_preset_active_initialised) {
      return;
   }

   g_preset_active_initialised = true;

   if (!g_config_scanned) {
      config_rescan();
      snprintf(g_config_name_field, sizeof(g_config_name_field), "%s", ps_config_startup_name());
   }

   const char *startup = ps_config_startup_name();

   if (startup[0] != '\0') {
      preset_set_active(startup);
   }
}

static int preset_active_index(void) {
   for (int index = 0; index < g_config_count; index++) {
      if (strcmp(g_config_entries[index].name, g_preset_active) == 0) {
         return index;
      }
   }

   return -1;
}

static void preset_step(int step) {
   if (g_config_count == 0) {
      config_status(false, "No presets yet. Press + to make one.");
      return;
   }

   int current = preset_active_index();
   int target = current < 0 ? (step > 0 ? 0 : g_config_count - 1) : current + step;

   if (target < 0) {
      target = g_config_count - 1;
   } else if (target >= g_config_count) {
      target = 0;
   }

   config_select(g_config_entries[target].name);
   config_do_load(g_config_entries[target].name);
}

static void preset_browse_popup(float width) {
   ImGui::SetNextWindowSizeConstraints(ImVec2(width, 0.0f), ImVec2(width, FLT_MAX));

   if (!ImGui::BeginPopup("##browse")) {
      return;
   }

   if (g_config_count == 0) {
      ImGui::TextDisabled("No presets in %s", ps_config_directory());
   }

   for (int index = 0; index < g_config_count; index++) {
      const PSConfigEntry *entry = &g_config_entries[index];
      bool is_active = strcmp(entry->name, g_preset_active) == 0;

      char label[PS_CONFIG_NAME_MAX + 16];
      snprintf(label, sizeof(label), "%s##pick_%d", entry->name, index);

      if (ImGui::Selectable(label, is_active)) {
         config_select(entry->name);
         config_do_load(entry->name);
      }

      if (is_active && ImGui::IsWindowAppearing()) {
         ImGui::SetScrollHereY();
      }
   }

   ImGui::EndPopup();
}

static bool g_preset_inherit_current = true;
static char g_preset_create_name[PS_CONFIG_NAME_MAX] = "";
static char g_preset_create_problem[192] = "";

// Translated from ReShade's "##create" popup: a new preset either inherits the
// current values or starts from the defaults. Naming an existing preset loads
// it instead. Unlike ReShade it inherits by default, so pressing + never
// throws away the current look, and it has a Create button beside Enter. A
// preset that can't be saved leaves the look as it was and the popup open.
static void preset_create_popup(void) {
   if (!ImGui::BeginPopup("##create")) {
      return;
   }

   ps_md_checkbox("Inherit current preset", &g_preset_inherit_current);
   ImGui::SetItemTooltip("Start from the current settings. Unchecked starts from the defaults.");

   if (ImGui::IsWindowAppearing()) {
      g_preset_create_name[0] = '\0';
      g_preset_create_problem[0] = '\0';
      ImGui::SetKeyboardFocusHere();
   }

   ImGui::SetNextItemWidth(16.0f * ImGui::GetFontSize());
   bool submitted = ImGui::InputTextWithHint("##preset_name", "Preset name", g_preset_create_name,
                                             sizeof(g_preset_create_name), ImGuiInputTextFlags_EnterReturnsTrue);

   // The name the preset is saved under, without characters a file name can't keep.
   char name[PS_CONFIG_NAME_MAX];
   bool typed = g_preset_create_name[0] != '\0';
   bool named = ps_config_sanitize_name(g_preset_create_name, name, sizeof(name)) != 0;

   ImGui::SameLine();
   ImGui::BeginDisabled(!named);
   bool pressed = ps_md_button("Create");
   ImGui::EndDisabled();

   bool exists = named && ps_config_exists(name) != 0;

   if (typed && !named) {
      ImGui::TextDisabled("Use letters, digits, spaces, '-', '_' or '.'.");
   } else if (exists) {
      ImGui::TextDisabled("A preset with this name exists; creating loads it.");
   }

   if (g_preset_create_problem[0] != '\0') {
      ImGui::PushTextWrapPos(ImGui::GetFontSize() * 24.0f);
      ImGui::TextColored(ps_theme_palette().danger, "%s", g_preset_create_problem);
      ImGui::PopTextWrapPos();
   }

   if ((submitted || pressed) && named) {
      bool done = true;

      if (exists) {
         config_select(name);
         config_do_load(name);
      } else if (g_preset_inherit_current) {
         done = config_do_save(name);
      } else {
         done = config_do_create_from_defaults(name);
      }

      if (done) {
         ImGui::CloseCurrentPopup();
      } else {
         snprintf(g_preset_create_problem, sizeof(g_preset_create_problem), "%s", ps_config_last_error());
      }
   }

   ImGui::EndPopup();
}

static void preset_context_menu(void) {
   if (!ImGui::BeginPopupContextItem("##preset_context")) {
      return;
   }

   float button_width = 18.0f * ImGui::GetFontSize();

   if (ps_md_button("Open presets folder", ImVec2(button_width, 0.0f))) {
      ps_finder_open_directory(ps_config_directory());
      ImGui::CloseCurrentPopup();
   }

   if (ps_md_button("Manage presets", ImVec2(button_width, 0.0f))) {
      ps_overlay_request_page(PS_PAGE_SETTINGS);
      ps_settings_page_open_presets();
      ImGui::CloseCurrentPopup();
   }

   if (ps_md_button("Rescan preset folder", ImVec2(button_width, 0.0f))) {
      config_rescan();
      ImGui::CloseCurrentPopup();
   }

   ImGui::EndPopup();
}

void ps_presets_step(int step) {
   preset_initialise();
   config_rescan();
   preset_step(step < 0 ? -1 : 1);
}

void ps_presets_reload(void) {
   preset_initialise();
   config_rescan();

   bool has_active = g_preset_active[0] != '\0';

   if (has_active && ps_config_exists(g_preset_active) != 0) {
      config_do_load(g_preset_active);
   }
}

const char *ps_presets_active_name(void) {
   preset_initialise();

   return g_preset_active;
}

// Translated from ReShade's preset row in draw_gui_home: previous and next
// arrows, the preset button that opens the preset list, the folder button,
// then save and add. ReShade's auto-save and undo buttons have no counterpart
// here.
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
void ps_presets_bar_draw(void) {
   preset_initialise();

   ImGuiStyle &style = ImGui::GetStyle();

   float button_height = ImGui::GetFrameHeight();
   float button_spacing = style.ItemInnerSpacing.x;
   float save_width = ImGui::CalcTextSize("Save").x + style.FramePadding.x * 2.0f;

   if (ps_md_arrow_button("<", ImGuiDir_Left, ImVec2(button_height, button_height))) {
      preset_step(-1);
   }

   ImGui::SetItemTooltip("Previous preset");
   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_arrow_button(">", ImGuiDir_Right, ImVec2(button_height, button_height))) {
      preset_step(1);
   }

   ImGui::SetItemTooltip("Next preset");
   ImGui::SameLine();

   bool has_active = g_preset_active[0] != '\0';

   ImVec2 browse_position = ImGui::GetCursorScreenPos();
   float browse_width = ImGui::GetContentRegionAvail().x -
                        (button_height + button_spacing + save_width + button_spacing + button_height +
                         button_spacing);

   std::string browse_label = ps_md_fit_text(has_active ? g_preset_active : "(no preset)",
                                             browse_width - ImGui::GetStyle().FramePadding.x * 2.0f) +
                              "###browse_button";

   ImGui::PushStyleVar(ImGuiStyleVar_ButtonTextAlign, ImVec2(0.0f, 0.5f));

   if (ImGui::ButtonEx(browse_label.c_str(), ImVec2(browse_width, 0.0f), ImGuiButtonFlags_NoNavFocus)) {
      config_rescan();
      ImGui::OpenPopup("##browse");
   }

   ImGui::PopStyleVar();

   preset_context_menu();

   ImGui::SameLine(0.0f, button_spacing);

   if (rs_folder_button("##presets_folder", button_height)) {
      ps_finder_open_directory(ps_config_directory());
   }

   ImGui::SetItemTooltip("Open the presets folder in Finder.");
   ImGui::SameLine(0.0f, button_spacing);
   ImGui::BeginDisabled(!has_active);

   if (ImGui::ButtonEx("Save", ImVec2(save_width, button_height), ImGuiButtonFlags_NoNavFocus)) {
      config_do_save(g_preset_active);
   }

   ImGui::EndDisabled();
   ImGui::SetItemTooltip("Save the current preset.");
   ImGui::SameLine(0.0f, button_spacing);

   if (ps_md_button_ex("+", ImVec2(button_height, button_height),
                       ImGuiButtonFlags_NoNavFocus | ImGuiButtonFlags_PressedOnClick)) {
      ImGui::OpenPopup("##create");
   }

   ImGui::SetItemTooltip("Add a new preset.");

   float popup_width = browse_width > 450.0f ? browse_width : 450.0f;

   ImGui::SetNextWindowPos(ImVec2(browse_position.x - style.WindowPadding.x,
                                  browse_position.y + ImGui::GetFrameHeightWithSpacing()));
   preset_browse_popup(popup_width);
   preset_create_popup();

   bool status_is_fresh = ImGui::GetTime() - g_config_status_time < 4.0;
   bool shows_error = status_is_fresh && !g_config_status_ok && g_config_status[0] != '\0';

   if (shows_error) {
      ImGui::PushTextWrapPos(0.0f);
      ImGui::TextColored(ps_theme_palette().danger, "%s", g_config_status);
      ImGui::PopTextWrapPos();
   }
}
