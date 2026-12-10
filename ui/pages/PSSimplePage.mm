#include "PSSimplePage.h"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <cfloat>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <string>
#include <vector>

#include "PSDiagnostics.h"
#include "PSFXRuntime.h"
#include "PSFrameGenStatus.h"
#include "PSHomePage.h"
#include "PSOverlayIcons.h"
#include "PSOverlayShell.h"
#include "PSOverlayTheme.h"
#include "PSOverlayWalkthrough.h"
#include "PSReShadeWidgets.h"
#include "PSRecordingControls.h"
#include "PSSimpleEffectList.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"

namespace fs = std::filesystem;

namespace {

// What common effects do, in plain words, for the simple view. The technique's own label follows
// in brackets, so it still matches presets, guides and the advanced view.
struct PlainName {
   const char *technique;
   const char *plain;
};

constexpr PlainName kPlainNames[] = {
   {"SSR", "Reflections"},
   {"MXAO", "Ambient shadows"},
   {"AmbientLight", "Glow"},
   {"Bloom", "Glow"},
   {"BloomingHDR", "Glow"},
   {"Blooming_HDR", "Glow"},
   {"MagicBloom", "Glow"},
   {"Clarity", "Detail"},
   {"Clarity2", "Detail"},
   {"ContrastSharpen", "Sharpening"},
   {"CAS", "Sharpening"},
   {"LumaSharpen", "Sharpening"},
   {"AdaptiveSharpen", "Sharpening"},
   {"HDR_Saturation", "Color saturation"},
   {"Vibrance", "Color saturation"},
   {"Lightroom", "Color grading"},
   {"qUINT_lightroom", "Color grading"},
   {"LUT", "Color grading"},
   {"Tonemap", "Brightness and contrast"},
   {"Curves", "Contrast"},
   {"RimLight", "Edge light"},
   {"DOF", "Background blur"},
   {"CinematicDOF", "Background blur"},
   {"ADOF", "Background blur"},
   {"Deband", "Smooth gradients"},
   {"SMAA", "Smooth edges"},
   {"FXAA", "Smooth edges"},
   {"Vignette", "Dark corners"},
   {"FilmGrain", "Film grain"},
   {"AdaptiveTint", "Color tint"},
   {"MartyMcFlyGI", "Global illumination"},
   {"RTGI", "Global illumination"},
};

std::string simple_label(const PSFXTechniqueView &technique) {
   for (const PlainName &entry : kPlainNames) {
      if (technique.name == entry.technique) {
         return std::string(entry.plain) + " (" + technique.label + ")";
      }
   }

   return technique.label;
}

constexpr float kAddListRows = 14.0f;
constexpr float kSettingsWidgetShare = 0.55f;

struct SimpleState {
   PSSimpleEffectList list;
   std::vector<fs::path> preset_files;
   char add_filter[64] = "";
   char search[64] = "";
   size_t logged_count = SIZE_MAX;
   size_t effect_to_open = SIZE_MAX;
   double not_started_since = -1.0;
};

SimpleState &simple() {
   static SimpleState *state = new SimpleState();

   return *state;
}

bool effect_is_compiled(PSFXEffectStatus status) {
   return status != PSFXEffectStatus::discovered && status != PSFXEffectStatus::failed;
}

bool effect_is_loading(PSFXEffectStatus status) {
   return status == PSFXEffectStatus::compiling || status == PSFXEffectStatus::building;
}

bool technique_is_listable(const PSFXTechniqueView &technique) {
   return !technique.hidden && !technique.forced;
}

// The listed count is logged whenever it changes, so a headless run can tell
// the list filled rather than only that the page drew.
void log_listed_count(size_t count) {
   SimpleState &state = simple();

   if (state.logged_count == count) {
      return;
   }

   state.logged_count = count;

   char line[96];
   snprintf(line, sizeof(line), "simple home drawn listed=%zu", count);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

void preset_picker(void) {
   SimpleState &state = simple();
   fs::path current = ps_fx_preset_path();
   std::string name = current.empty() ? std::string("(no preset)") : current.stem().u8string();

   if (!ImGui::BeginCombo("##preset", name.c_str(), ImGuiComboFlags_HeightLarge)) {
      ImGui::SetItemTooltip("The preset: which effects are on and their values.");
      return;
   }

   if (ImGui::IsWindowAppearing()) {
      state.preset_files = ps_fx_preset_files();
   }

   if (state.preset_files.empty()) {
      ImGui::TextDisabled("No presets in %s", current.parent_path().u8string().c_str());
   }

   for (const fs::path &file : state.preset_files) {
      bool is_current = file == current;

      if (ImGui::Selectable(file.stem().u8string().c_str(), is_current)) {
         ps_fx_load_preset(file);
      }
   }

   ImGui::EndCombo();
}

void preset_row(void) {
   ImGuiStyle &style = ImGui::GetStyle();
   float button = ImGui::GetFrameHeight();
   ImVec2 row_start = ps_walkthrough_mark_start();

   if (ps_md_arrow_button("##previous_preset", ImGuiDir_Left, ImVec2(button, button))) {
      ps_home_page_step_preset(-1);
   }

   ImGui::SetItemTooltip("Previous preset");
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   if (ps_md_arrow_button("##next_preset", ImGuiDir_Right, ImVec2(button, button))) {
      ps_home_page_step_preset(1);
   }

   ImGui::SetItemTooltip("Next preset");
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   ImGui::SetNextItemWidth(-(button + style.ItemInnerSpacing.x));
   preset_picker();
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   if (ps_md_button(PS_ICON_REFRESH "##reload", ImVec2(button, button))) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         ps_fx_reload();
      });
   }

   ImGui::SetItemTooltip("Load the preset and every effect again, including effects added since Roblox opened.");
   ps_walkthrough_mark("preset", row_start);
}

