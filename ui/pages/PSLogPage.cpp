// Translated from ReShade source/runtime_gui.cpp (draw_gui_log). PrismShade
// keeps two logs, the session log and the global log, so a combo picks which one to read. Each
// line of the session log starts with its channel, and the search box narrows it to one.
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
// See third_party/reshade/LICENSE.md.

#include "PSLogPage.h"

#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#include "PSDiagnostics.h"
#include "PSFinder.h"
#include "PSOverlayTheme.h"
#include "PSReShadeWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"

#define PS_LOG_MAX_FILES 2
#define PS_LOG_PATH_MAX 1024
#define PS_LOG_TAIL_BYTES 65536
#define PS_LOG_MAX_LINES 4096

static char g_log_files[PS_LOG_MAX_FILES][PS_LOG_PATH_MAX];
static int g_log_file_count = 0;
static int g_log_file_selected = -1;
static double g_log_files_scanned_at = -100.0;

static char g_log_text[PS_LOG_TAIL_BYTES + 1];
static int g_log_line_starts[PS_LOG_MAX_LINES];
static int g_log_line_count = 0;
static int g_log_visible_lines[PS_LOG_MAX_LINES];
static int g_log_visible_count = 0;

static char g_log_filter[64] = "";
static long long g_log_last_size = -1;
static int g_log_loaded_file = -1;
static bool g_log_scroll_to_bottom = false;

static const char *const kSessionLabel = "Session log";
static const char *const kGlobalLabel = "Global log";

static bool log_is_global(int index) {
   return index >= 0 && strcmp(g_log_files[index], ps_diag_global_log_path()) == 0;
}

static const char *log_file_label(int index) {
   return log_is_global(index) ? kGlobalLabel : kSessionLabel;
}

static bool log_file_exists(const char *path) {
   struct stat info;

   return path != NULL && stat(path, &info) == 0;
}

// This game's session log first, then the global log once it exists.
static void log_scan_files(void) {
   char previous[PS_LOG_PATH_MAX] = "";

   if (g_log_file_selected >= 0) {
      snprintf(previous, sizeof(previous), "%s", g_log_files[g_log_file_selected]);
   }

   g_log_file_count = 0;
   g_log_file_selected = -1;

   const char *session = ps_diag_session_log_path();
   const char *global = ps_diag_global_log_path();

   if (log_file_exists(session)) {
      snprintf(g_log_files[g_log_file_count], PS_LOG_PATH_MAX, "%s", session);
      g_log_file_count += 1;
   }

   if (log_file_exists(global)) {
      snprintf(g_log_files[g_log_file_count], PS_LOG_PATH_MAX, "%s", global);
      g_log_file_count += 1;
   }

   for (int index = 0; index < g_log_file_count; index += 1) {
      if (strcmp(g_log_files[index], previous) == 0) {
         g_log_file_selected = index;
      }
   }

   if (g_log_file_selected < 0 && g_log_file_count > 0) {
      g_log_file_selected = 0;
   }
}

static long long log_file_size(int index) {
   struct stat info;

   if (index < 0 || stat(g_log_files[index], &info) != 0) {
      return -1;
   }

   return (long long)info.st_size;
}

// Reads the last PS_LOG_TAIL_BYTES of the file and splits it into lines in
// place. A partial first line from the cut is dropped.
static void log_read_tail(int index, long long size) {
   g_log_text[0] = '\0';
   g_log_line_count = 0;

   FILE *file = fopen(g_log_files[index], "r");

   if (file == NULL) {
      return;
   }

   long long offset = size > PS_LOG_TAIL_BYTES ? size - PS_LOG_TAIL_BYTES : 0;

   fseeko(file, (off_t)offset, SEEK_SET);

   size_t length = fread(g_log_text, 1, PS_LOG_TAIL_BYTES, file);

   fclose(file);

   g_log_text[length] = '\0';

   int cursor = 0;
   bool starts_mid_line = offset > 0;

   if (starts_mid_line) {
      char *first_break = strchr(g_log_text, '\n');
      cursor = first_break != NULL ? (int)(first_break - g_log_text) + 1 : (int)length;
   }

   while (cursor < (int)length && g_log_line_count < PS_LOG_MAX_LINES) {
      g_log_line_starts[g_log_line_count] = cursor;
      g_log_line_count += 1;

      char *line_break = strchr(g_log_text + cursor, '\n');

      if (line_break == NULL) {
         break;
      }

      *line_break = '\0';
      cursor = (int)(line_break - g_log_text) + 1;
   }
}