struct SwitchTile {
   const char *id;
   const char *label;
   const char *tooltip;
   bool value;
   void (*apply)(bool);
};

constexpr int kSwitchColumns = 2;

int switch_rows(size_t count) {
   return static_cast<int>((count + kSwitchColumns - 1) / kSwitchColumns);
}

std::vector<SwitchTile> switch_tiles(void) {
   return {
      {"##effects_on", "Effects on", "Turn every effect on or off.", ps_fx_effects_enabled(), ps_fx_set_effects_enabled},
      {"##effects_over_ui", "Effects over UI",
       "Off (default): effects run on the 3D scene only, beneath Roblox's UI, so menus,\n"
       "text and the HUD stay untouched.\n"
       "\n"
       "On: effects run on the finished frame, UI included, the way ReShade does on Windows.\n"
       "Colours then match Windows presets more closely, and smooth gradients such as the\n"
       "sky can show more banding.",
       ps_fx_after_ui(), ps_fx_set_after_ui},
      {"##performance_mode", "Performance mode",
       "Reload all effects into a more optimal representation that can give a performance boost,\n"
       "but disables variable tweaking.",
       ps_fx_performance_mode(), ps_fx_set_performance_mode},
      {"##frame_generation", "Frame generation",
       "Shows frames made between Roblox's, so motion looks smoother on a display faster than\n"
       "the game, such as 40 frames a second on a 120 Hz display.\n"
       "Not recommended below 20 or above 60 frames a second.\n"
       "\n"
       "It runs only while the game is slower than the display, follows how the picture moved,\n"
       "and every frame reaches the screen a little later. It costs GPU time and pauses while\n"
       "this menu is open.",
       ps_fx_frame_generation(), ps_fx_set_frame_generation},
      {"##steady_effects", "Steady effects",
       "Smooths the grain and shimmer of ambient occlusion, reflection and illumination effects,\n"
       "such as MXAO and SSR, without changing the effects or the preset.\n"
       "\n"
       "What those effects add is averaged with its neighbours on the same surface and, with the\n"
       "game's camera, with the frames before. Fine detail in reflections softens a little, and\n"
       "it costs some GPU time. Smoothing over time starts when Roblox next opens, the first time.",
       ps_fx_steady_effects(), ps_fx_set_steady_effects},
   };
}

struct StatusLine {
   const char *label;
   std::string text;
};

// The switches' state lines, for the switches that have something to say.
std::vector<StatusLine> switch_status_lines(void) {
   std::vector<StatusLine> lines;
   std::string frame_generation = ps_frame_gen_present_status();
   std::string steady_effects = ps_fx_steady_status();

   if (!frame_generation.empty()) {
      lines.push_back({"Frame generation", frame_generation});
   }

   if (!steady_effects.empty()) {
      lines.push_back({"Steady effects", steady_effects});
   }

   return lines;
}

float switches_height(void) {
   ImGuiStyle &style = ImGui::GetStyle();
   int rows = switch_rows(switch_tiles().size());
   float tiles = ps_shell_switch_tile_height() * static_cast<float>(rows) + style.ItemSpacing.y * static_cast<float>(rows - 1);
   float status = (ImGui::GetTextLineHeight() + style.ItemSpacing.y) * static_cast<float>(switch_status_lines().size());
   float padding = ps_shell_card_padding_y() * 2.0f;

   return tiles + status + padding + 2.0f;
}

// Two tiles to a row; a last tile on its own sits in the middle, the same width as the others.
void switches_card(void) {
   if (ps_shell_card_begin("##switches", ImVec2(-FLT_MIN, switches_height()))) {
      ps_walkthrough_mark_window("switches");

      ImGuiStyle &style = ImGui::GetStyle();
      std::vector<SwitchTile> tiles = switch_tiles();
      float row_width = ImGui::GetContentRegionAvail().x;
      float tile_width = (row_width - style.ItemSpacing.x * (kSwitchColumns - 1)) / kSwitchColumns;
      float row_left = ImGui::GetCursorPosX();

      for (size_t index = 0; index < tiles.size(); index += 1) {
         SwitchTile &tile = tiles[index];
         size_t column = index % kSwitchColumns;
         bool is_alone_in_row = column == 0 && index + 1 == tiles.size();

         if (column > 0) {
            ImGui::SameLine(0.0f, style.ItemSpacing.x);
         } else if (is_alone_in_row) {
            ImGui::SetCursorPosX(row_left + (row_width - tile_width) * 0.5f);
         }

         if (ps_shell_switch_tile(tile.id, tile.label, &tile.value, tile_width)) {
            tile.apply(tile.value);
         }

         ImGui::SetItemTooltip("%s", tile.tooltip);
      }

      ImGui::PushStyleColor(ImGuiCol_Text, ImGui::GetStyleColorVec4(ImGuiCol_TextDisabled));

      for (const StatusLine &line : switch_status_lines()) {
         std::string text = std::string(line.label) + ": " + line.text;

         ps_md_text_fit(text.c_str(), text.c_str() + text.size());
      }

      ImGui::PopStyleColor();
   }

   ps_shell_card_end();
}

void status_lines(const PSFXRuntimeSummary &summary, const std::string &cost_line) {
   const PSOverlayPalette &palette = ps_theme_palette();

   ps_recording_home_notice();

   if (!summary.started) {
      return;
   }

   if (summary.compiling_count > 0 && summary.effect_count > 0) {
      float done = static_cast<float>(summary.effect_count - std::min(summary.compiling_count, summary.effect_count));
      char overlay[96];
      snprintf(overlay, sizeof(overlay), "Loading effects: %zu remaining", summary.compiling_count);

      ImVec4 accent = palette.accent;
      accent.w = 0.55f;

      ImGui::PushStyleColor(ImGuiCol_PlotHistogram, accent);
      ps_md_progress_bar(done / static_cast<float>(summary.effect_count), overlay);
      ImGui::PopStyleColor();
   }

   ImGui::PushTextWrapPos();

   if (!summary.fault_notice.empty()) {
      ImGui::PushStyleColor(ImGuiCol_Text, palette.danger);
      ImGui::TextUnformatted(summary.fault_notice.c_str());
      ImGui::PopStyleColor();
   }

   if (!summary.save_notice.empty()) {
      ImGui::PushStyleColor(ImGuiCol_Text, palette.danger);
      ImGui::TextUnformatted(summary.save_notice.c_str());
      ImGui::PopStyleColor();
   }

   if (!summary.blocked_notice.empty()) {
      ImGui::PushStyleColor(ImGuiCol_Text, palette.warning);
      ImGui::TextUnformatted(summary.blocked_notice.c_str());
      ImGui::PopStyleColor();
   }

   std::string preset_notice = ps_simple_preset_notice(summary.preset_missing_files, summary.preset_failed_files);

   if (!preset_notice.empty()) {
      ImGui::PushStyleColor(ImGuiCol_Text, palette.warning);
      ImGui::TextUnformatted(preset_notice.c_str());
      ImGui::PopStyleColor();
   }

   bool not_rendering = summary.effects_enabled && !summary.bypass_reason.empty() && summary.enabled_count > 0;

   if (not_rendering) {
      ImGui::TextDisabled("Not showing effects: %s", summary.bypass_reason.c_str());
   } else if (!cost_line.empty()) {
      ImGui::TextDisabled("%s", cost_line.c_str());
   }

   ImGui::PopTextWrapPos();
}