static void log_apply_filter(void) {
   g_log_visible_count = 0;

   bool has_filter = g_log_filter[0] != '\0';

   for (int line = 0; line < g_log_line_count; line += 1) {
      const char *text = g_log_text + g_log_line_starts[line];
      bool matches = !has_filter || strcasestr(text, g_log_filter) != NULL;

      if (matches) {
         g_log_visible_lines[g_log_visible_count] = line;
         g_log_visible_count += 1;
      }
   }
}

static const ImVec4 *log_line_color(const char *text) {
   const PSOverlayPalette &palette = ps_theme_palette();

   bool is_error = strcasestr(text, "error") != NULL || strcasestr(text, "fail") != NULL;

   if (is_error) {
      return &palette.danger;
   }

   bool is_warning = strcasestr(text, "warn") != NULL;

   if (is_warning) {
      return &palette.warning;
   }

   return NULL;
}

static void log_draw_lines(void) {
   ImGuiListClipper clipper;
   clipper.Begin(g_log_visible_count);

   while (clipper.Step()) {
      for (int row = clipper.DisplayStart; row < clipper.DisplayEnd; row += 1) {
         const char *text = g_log_text + g_log_line_starts[g_log_visible_lines[row]];
         const ImVec4 *color = log_line_color(text);

         if (color != NULL) {
            ImGui::PushStyleColor(ImGuiCol_Text, *color);
         }

         ImGui::TextUnformatted(text);

         if (color != NULL) {
            ImGui::PopStyleColor();
         }
      }
   }

   if (g_log_scroll_to_bottom) {
      g_log_scroll_to_bottom = false;
      ImGui::SetScrollHereY(1.0f);
   }
}

void ps_log_page_draw(void) {
   ImGuiStyle &style = ImGui::GetStyle();

   double now = ImGui::GetTime();
   bool rescan_due = now - g_log_files_scanned_at >= 1.0;

   if (rescan_due) {
      g_log_files_scanned_at = now;
      log_scan_files();
   }

   float file_width = 9.0f * ImGui::GetFontSize();
   float clear_width = 8.0f * ImGui::GetFontSize();
   float folder_width = ImGui::GetFrameHeight();
   float search_width = -(file_width + folder_width + clear_width + 3.0f * style.ItemSpacing.x);

   bool filter_changed = rs_search_input_box(g_log_filter, (int)sizeof(g_log_filter), search_width);

   ImGui::SameLine();
   ImGui::SetNextItemWidth(file_width);

   const char *preview = g_log_file_selected >= 0 ? log_file_label(g_log_file_selected) : "(no log files)";

   if (ImGui::BeginCombo("##log_file", preview)) {
      for (int index = 0; index < g_log_file_count; index += 1) {
         bool selected = index == g_log_file_selected;

         if (ImGui::Selectable(log_file_label(index), selected)) {
            g_log_file_selected = index;
         }
      }

      ImGui::EndCombo();
   }

   ImGui::SameLine();

   if (rs_folder_button("##log_folder", folder_width)) {
      if (g_log_file_selected >= 0) {
         ps_finder_reveal_file(g_log_files[g_log_file_selected]);
      } else {
         ps_finder_open_directory(ps_finder_log_directory());
      }
   }

   ImGui::SetItemTooltip("Show the log file in Finder.");
   ImGui::SameLine();

   // The global log is the history of every session, so it is cleared from Finder, not here.
   ImGui::BeginDisabled(g_log_file_selected < 0 || log_is_global(g_log_file_selected));

   if (ps_md_button("Clear Log", ImVec2(clear_width, 0.0f))) {
      FILE *file = fopen(g_log_files[g_log_file_selected], "w");

      if (file != NULL) {
         fclose(file);
      }
   }

   ImGui::EndDisabled();
   ImGui::Spacing();

   long long size = log_file_size(g_log_file_selected);
   bool file_changed = g_log_loaded_file != g_log_file_selected;
   bool size_changed = size != g_log_last_size;

   // Reloads wait while a control is in use, as ReShade's do, so a refresh
   // never lands in the middle of an interaction.
   bool interface_idle = !ImGui::IsAnyItemActive();
   bool wants_reload = filter_changed || file_changed || (size_changed && interface_idle);

   if (wants_reload && g_log_file_selected >= 0) {
      log_read_tail(g_log_file_selected, size);
      log_apply_filter();

      g_log_loaded_file = g_log_file_selected;
      g_log_last_size = size;
      g_log_scroll_to_bottom = true;
   }

   ImGuiWindowFlags flags = ImGuiWindowFlags_HorizontalScrollbar;

   if (ImGui::BeginChild("##log", ImVec2(0.0f, 0.0f), ImGuiChildFlags_Borders, flags)) {
      log_draw_lines();
   }

   ImGui::EndChild();
}