void effect_settings(const PSFXEffectView &effect, const PSFXTechniqueView &technique,
                     std::vector<size_t> &effects_with_settings_drawn) {
   bool drawn_above = std::find(effects_with_settings_drawn.begin(), effects_with_settings_drawn.end(),
                                effect.index) != effects_with_settings_drawn.end();

   ImGui::PushTextWrapPos();

   if (ps_fx_performance_mode()) {
      ImGui::TextDisabled("Performance mode is on, so these values are fixed. Turn it off below to change them.");
   } else if (drawn_above) {
      ImGui::TextDisabled("Its settings are above, with the rest of %s.", technique.effect_name.c_str());
   } else {
      effects_with_settings_drawn.push_back(effect.index);
      ImGui::PopTextWrapPos();
      ps_home_page_draw_effect_settings(effect);
      return;
   }

   ImGui::PopTextWrapPos();
}

void effect_row(const PSFXTechniqueView &technique, const PSFXEffectView &effect,
                std::vector<size_t> &effects_with_settings_drawn, bool first_row) {
   const PSOverlayPalette &palette = ps_theme_palette();
   bool failed = technique.status == PSFXEffectStatus::failed;
   bool has_settings = effect_is_compiled(effect.status) && effect.uniform_count > 0;
   ImVec2 row_start = ImGui::GetCursorScreenPos();

   ImGui::PushID(static_cast<int>(technique.index));

   bool enabled = technique.enabled;

   if (ps_md_checkbox("##on", &enabled)) {
      ps_fx_set_technique_enabled(technique.index, enabled);
   }

   ImGui::SetItemTooltip(enabled ? "Turn this effect off." : "Turn this effect on.");
   ImGui::SameLine(0.0f, ImGui::GetStyle().ItemInnerSpacing.x);

   ImGuiTreeNodeFlags flags = ImGuiTreeNodeFlags_NoTreePushOnOpen | ImGuiTreeNodeFlags_SpanAvailWidth;

   if (!has_settings) {
      flags |= ImGuiTreeNodeFlags_Leaf;
   }

   ImVec4 label_color = failed ? palette.danger : ImGui::GetStyleColorVec4(enabled ? ImGuiCol_Text : ImGuiCol_TextDisabled);
   SimpleState &state = simple();

   if (has_settings && state.effect_to_open == effect.index) {
      ImGui::SetNextItemOpen(true);
      state.effect_to_open = SIZE_MAX;
   }

   ImGui::PushStyleColor(ImGuiCol_Text, label_color);
   std::string row_label = simple_label(technique);
   bool open = ImGui::TreeNodeEx("##settings", flags, "%s", row_label.c_str());
   ImGui::PopStyleColor();

   ImVec2 row_end = ImGui::GetItemRectMax();
   std::string cost = enabled && !failed ? ps_simple_cost_text(technique.gpu_ms) : std::string();

   if (!cost.empty()) {
      // At the end of the row the tree node spans, so the label keeps its place.
      ImVec2 row_min = ImGui::GetItemRectMin();
      ImVec2 cost_size = ImGui::CalcTextSize(cost.c_str());
      ImVec2 cost_at(row_end.x - cost_size.x - ImGui::GetStyle().FramePadding.x,
                     row_min.y + (row_end.y - row_min.y - cost_size.y) * 0.5f);
      float label_end = row_min.x + ImGui::GetTreeNodeToLabelSpacing() + ImGui::CalcTextSize(row_label.c_str()).x;
      bool fits_beside_label = cost_at.x >= label_end + ImGui::GetStyle().ItemSpacing.x;

      if (fits_beside_label) {
         ImGui::GetWindowDrawList()->AddText(cost_at, ImGui::GetColorU32(ImGuiCol_TextDisabled), cost.c_str());
      }
   }

   if (ImGui::BeginItemTooltip()) {
      if (!technique.tooltip.empty()) {
         ImGui::TextUnformatted(technique.tooltip.c_str(), technique.tooltip.c_str() + technique.tooltip.size());
         ImGui::Spacing();
      }

      ImGui::TextDisabled("%s", technique.effect_name.c_str());

      if (!cost.empty()) {
         ImGui::TextDisabled("%s of GPU time a frame", cost.c_str());
      }

      ImGui::EndTooltip();
   }

   if (failed) {
      ImGui::SameLine();
      ImGui::TextColored(palette.danger, "failed to load");
   } else if (enabled && effect_is_loading(technique.status)) {
      ImGui::SameLine();
      ImGui::TextDisabled("(loading)");
   }

   if (open && has_settings) {
      // Widths follow the indented space, so labels and reset buttons fit.
      ImGui::Indent();
      ImGui::PushItemWidth(ImGui::GetContentRegionAvail().x * kSettingsWidgetShare);
      effect_settings(effect, technique, effects_with_settings_drawn);
      ImGui::PopItemWidth();
      ImGui::Unindent();
      ImGui::Spacing();
   }

   if (first_row) {
      // The row and, once it is opened, its settings, but no lower than the card that scrolls them.
      float card_bottom = ImGui::GetWindowPos().y + ImGui::GetWindowHeight();
      float row_bottom = open && has_settings ? ImGui::GetCursorScreenPos().y : row_end.y;

      ps_walkthrough_mark_rect("first_effect", row_start, ImVec2(row_end.x, std::min(row_bottom, card_bottom)));
   }

   ImGui::PopID();
}

// The reason the list is empty, so a first run on a slow Mac or a Shaders
// folder the runtime did not find never shows a blank page.
void empty_notice(const PSFXRuntimeSummary &summary, size_t listed_count) {
   SimpleState &state = simple();
   double now = ImGui::GetTime();

   if (summary.started) {
      state.not_started_since = -1.0;
   } else if (state.not_started_since < 0.0) {
      state.not_started_since = now;
   }

   PSSimpleEmptyState empty;
   empty.started = summary.started;
   empty.seconds_not_started = summary.started ? 0.0 : now - state.not_started_since;
   empty.effect_count = summary.effect_count;
   empty.compiling_count = summary.compiling_count;
   empty.failed_count = summary.failed_count;
   empty.listed_count = listed_count;

   std::string notice = ps_simple_empty_notice(empty);

   if (notice.empty()) {
      return;
   }

   ImGui::PushTextWrapPos();
   ImGui::TextDisabled("%s", notice.c_str());

   if (summary.started && summary.effect_count == 0) {
      ImGui::TextDisabled("%s", ps_fx_shaders_directory().u8string().c_str());
   }

   ImGui::PopTextWrapPos();
}

bool matches_search(const PSFXTechniqueView &technique) {
   const char *search = simple().search;

   return strcasestr(technique.label.c_str(), search) != nullptr
      || strcasestr(technique.effect_name.c_str(), search) != nullptr;
}

void effect_list(const std::vector<PSFXTechniqueView> &techniques, const std::vector<PSFXEffectView> &effects,
                 const std::vector<size_t> &listed, const PSFXRuntimeSummary &summary) {
   if (listed.empty()) {
      empty_notice(summary, 0);

      return;
   }

   std::vector<size_t> effects_with_settings_drawn;
   bool searching = simple().search[0] != '\0';
   size_t shown = 0;

   for (size_t id : listed) {
      auto found = std::find_if(techniques.begin(), techniques.end(),
                                [id](const PSFXTechniqueView &technique) { return technique.index == id; });

      if (found == techniques.end() || found->effect >= effects.size()) {
         continue;
      }

      if (searching && !matches_search(*found)) {
         continue;
      }

      effect_row(*found, effects[found->effect], effects_with_settings_drawn, shown == 0);
      shown += 1;
   }

   if (searching && shown == 0) {
      ImGui::TextDisabled("No effect in this preset matches the search.");
   }
}

bool matches_add_filter(const PSFXTechniqueView &technique) {
   const char *filter = simple().add_filter;

   return filter[0] == '\0' || strcasestr(technique.label.c_str(), filter) != nullptr
      || strcasestr(technique.effect_name.c_str(), filter) != nullptr;
}

// Effects SkipLoadingDisabledEffects left unloaded have no techniques to list
// until they load, as with ReShade's "Force load all effects".
void load_skipped_effects_button(const std::vector<PSFXEffectView> &effects, const PSFXRuntimeSummary &summary) {
   size_t skipped = 0;

   for (const PSFXEffectView &effect : effects) {
      skipped += effect.status == PSFXEffectStatus::discovered ? 1 : 0;
   }

   bool can_load = skipped > 0 && summary.frame_width > 0 && summary.compiling_count == 0;

   if (!can_load) {
      return;
   }

   char label[96];
   snprintf(label, sizeof(label), "Load %zu more effects###load_skipped", skipped);

   if (ps_md_button(label, ImVec2(-FLT_MIN, 0.0f))) {
      for (const PSFXEffectView &effect : effects) {
         if (effect.status == PSFXEffectStatus::discovered) {
            ps_fx_request_effect(effect.index);
         }
      }
   }
}

void add_effect_popup(const std::vector<PSFXTechniqueView> &techniques, const std::vector<PSFXEffectView> &effects,
                      const std::vector<size_t> &listed, const PSFXRuntimeSummary &summary) {
   SimpleState &state = simple();

   if (!ImGui::BeginPopup("##add_effect")) {
      return;
   }

   if (ImGui::IsWindowAppearing()) {
      state.add_filter[0] = '\0';
      ImGui::SetKeyboardFocusHere();
   }

   rs_search_input_box(state.add_filter, static_cast<int>(sizeof(state.add_filter)), 0.0f);

   std::vector<size_t> candidates;

   for (size_t position = 0; position < techniques.size(); position++) {
      const PSFXTechniqueView &technique = techniques[position];
      bool is_listed = std::find(listed.begin(), listed.end(), technique.index) != listed.end();

      if (technique_is_listable(technique) && !is_listed && matches_add_filter(technique)) {
         candidates.push_back(position);
      }
   }

   float list_height = ImGui::GetTextLineHeightWithSpacing() * kAddListRows;

   if (ImGui::BeginChild("##candidates", ImVec2(0.0f, list_height), ImGuiChildFlags_Borders)) {
      bool library_still_loading = candidates.empty() && summary.compiling_count > 0 && state.add_filter[0] == '\0';

      if (library_still_loading) {
         ImGui::TextDisabled("Effects are still loading.");
      } else if (candidates.empty()) {
         ImGui::TextDisabled("No other effects match.");
      }

      ImGuiListClipper clipper;
      clipper.Begin(static_cast<int>(candidates.size()));

      while (clipper.Step()) {
         for (int row = clipper.DisplayStart; row < clipper.DisplayEnd; row++) {
            const PSFXTechniqueView &technique = techniques[candidates[static_cast<size_t>(row)]];

            ImGui::PushID(static_cast<int>(technique.index));

            bool is_blocked = !technique.blocked.empty();
            ImGuiSelectableFlags flags = is_blocked ? ImGuiSelectableFlags_Disabled : ImGuiSelectableFlags_None;

            if (ImGui::Selectable(simple_label(technique).c_str(), false, flags)) {
               ps_fx_set_technique_enabled(technique.index, true);
               ImGui::CloseCurrentPopup();
            }

            if (is_blocked) {
               ImGui::SetItemTooltip("%s", technique.blocked.c_str());
            }

            ImGui::SameLine();
            ImGui::TextDisabled("%s%s", technique.effect_name.c_str(), is_blocked ? " (blocked)" : "");
            ImGui::PopID();
         }
      }
   }

   ImGui::EndChild();

   load_skipped_effects_button(effects, summary);

   ImGui::EndPopup();
}

// The search box over the preset's effects and the button that adds another one. The list
// opens below the row, as wide as it.
void search_row(const std::vector<PSFXTechniqueView> &techniques, const std::vector<PSFXEffectView> &effects,
                const std::vector<size_t> &listed, const PSFXRuntimeSummary &summary) {
   ImGuiStyle &style = ImGui::GetStyle();
   ImVec2 row_position = ImGui::GetCursorScreenPos();
   float row_width = ImGui::GetContentRegionAvail().x;
   float add_width = ImGui::CalcTextSize(PS_ICON_PLUS " Add effect").x + style.FramePadding.x * 2.0f;
   ImVec2 row_start = ps_walkthrough_mark_start();

   rs_search_input_box(simple().search, static_cast<int>(sizeof(simple().search)),
                       row_width - add_width - style.ItemSpacing.x);
   ImGui::SameLine();

   ImGui::BeginDisabled(!summary.started);

   if (ps_md_button(PS_ICON_PLUS " Add effect", ImVec2(add_width, 0.0f))) {
      ImGui::OpenPopup("##add_effect");
   }

   ImGui::EndDisabled();
   ImGui::SetItemTooltip("Turn on an effect this preset does not use.");
   ps_walkthrough_mark("search", row_start);

   float row_height = ImGui::GetFrameHeight();

   ImGui::SetNextWindowPos(ImVec2(row_position.x, row_position.y + row_height + style.ItemSpacing.y),
                           ImGuiCond_Appearing, ImVec2(0.0f, 0.0f));
   ImGui::SetNextWindowSize(ImVec2(row_width, 0.0f));
   add_effect_popup(techniques, effects, listed, summary);
}

// The listed effects' GPU time a frame and the costliest of them, for the status line.
std::string cost_line(const std::vector<PSFXTechniqueView> &techniques, const std::vector<size_t> &listed) {
   double total_ms = 0.0;
   double costliest_ms = 0.0;
   std::string costliest;

   for (const PSFXTechniqueView &technique : techniques) {
      bool is_listed = std::find(listed.begin(), listed.end(), technique.index) != listed.end();
      bool counts = is_listed && technique.enabled && technique.gpu_ms > 0.0;

      if (!counts) {
         continue;
      }

      total_ms += technique.gpu_ms;

      if (technique.gpu_ms > costliest_ms) {
         costliest_ms = technique.gpu_ms;
         costliest = technique.label;
      }
   }

   return ps_simple_total_cost_text(total_ms, costliest, costliest_ms);
}

}  // namespace

void ps_simple_page_open_effect(int index) {
   if (index >= 0) {
      simple().effect_to_open = static_cast<size_t>(index);
   }
}

void ps_simple_page_draw(void) {
   SimpleState &state = simple();
   PSFXRuntimeSummary summary = ps_fx_summary();
   std::vector<PSFXEffectView> effects = ps_fx_effects();
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();

   std::vector<PSSimpleTechnique> list_input;
   list_input.reserve(techniques.size());

   for (const PSFXTechniqueView &technique : techniques) {
      PSSimpleTechnique item;
      item.id = technique.index;
      item.enabled = technique.enabled;
      item.listable = technique_is_listable(technique);
      list_input.push_back(item);
   }

   std::vector<size_t> listed = state.list.update(ps_fx_preset_path().u8string(), list_input);
   log_listed_count(listed.size());

   // Techniques are timed only while someone looks, as on the Statistics page.
   ps_fx_request_technique_times();

   preset_row();
   status_lines(summary, cost_line(techniques, listed));

   ImGui::Spacing();
   search_row(techniques, effects, listed, summary);
   ImGui::Spacing();

   float bottom_height = switches_height() + ImGui::GetStyle().ItemSpacing.y;

   if (ps_shell_card_begin("##effects", ImVec2(-FLT_MIN, -bottom_height))) {
      ps_walkthrough_mark_window("effects");
      effect_list(techniques, effects, listed, summary);
   }

   ps_shell_card_end();
   switches_card();
}
