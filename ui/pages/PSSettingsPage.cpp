// Translated from ReShade source/runtime_gui.cpp (draw_gui_settings) and
// source/imgui_widgets.cpp (key_input_box). Only the settings PrismShade
// actually has are shown.
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
// See third_party/reshade/LICENSE.md.

#include "PSSettingsPage.h"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <vector>

#include "PSConfig.h"
#include "PSFXRuntime.h"
#include "PSFinder.h"
#include "PSFrameGenStatus.h"
#include "PSInput.h"
#include "PSLut.h"
#include "PSOverlayBackground.h"
#include "PSOverlayFonts.h"
#include "PSOverlayIcons.h"
#include "PSOverlayPrefs.h"
#include "PSOverlayTheme.h"
#include "PSOverlayThemeFiles.h"
#include "PSOverlayWalkthrough.h"
#include "PSPresetsPage.h"
#include "PSReShadeWidgets.h"
#include "PSRecorder.h"
#include "PSRecordingOptions.h"
#include "PSShortcuts.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"

static bool g_presets_open_request = false;
static bool g_depth_open_request = false;
static bool g_key_capture_requested = false;
static float g_font_slider_width = 0.0f;
static bool g_font_slider_was_active = false;

void ps_settings_page_open_presets(void) {
   g_presets_open_request = true;
}

void ps_settings_page_open_depth(void) {
   g_depth_open_request = true;
}

bool ps_settings_page_take_key_capture(void) {
   bool requested = g_key_capture_requested;
   g_key_capture_requested = false;

   return requested;
}

// ReShade opens its base folder from the top of Settings. The row below adds
// the folders PrismShade keeps inside it, plus the diagnostic logs.
static void folder_buttons(void) {
   ImGuiStyle &style = ImGui::GetStyle();
   float full_width = ImGui::GetContentRegionAvail().x;

   if (ps_md_button(PS_ICON_FOLDER " Open base folder in Finder", ImVec2(full_width, 0.0f))) {
      ps_finder_open_directory(ps_finder_base_directory());
   }

   ImGui::SetItemTooltip("%s", ps_finder_base_directory());

   float quarter_width = (full_width - style.ItemSpacing.x * 3.0f) / 4.0f;

   struct Folder {
      const char *label;
      const char *path;
   };

   const Folder folders[] = {
      {"Presets", ps_config_directory()},
      {"LUTs", ps_lut_directory()},
      {"Fonts", ps_fonts_directory()},
      {"Logs", ps_finder_log_directory()},
   };

   for (int index = 0; index < 4; index += 1) {
      if (index > 0) {
         ImGui::SameLine();
      }

      // The Presets button shares its label with the Presets section header.
      ImGui::PushID("folders");

      if (ps_md_button(folders[index].label, ImVec2(quarter_width, 0.0f))) {
         ps_finder_open_directory(folders[index].path);
      }

      ImGui::PopID();
      ImGui::SetItemTooltip("Open %s", folders[index].path);
   }

   ImGui::Spacing();
}

static const PSKeyBinding *shortcut_binding(const PSOverlayPrefs *prefs, int shortcut) {
   switch (shortcut) {
      case PS_SHORTCUT_OVERLAY:
         return &prefs->overlay_key;
      case PS_SHORTCUT_EFFECTS:
         return &prefs->effects_key;
      case PS_SHORTCUT_RELOAD:
         return &prefs->reload_key;
      case PS_SHORTCUT_PREVIOUS_PRESET:
         return &prefs->previous_preset_key;
      case PS_SHORTCUT_NEXT_PRESET:
         return &prefs->next_preset_key;
      case PS_SHORTCUT_FPS:
         return &prefs->fps_key;
      case PS_SHORTCUT_FRAMETIME:
         return &prefs->frametime_key;
      case PS_SHORTCUT_RECORD:
         return &prefs->record_key;
      default:
         return nullptr;
   }
}

// A key given to two shortcuts drives only the first, which is easy to do by
// accident and otherwise shows as a key that does nothing.
static void shortcut_conflict_notices(const PSOverlayPrefs *prefs) {
   PSShortcutKeys keys;

   for (int shortcut = 0; shortcut < PS_SHORTCUT_COUNT; shortcut += 1) {
      const PSKeyBinding *binding = shortcut_binding(prefs, shortcut);
      keys.packed[shortcut] = ps_shortcut_pack(binding->code, binding->modifiers);
   }

   PSShortcutConflict conflicts[PS_SHORTCUT_COUNT];
   int count = ps_shortcut_conflicts(&keys, conflicts, PS_SHORTCUT_COUNT);

   for (int index = 0; index < count; index += 1) {
      const PSKeyBinding *shared = shortcut_binding(prefs, conflicts[index].silent);
      char name[64];
      ps_input_key_name(shared->code, shared->modifiers, name, sizeof(name));

      ImGui::PushStyleColor(ImGuiCol_Text, ps_theme_palette().warning);
      ImGui::TextWrapped("%s and %s are both %s. Only the %s responds.", ps_shortcut_label(conflicts[index].responds),
                         ps_shortcut_label(conflicts[index].silent), name, ps_shortcut_label(conflicts[index].responds));
      ImGui::PopStyleColor();
   }
}

// ReShade's key_input_box: click the field, then press the new shortcut.
// Backspace removes the shortcut.
static bool key_input_box(const char *label, PSKeyBinding *binding) {
   char name[64];
   ps_input_key_name(binding->code, binding->modifiers, name, sizeof(name));

   ImGuiInputTextFlags flags = ImGuiInputTextFlags_ReadOnly | ImGuiInputTextFlags_NoUndoRedo |
                               ImGuiInputTextFlags_NoHorizontalScroll;

   ImGui::InputTextWithHint(label, "Click to set keyboard shortcut", name, sizeof(name), flags);

   bool changed = false;

   if (ImGui::IsItemActive()) {
      g_key_capture_requested = true;

      int code = 0;
      int modifiers = 0;

      if (ps_input_take_captured_key(&code, &modifiers) != 0) {
         binding->code = code;
         binding->modifiers = modifiers;
         changed = true;
         ImGui::ClearActiveID();
      }
   } else {
      ImGui::SetItemTooltip("Click in the field and press any key to change the shortcut to that key or "
                            "press backspace to remove the shortcut.");
   }

   return changed;
}

// Writing ReShade.ini reloads every effect, which the overlay must not wait
// for.
static void apply_fx_settings_in_background(const PSFXSettings &settings) {
   PSFXSettings *copy = new PSFXSettings(settings);

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      ps_fx_apply_settings(*copy);
      delete copy;
   });
}

static std::vector<std::string> g_effect_paths_edit;
static std::vector<std::string> g_texture_paths_edit;
static bool g_paths_editing = false;

static std::vector<std::string> non_empty(const std::vector<std::string> &paths) {
   std::vector<std::string> kept;

   for (const std::string &path : paths) {
      if (!path.empty()) {
         kept.push_back(path);
      }
   }

   return kept;
}

// ReShade's search path lists. Every applied change writes ReShade.ini and
// reloads the effects, so edits apply once no field is being typed in, and
// an empty row waits until it is filled in or removed.
static void search_path_controls(void) {
   PSFXSettings settings = ps_fx_settings();

   if (!g_paths_editing) {
      g_effect_paths_edit = settings.effect_search_paths;
      g_texture_paths_edit = settings.texture_search_paths;
   }

   g_paths_editing |= rs_path_list("Effect search paths", g_effect_paths_edit);
   ImGui::SetItemTooltip("List of directory paths to be searched for effect files (.fx).\n"
                         "Paths that end in \"\\**\" are searched recursively. Relative paths start at the "
                         "ReShade folder.");

   g_paths_editing |= rs_path_list("Texture search paths", g_texture_paths_edit);
   ImGui::SetItemTooltip("List of directory paths to be searched for image files used as source for textures.\n"
                         "Paths that end in \"\\**\" are searched recursively. Relative paths start at the "
                         "ReShade folder.");

   bool finished = g_paths_editing && !ImGui::IsAnyItemActive();

   if (!finished) {
      return;
   }

   std::vector<std::string> effect_paths = non_empty(g_effect_paths_edit);
   std::vector<std::string> texture_paths = non_empty(g_texture_paths_edit);
   bool differs = effect_paths != settings.effect_search_paths || texture_paths != settings.texture_search_paths;

   if (differs) {
      settings.effect_search_paths = effect_paths;
      settings.texture_search_paths = texture_paths;
      apply_fx_settings_in_background(settings);
   }

   bool has_empty_row = effect_paths.size() != g_effect_paths_edit.size()
      || texture_paths.size() != g_texture_paths_edit.size();

   g_paths_editing = has_empty_row;

   if (differs) {
      g_effect_paths_edit = effect_paths;
      g_texture_paths_edit = texture_paths;
   }
}

// ReShade's ReShade.ini options. They stay disabled until the runtime has
// read ReShade.ini, so an edit can never write the empty defaults over it,
// and while PS_FX_EFFECT_PATHS or PS_FX_PRESET override it for a launch, so
// the override is never written into it.
static void fx_settings_controls(void) {
   bool runtime_ready = ps_fx_summary().started;
   bool overridden = getenv("PS_FX_EFFECT_PATHS") != nullptr || getenv("PS_FX_PRESET") != nullptr;

   ImGui::BeginDisabled(!runtime_ready || overridden);

   search_path_controls();

   PSFXSettings settings = ps_fx_settings();
   bool skip_disabled = settings.skip_loading_disabled_effects;

   if (ps_md_checkbox("Load only enabled effects", &skip_disabled)) {
      settings.skip_loading_disabled_effects = skip_disabled;
      apply_fx_settings_in_background(settings);
   }

   ImGui::SetItemTooltip("Compile only the effects the current preset uses. Others load when their technique is\n"
                         "enabled, or with 'Force load all effects' on Home. Shortens loading with a large library.");

   ImGui::EndDisabled();

   if (!runtime_ready) {
      ImGui::TextDisabled("Effect settings can be changed once the game renders its first frame.");
   } else if (overridden) {
      ImGui::TextDisabled("PS_FX_EFFECT_PATHS or PS_FX_PRESET overrides ReShade.ini for this launch.");
   }
}

static void general_section(PSOverlayPrefs *prefs) {
   if (!ImGui::CollapsingHeader("General", ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   bool modified = false;

   modified |= key_input_box("Overlay key", &prefs->overlay_key);
   modified |= key_input_box("Effect toggle key", &prefs->effects_key);
   modified |= key_input_box("Effect reload key", &prefs->reload_key);
   modified |= key_input_box("Previous preset key", &prefs->previous_preset_key);
   modified |= key_input_box("Next preset key", &prefs->next_preset_key);

   bool overlay_unbound = prefs->overlay_key.code < 0;

   if (overlay_unbound) {
      ImGui::TextColored(ps_theme_palette().warning,
                         "The overlay key is unbound. Set one, or the overlay cannot be opened again.");
   }

   shortcut_conflict_notices(prefs);

   if (modified) {
      ps_overlay_prefs_changed();
      ps_overlay_prefs_save();
   }

   ImGui::Spacing();

   if (ps_md_button("Replay the walkthrough", ImVec2(ImGui::CalcItemWidth(), 0.0f))) {
      ps_walkthrough_request_replay();
   }

   ImGui::SetItemTooltip("Show the first-run tour of this menu again, from the first step.");

   ImGui::Spacing();
   fx_settings_controls();
}

static bool recording_choice_combo(const char *label, const PSRecordingChoice *choices, int count,
                                   unsigned int *value, int selected) {
   bool changed = false;

   if (!ImGui::BeginCombo(label, choices[selected].label)) {
      return false;
   }

   for (int index = 0; index < count; index += 1) {
      if (ImGui::Selectable(choices[index].label, index == selected)) {
         *value = choices[index].value;
         changed = true;
      }
   }

   ImGui::EndCombo();

   return changed;
}

static void last_recording(void) {
   PSRecorderStatus status = ps_recorder_status();
   bool has_result = status.phase == PSRecorderPhase::idle && !status.message.empty();

   if (!has_result) {
      return;
   }

   const PSOverlayPalette &palette = ps_theme_palette();
   bool kept = !status.failed && !status.clip.empty();
   std::string result = ps_recording_result_text(status.message, kept, status.seconds, status.bytes,
                                                 status.dropped);

   ImGui::PushTextWrapPos();
   ImGui::PushStyleColor(ImGuiCol_Text, status.failed ? palette.danger : palette.text_disabled);
   ImGui::Text("Last recording: %s", result.c_str());
   ImGui::PopStyleColor();
   ImGui::PopTextWrapPos();

   if (kept && ps_md_button(PS_ICON_FOLDER_OPEN " Show in Finder")) {
      ps_finder_reveal_file(status.clip.c_str());
   }
}

// Where recordings go and how they are made. The Roblox interface switch stays on
// until a frame without it is found (docs/RECORDING-AND-EDITOR-PLAN.md, R5).
static void recording_section(PSOverlayPrefs *prefs) {
   if (!ImGui::CollapsingHeader("Recording", ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   bool modified = false;
   int height_index = ps_recording_height_index(prefs->record_max_height);
   int rate_index = ps_recording_rate_index(prefs->record_frame_rate);

   modified |= recording_choice_combo("Size", kPSRecordingHeights, kPSRecordingHeightCount,
                                      &prefs->record_max_height, height_index);
   ImGui::SetItemTooltip("Recordings taller than this are scaled down, keeping their shape. Larger recordings "
                         "take more disk space and GPU time.");

   modified |= recording_choice_combo("Frame rate", kPSRecordingRates, kPSRecordingRateCount,
                                      &prefs->record_frame_rate, rate_index);
   ImGui::SetItemTooltip("The most frames a second a recording keeps. Every frame keeps each frame Roblox "
                         "presents.");

   modified |= ps_md_checkbox("Game sound", &prefs->record_audio);
   ImGui::SetItemTooltip("The PrismShade app records Roblox's sound beside the video, so it must be open. macOS "
                         "asks once for permission to record other apps' sound.");

   bool roblox_interface = true;

   ImGui::BeginDisabled();
   ps_md_checkbox("Roblox interface", &roblox_interface);
   ImGui::EndDisabled();

   if (ImGui::IsItemHovered(ImGuiHoveredFlags_ForTooltip | ImGuiHoveredFlags_AllowWhenDisabled)) {
      ImGui::SetTooltip("Roblox draws its interface into the same image as the game, so recordings include it "
                        "for now.");
   }

   if (key_input_box("Record key", &prefs->record_key)) {
      ps_overlay_prefs_changed();
      modified = true;
   }

   if (modified) {
      ps_overlay_prefs_save();
   }

   std::string folder = ps_recorder_directory();

   if (ps_md_button(PS_ICON_FOLDER " Open recordings folder", ImVec2(ImGui::GetContentRegionAvail().x, 0.0f))) {
      std::error_code error;
      std::filesystem::create_directories(folder, error);
      ps_finder_open_directory(folder.c_str());
   }

   ImGui::SetItemTooltip("Open %s", folder.c_str());

   last_recording();
   ImGui::Spacing();
}

// ReShade's own depth visualizer. It reads the depth the effects read, so it shows real distances
// while Real distances is on and Roblox's depth as ReShade sees it on Windows while it is off.
static const char *const kDepthViewEffect = "DisplayDepth.fx";
static const char *const kDepthViewTechnique = "DisplayDepth";

// Set when the depth view was asked for before its file was compiled; the next frames finish it.
static bool g_depth_view_pending = false;

static const PSFXTechniqueView *find_depth_view(const std::vector<PSFXTechniqueView> &techniques) {
   for (const PSFXTechniqueView &technique : techniques) {
      bool is_depth_view = technique.effect_name == kDepthViewEffect && technique.name == kDepthViewTechnique;

      if (is_depth_view) {
         return &technique;
      }
   }

   return nullptr;
}

// The depth view draws over everything before it, so it goes last in the render order.
static void turn_depth_view(const std::vector<PSFXTechniqueView> &techniques, const PSFXTechniqueView &view,
                            bool enabled) {
   ps_fx_set_technique_enabled(view.index, enabled);

   if (enabled && !techniques.empty()) {
      ps_fx_move_technique(view.index, techniques.size() - 1);
   }
}

static void depth_view_control(void) {
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();
   const PSFXTechniqueView *view = find_depth_view(techniques);

   if (view != nullptr && g_depth_view_pending) {
      g_depth_view_pending = false;
      turn_depth_view(techniques, *view, true);
   }

   size_t effect_index = 0;
   bool effect_present = false;

   if (view == nullptr) {
      for (const PSFXEffectView &effect : ps_fx_effects()) {
         if (effect.name == kDepthViewEffect) {
            effect_present = true;
            effect_index = effect.index;
            break;
         }
      }

      // A file that never produced the technique must not switch the view on by surprise later.
      g_depth_view_pending = g_depth_view_pending && effect_present;
   }

   bool available = view != nullptr || effect_present;
   bool blocked = view != nullptr && !view->blocked.empty();
   bool shown = view != nullptr ? view->enabled : g_depth_view_pending;

   ImGui::BeginDisabled(!available || blocked);

   if (ps_md_checkbox("Show depth view", &shown)) {
      if (view != nullptr) {
         turn_depth_view(techniques, *view, shown);
      } else {
         g_depth_view_pending = shown;

         if (shown) {
            ps_fx_request_effect(effect_index);
         }
      }
   }

   ImGui::EndDisabled();

   ImGui::PushTextWrapPos(0.0f);

   if (!available) {
      ImGui::TextDisabled("%s is not in the effect folders, so there is no depth view to show.", kDepthViewEffect);
   } else if (blocked) {
      ImGui::TextDisabled("Blocked: %s", view->blocked.c_str());
   } else {
      ImGui::TextDisabled("Draws what the effects read: depth, where near is dark and far is bright, and the "
                          "normals rebuilt from it. Its Present type setting picks depth, normals or both. A flat "
                          "floor should fade smoothly, and a broken depth shows as flat grey or banding.");
      ImGui::TextDisabled("It is an ordinary effect, so the preset saves it while it is on. Turn it off again "
                          "before sharing a preset.");
   }

   ImGui::PopTextWrapPos();
   ImGui::Spacing();
}

// Asks the bridge for the camera every frame the page is drawn; it reads the camera only while asked.
static void camera_readout(void) {
   ps_fx_request_camera_readout();

   PSFXMeasuredCamera camera = ps_fx_measured_camera();

   ImGui::PushTextWrapPos(0.0f);

   if (camera.vertical_fov_degrees > 0.0f) {
      ImGui::Text("Game camera: %.1f degrees vertical field of view", static_cast<double>(camera.vertical_fov_degrees));

      if (camera.near_plane > 0.0f) {
         ImGui::Text("Near plane %.2f studs", static_cast<double>(camera.near_plane));
      }

      if (camera.aspect > 0.0f) {
         ImGui::Text("Aspect %.3f", static_cast<double>(camera.aspect));
      }
   } else {
      ImGui::TextDisabled("No camera measured right now. It is read from the game's scene, so menus and loading "
                          "screens have none.");
   }

   ImGui::PopTextWrapPos();
   ImGui::Spacing();
}

// Closed by default: the setting is rarely wanted, and it used to take room in Home's bottom row.
static void depth_section(void) {
   if (g_depth_open_request) {
      g_depth_open_request = false;
      ImGui::SetNextItemOpen(true);
      ImGui::SetScrollHereY(0.0f);
   }

   if (!ImGui::CollapsingHeader("Depth")) {
      return;
   }

   bool real_depth = ps_fx_real_depth();

   if (ps_md_checkbox("Real distances", &real_depth)) {
      ps_fx_set_real_depth(real_depth);
   }

   ImGui::PushTextWrapPos(0.0f);
   ImGui::TextDisabled("Saved in the current preset.");
   ImGui::TextDisabled("Off (default): effects read Roblox's depth the way ReShade does on Windows, which is "
                       "what presets made there are tuned for.");
   ImGui::TextDisabled("On: effects read real distances in studs. SSR and ambient occlusion see flat ground as "
                       "flat. Radii, fields of view and fog distances tuned on Windows then need new values.");
   ImGui::TextDisabled("Depth of field always reads real distances, so it focuses and blurs the way its settings "
                       "say.");
   ImGui::PopTextWrapPos();
   ImGui::Spacing();

   bool measured_fov = ps_fx_measured_fov();

   if (ps_md_checkbox("Follow the game camera", &measured_fov)) {
      ps_fx_set_measured_fov(measured_fov);
   }

   ImGui::PushTextWrapPos(0.0f);
   ImGui::TextDisabled("Saved in the current preset.");
   ImGui::TextDisabled("On (default): an effect's field-of-view setting, such as reflections' Vertical Field of "
                       "View, takes the camera's real field of view, and that effect reads real distances, so "
                       "reflections stay on the objects they reflect as the camera turns. The sliders and the "
                       "saved preset keep your numbers.");
   ImGui::TextDisabled("Off: those settings keep the number the preset sets, with depth as on Windows, which is "
                       "what a number tuned by eye there, such as 37 in a shared preset, was made for.");

   if (measured_fov) {
      float applied = ps_fx_applied_field_of_view();

      if (applied > 0.0f) {
         ImGui::Text("Following the camera: %.1f degrees", static_cast<double>(applied));
      } else {
         ImGui::TextDisabled("No camera measured right now, or Performance Mode is on, so the preset's numbers "
                             "apply.");
      }
   }

   ImGui::PopTextWrapPos();
   ImGui::Spacing();

   camera_readout();
   depth_view_control();
}

// The simple view has the same switch in its switches card.
static void frame_generation_section(void) {
   if (!ImGui::CollapsingHeader("Frame generation")) {
      return;
   }

   bool frame_generation = ps_fx_frame_generation();

   if (ps_md_checkbox("Frame generation", &frame_generation)) {
      ps_fx_set_frame_generation(frame_generation);
   }

   std::string status = ps_frame_gen_present_status();

   ImGui::PushTextWrapPos(0.0f);

   if (!status.empty()) {
      ImGui::Text("%s", status.c_str());
   }

   ImGui::TextDisabled("Shows frames made between Roblox's, from how the picture moved, so motion looks smoother "
                       "on a display faster than the game. It runs only while the game is slower than the display.");
   ImGui::TextDisabled("Not recommended below 20 or above 60 frames a second.");
   ImGui::TextDisabled("Every frame reaches the screen a little later, and it costs GPU time. It pauses while "
                       "this menu is open.");
   ImGui::PopTextWrapPos();
   ImGui::Spacing();
}

static void steady_effects_section(void) {
   if (!ImGui::CollapsingHeader("Steady effects")) {
      return;
   }

   bool steady_effects = ps_fx_steady_effects();

   if (ps_md_checkbox("Steady effects", &steady_effects)) {
      ps_fx_set_steady_effects(steady_effects);
   }

   std::string status = ps_fx_steady_status();

   ImGui::PushTextWrapPos(0.0f);

   if (!status.empty()) {
      ImGui::Text("%s", status.c_str());
   }

   ImGui::TextDisabled("Smooths the grain and shimmer of ambient occlusion, reflection and illumination effects "
                       "that read depth, such as MXAO and SSR. What they add is averaged with its neighbours on "
                       "the same surface and, with the game's camera, with earlier frames found again where the "
                       "camera moved. Depth of field is never smoothed.");
   ImGui::TextDisabled("Effects and presets are not changed. Fine detail in reflections softens a little, and it "
                       "costs some GPU time. Smoothing over time starts when Roblox next opens, the first time.");
   ImGui::PopTextWrapPos();
   ImGui::Spacing();
}

static void presets_section(void) {
   if (g_presets_open_request) {
      g_presets_open_request = false;
      ImGui::SetNextItemOpen(true);
      ImGui::SetScrollHereY(0.0f);
   }

   if (!ImGui::CollapsingHeader("Presets", ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   ps_presets_page_draw();
}

static void seed_custom_colors(PSOverlayPrefs *prefs) {
   if (prefs->custom_colors_set) {
      return;
   }

   const ImVec4 *current = ImGui::GetStyle().Colors;

   for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
      prefs->custom_colors[index][0] = current[index].x;
      prefs->custom_colors[index][1] = current[index].y;
      prefs->custom_colors[index][2] = current[index].z;
      prefs->custom_colors[index][3] = current[index].w;
   }

   prefs->custom_colors_set = true;
}

// Custom Simple edits four base colours and derives the rest, as ReShade does.
static bool custom_simple_colors(PSOverlayPrefs *prefs) {
   bool modified = false;

   struct Base {
      const char *label;
      int color;
   };

   const Base bases[] = {
      {"Background", ImGuiCol_WindowBg},
      {"ItemBackground", ImGuiCol_FrameBg},
      {"Text", ImGuiCol_Text},
      {"ActiveItem", ImGuiCol_ButtonActive},
   };

   if (ImGui::BeginChild("##simple_colors", ImVec2(0.0f, ImGui::GetFrameHeightWithSpacing() * 4.0f + 8.0f),
                         ImGuiChildFlags_Borders | ImGuiChildFlags_NavFlattened)) {
      ImGui::PushItemWidth(-10.0f * ImGui::GetFontSize());

      for (const Base &base : bases) {
         modified |= ImGui::ColorEdit3(base.label, prefs->custom_colors[base.color]);
      }

      ImGui::PopItemWidth();
   }

   ImGui::EndChild();

   if (modified) {
      ImVec4 colors[ImGuiCol_COUNT];

      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         const float *color = prefs->custom_colors[index];
         colors[index] = ImVec4(color[0], color[1], color[2], color[3]);
      }

      ps_theme_derive_simple_colors(colors);

      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         prefs->custom_colors[index][0] = colors[index].x;
         prefs->custom_colors[index][1] = colors[index].y;
         prefs->custom_colors[index][2] = colors[index].z;
         prefs->custom_colors[index][3] = colors[index].w;
      }
   }

   return modified;
}

// Custom Advanced lists every ImGui colour, as ReShade does.
static bool custom_advanced_colors(PSOverlayPrefs *prefs) {
   bool modified = false;

   if (ImGui::BeginChild("##advanced_colors", ImVec2(0.0f, 300.0f), ImGuiChildFlags_NavFlattened,
                         ImGuiWindowFlags_AlwaysVerticalScrollbar)) {
      ImGui::PushItemWidth(-12.0f * ImGui::GetFontSize());

      for (int index = 0; index < ImGuiCol_COUNT; index += 1) {
         ImGui::PushID(index);
         modified |= ImGui::ColorEdit4("##color", prefs->custom_colors[index], ImGuiColorEditFlags_AlphaBar);
         ImGui::SameLine();
         ImGui::TextUnformatted(ImGui::GetStyleColorName(index));
         ImGui::PopID();
      }

      ImGui::PopItemWidth();
   }

   ImGui::EndChild();

   return modified;
}

static void style_controls(PSOverlayPrefs *prefs) {
   static const char kStyleItems[] =
      "Dark\0Light\0Default\0Custom Simple\0Custom Advanced\0Solarized Dark\0Solarized Light\0Material 3\0";

   if (ImGui::Combo("Global style", &prefs->style_index, kStyleItems)) {
      bool is_custom = prefs->style_index == PS_STYLE_CUSTOM_SIMPLE ||
                       prefs->style_index == PS_STYLE_CUSTOM_ADVANCED;

      if (is_custom) {
         seed_custom_colors(prefs);
      }

      ps_overlay_prefs_changed();
      ps_overlay_prefs_save();
   }

   bool colors_modified = false;

   if (prefs->style_index == PS_STYLE_CUSTOM_SIMPLE) {
      colors_modified = custom_simple_colors(prefs);
   } else if (prefs->style_index == PS_STYLE_CUSTOM_ADVANCED) {
      colors_modified = custom_advanced_colors(prefs);
   }

   // Colours apply live while dragging and are written once the edit ends.
   static bool colors_unsaved = false;

   if (colors_modified) {
      ps_overlay_prefs_changed();
      colors_unsaved = true;
   }

   if (colors_unsaved && !ImGui::IsAnyItemActive()) {
      colors_unsaved = false;
      ps_overlay_prefs_save();
   }
}

static std::string g_theme_error;
static char g_theme_save_name[96] = "";
static bool g_theme_replace_pending = false;

static int theme_name_filter(ImGuiInputTextCallbackData *data) {
   bool is_separator = data->EventChar == '/' || data->EventChar == '\\' || data->EventChar == ':';

   return is_separator || data->EventChar < 32 ? 1 : 0;
}

static void theme_picker(PSOverlayPrefs *prefs) {
   ImGuiStyle &style = ImGui::GetStyle();
   float button_size = ImGui::GetFrameHeight();

   ImGui::SetNextItemWidth(ImGui::CalcItemWidth() - (button_size + style.ItemInnerSpacing.x));

   if (ImGui::BeginCombo("##theme", prefs->theme_name[0] != '\0' ? prefs->theme_name : "Custom")) {
      if (ImGui::IsWindowAppearing()) {
         ps_themes_rescan();
      }

      bool previous_builtin = true;

      for (int index = 0; index < ps_themes_count(); index += 1) {
         const PSThemeInfo *theme = ps_themes_entry(index);

         if (previous_builtin && !theme->builtin) {
            ImGui::Separator();
         }

         previous_builtin = theme->builtin;

         ImGui::PushID(index);

         bool selected = theme->name == prefs->theme_name;

         if (ImGui::Selectable(theme->name.c_str(), selected)) {
            g_theme_error.clear();

            if (ps_themes_apply(index, prefs, &g_theme_error)) {
               ps_overlay_prefs_changed();
               ps_overlay_prefs_save();
            }
         }

         if (!theme->builtin) {
            ImGui::SetItemTooltip("%s", theme->path.c_str());
         }

         ImGui::PopID();
      }

      ImGui::EndCombo();
   }

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   if (rs_folder_button("##themes_folder", button_size)) {
      ps_finder_open_directory(ps_themes_directory());
   }

   ImGui::SetItemTooltip("Open the themes folder. A theme is an .ini file with ReShade's [STYLE] section, so a\n"
                         "ReShade.ini copied from Windows works as a theme too. Fonts are not part of a theme.");
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   ImGui::TextUnformatted("Theme");

   if (!g_theme_error.empty()) {
      ImGui::PushTextWrapPos(0.0f);
      ImGui::TextColored(ps_theme_palette().warning, "The theme could not be applied: %s.", g_theme_error.c_str());
      ImGui::PopTextWrapPos();
   }

   if (!rs_popup_button(PS_ICON_FLOPPY " Save theme as...", ImGui::CalcItemWidth())) {
      g_theme_replace_pending = false;
      return;
   }

   if (ImGui::IsWindowAppearing()) {
      g_theme_save_name[0] = '\0';
      g_theme_replace_pending = false;
      ImGui::SetKeyboardFocusHere();
   }

   bool entered = ImGui::InputText("Theme name", g_theme_save_name, sizeof(g_theme_save_name),
                                   ImGuiInputTextFlags_EnterReturnsTrue | ImGuiInputTextFlags_CallbackCharFilter,
                                   theme_name_filter);
   std::string name = g_theme_save_name;

   if (ImGui::IsItemEdited()) {
      g_theme_replace_pending = false;
   }

   bool asks_to_replace = entered && ps_themes_file_exists(name) && !g_theme_replace_pending;

   if (asks_to_replace) {
      g_theme_replace_pending = true;
      ImGui::SetKeyboardFocusHere(-1);
   } else if (entered && ps_themes_is_valid_name(name)) {
      g_theme_error.clear();

      if (ps_themes_save(name, prefs, &g_theme_error)) {
         std::snprintf(prefs->theme_name, sizeof(prefs->theme_name), "%s", name.c_str());
         ps_overlay_prefs_save();
         ps_themes_rescan();
      }

      ImGui::CloseCurrentPopup();
   }

   if (g_theme_replace_pending) {
      ImGui::TextColored(ps_theme_palette().warning, "'%s' exists. Press Enter again to replace it.", name.c_str());
   } else {
      ImGui::TextDisabled("Saved to the themes folder with the colours, rounding, alpha, quick style\n"
                          "controls and background image.");
   }

   ImGui::EndPopup();
}

// PrismShade's quick style controls, applied on top of whichever style is
// chosen. Spacing reflows the window, so it applies when the slider is
// released.
static void quick_style_controls(PSOverlayPrefs *prefs) {
   ImGuiStyle &style = ImGui::GetStyle();
   bool changed = false;
   bool finished = false;

   changed |= ps_md_checkbox("##accent_enabled", &prefs->accent_enabled);
   finished |= changed;
   ImGui::SetItemTooltip("Recolour every highlight, button, tab and slider with one colour.");
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   ImGui::BeginDisabled(!prefs->accent_enabled);
   ImGui::SetNextItemWidth(ImGui::CalcItemWidth() - (ImGui::GetFrameHeight() + style.ItemInnerSpacing.x));
   changed |= ImGui::ColorEdit3("Accent color", prefs->accent_color);
   finished |= ImGui::IsItemDeactivatedAfterEdit();
   ImGui::EndDisabled();

   changed |= ps_md_slider_float("Window opacity", &prefs->window_opacity, 0.0f, 1.0f, "%.2f",
                                 ImGuiSliderFlags_AlwaysClamp);
   finished |= ImGui::IsItemDeactivatedAfterEdit();
   ImGui::SetItemTooltip("Opacity of the window background only, so the game or the background image shows\n"
                         "through while text and controls stay solid. Global alpha fades everything.");

   static float spacing_edit = 1.0f;
   bool spacing_active = ImGui::GetActiveID() == ImGui::GetID("Spacing");
   float spacing = spacing_active ? spacing_edit : prefs->spacing_scale;

   if (ps_md_slider_float("Spacing", &spacing, 0.5f, 2.0f, "%.2fx", ImGuiSliderFlags_AlwaysClamp)) {
      spacing_edit = spacing;
   }

   if (ImGui::IsItemDeactivatedAfterEdit()) {
      prefs->spacing_scale = ps_overlay_prefs_clamp_spacing(spacing_edit);
      changed = true;
      finished = true;
   }

   ImGui::SetItemTooltip("Gaps and padding between controls. 1.00x is ReShade's spacing.");

   bool borders_changed = ps_md_checkbox("Borders", &prefs->borders);
   changed |= borders_changed;
   finished |= borders_changed;
   ImGui::SetItemTooltip("Outline the window and every frame.");

   if (changed) {
      ps_overlay_prefs_changed();
   }

   if (finished) {
      ps_overlay_prefs_save();
   }
}

static bool g_font_size_unsaved = false;

// The step buttons repeat while held, so the size is written once they are
// released rather than on every step.
static void apply_font_size(PSOverlayPrefs *prefs, float size) {
   prefs->font_size = ps_overlay_prefs_clamp_font_size(size);
   ps_overlay_prefs_changed();
   g_font_size_unsaved = true;
}

// Changing the font size reflows the whole window, so the slider applies its
// value when released, and the step buttons jump to the next size the font
// draws crisply at.
static void font_controls(PSOverlayPrefs *prefs) {
   const PSFontEntry *current = ps_fonts_find(prefs->font_name);
   const char *preview = current != NULL ? current->name : prefs->font_name;

   ImGuiStyle &style = ImGui::GetStyle();
   float button_size = ImGui::GetFrameHeight();
   float combo_width = ImGui::CalcItemWidth() - (button_size + style.ItemInnerSpacing.x);

   ImGui::SetNextItemWidth(combo_width);

   if (ImGui::BeginCombo("##global_font", preview)) {
      int count = ps_fonts_count();

      for (int index = 0; index < count; index += 1) {
         const PSFontEntry *font = ps_fonts_entry(index);
         bool selected = std::strcmp(font->name, prefs->font_name) == 0;

         char label[PS_FONT_NAME_MAX + 32];
         std::snprintf(label, sizeof(label), "%s%s##font_%d", font->name,
                       font->native_size > 0.0f ? " (pixel)" : "", index);

         if (ImGui::Selectable(label, selected)) {
            std::snprintf(prefs->font_name, sizeof(prefs->font_name), "%s", font->name);
            ps_overlay_prefs_changed();
            ps_overlay_prefs_save();
         }
      }

      ImGui::EndCombo();
   }

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   if (rs_folder_button("##fonts_folder", button_size)) {
      ps_finder_open_directory(ps_fonts_directory());
   }

   ImGui::SetItemTooltip("Open the fonts folder. Add .ttf or .otf files there, then press Rescan.");
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   ImGui::TextUnformatted("Global font");

   if (ps_md_button("Rescan fonts", ImVec2(ImGui::CalcItemWidth(), 0.0f))) {
      ps_fonts_rescan();
   }

   // The size applies while dragging. The slider's width depends on the font
   // size, so it is held for the length of a drag; otherwise every step would
   // move the value under the cursor and feed back into the drag.
   float step_width = button_size;
   float slider_width = ImGui::CalcItemWidth() - 2.0f * (step_width + style.ItemInnerSpacing.x);

   if (g_font_slider_was_active) {
      slider_width = g_font_slider_width;
   } else {
      g_font_slider_width = slider_width;
   }

   int size_field = (int)std::lround(prefs->font_size);

   ImGui::SetNextItemWidth(slider_width);

   if (ps_md_slider_int("##font_size", &size_field, 6, 64, "%d pt", ImGuiSliderFlags_AlwaysClamp)) {
      prefs->font_size = ps_overlay_prefs_clamp_font_size((float)size_field);
      ps_overlay_prefs_changed();
   }

   g_font_slider_was_active = ImGui::IsItemActive();

   if (ImGui::IsItemDeactivatedAfterEdit()) {
      ps_overlay_prefs_save();
   }

   ImGuiIO &io = ImGui::GetIO();
   float backing_scale = io.DisplayFramebufferScale.x > 0.0f ? io.DisplayFramebufferScale.x : 1.0f;

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   ImGui::PushItemFlag(ImGuiItemFlags_ButtonRepeat, true);

   if (ps_md_button_ex("<##font_smaller", ImVec2(step_width, 0.0f), ImGuiButtonFlags_PressedOnClick)) {
      apply_font_size(prefs, ps_fonts_step_size(current, prefs->font_size, backing_scale, -1));
   }

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   if (ps_md_button_ex(">##font_larger", ImVec2(step_width, 0.0f), ImGuiButtonFlags_PressedOnClick)) {
      apply_font_size(prefs, ps_fonts_step_size(current, prefs->font_size, backing_scale, 1));
   }

   ImGui::PopItemFlag();
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   ImGui::TextUnformatted("Font size");

   if (g_font_size_unsaved && !ImGui::IsAnyItemActive()) {
      g_font_size_unsaved = false;
      ps_overlay_prefs_save();
   }

   float drawn = ps_fonts_drawn_size(current, prefs->font_size, backing_scale);
   bool is_clamped = drawn > prefs->font_size + 0.5f;

   if (is_clamped) {
      ImGui::PushTextWrapPos(0.0f);
      ImGui::TextDisabled("%s draws at %.0f pt at the smallest.", current->name, (double)drawn);
      ImGui::PopTextWrapPos();
   }
}

// A PrismShade addition: an image from the backgrounds folder drawn behind
// the overlay's contents, laid out like the font picker.
static void background_controls(PSOverlayPrefs *prefs) {
   ImGuiStyle &style = ImGui::GetStyle();
   float button_size = ImGui::GetFrameHeight();
   bool has_image = prefs->background_image[0] != '\0';
   bool modified = false;

   ImGui::SetNextItemWidth(ImGui::CalcItemWidth() - (button_size + style.ItemInnerSpacing.x));

   if (ImGui::BeginCombo("##background_image", has_image ? prefs->background_image : "None")) {
      if (ImGui::IsWindowAppearing()) {
         ps_backgrounds_rescan();
      }

      if (ImGui::Selectable("None", !has_image)) {
         prefs->background_image[0] = '\0';
         modified = true;
      }

      for (int index = 0; index < ps_backgrounds_count(); index += 1) {
         const char *name = ps_backgrounds_name(index);
         bool selected = std::strcmp(name, prefs->background_image) == 0;

         ImGui::PushID(index);

         if (ImGui::Selectable(name, selected)) {
            std::snprintf(prefs->background_image, sizeof(prefs->background_image), "%s", name);
            modified = true;
         }

         ImGui::PopID();
      }

      if (ps_backgrounds_count() == 0) {
         ImGui::TextDisabled("No images yet. Add .png or .jpg files to the backgrounds folder.");
      }

      ImGui::EndCombo();
   }

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);

   if (rs_folder_button("##backgrounds_folder", button_size)) {
      ps_finder_open_directory(ps_backgrounds_directory());
   }

   ImGui::SetItemTooltip("Open the backgrounds folder. Add .png, .jpg, .bmp, .tga or .gif files there.");
   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   ImGui::TextUnformatted("Background image");

   if (has_image) {
      ps_md_slider_float("Image opacity", &prefs->background_opacity, 0.0f, 1.0f, "%.2f",
                         ImGuiSliderFlags_AlwaysClamp);
      modified |= ImGui::IsItemDeactivatedAfterEdit();

      static const char kFitItems[] = "Fill\0Fit\0Stretch\0Tile\0Center\0";
      modified |= ImGui::Combo("Image fit", &prefs->background_fit, kFitItems);
      ImGui::SetItemTooltip("Fill: covers the window, cropping the edges.\nFit: shows the whole image.\n"
                            "Stretch: covers the window, distorting the image.\nTile: repeats the image.\n"
                            "Center: the image at its own size.");

      const char *error = ps_background_error();

      if (error[0] != '\0') {
         ImGui::PushTextWrapPos(0.0f);
         ImGui::TextColored(ps_theme_palette().warning, "%s could not be loaded: %s.", prefs->background_image,
                            error);
         ImGui::PopTextWrapPos();
      }
   }

   if (modified) {
      ps_overlay_prefs_save();
   }
}

static void osd_controls(PSOverlayPrefs *prefs) {
   bool modified = false;

   ImGui::Spacing();
   ImGui::BeginGroup();
   modified |= rs_checkbox_tristate("Show clock", &prefs->show_clock);
   ImGui::SameLine(0.0f, 10.0f);
   modified |= rs_checkbox_tristate("Show FPS", &prefs->show_fps);
   ImGui::SameLine(0.0f, 10.0f);
   modified |= rs_checkbox_tristate("Show frame time", &prefs->show_frametime);
   modified |= rs_checkbox_tristate("Show preset name", &prefs->show_preset_name);
   ImGui::EndGroup();
   ImGui::SetItemTooltip("Check to always show, fill out to only show while overlay is open.");

   bool keys_modified = key_input_box("FPS key", &prefs->fps_key);
   keys_modified |= key_input_box("Frame time key", &prefs->frametime_key);

   if (keys_modified) {
      ps_overlay_prefs_changed();
      modified = true;
   }

   if (prefs->show_clock != PS_OSD_HIDDEN) {
      static const char kClockItems[] = "HH:mm\0HH:mm:ss\0yyyy-MM-dd HH:mm:ss\0";
      modified |= ImGui::Combo("Clock format", &prefs->clock_format, kClockItems);
   }

   if (ps_md_slider_float("OSD text size", &prefs->osd_text_scale, 0.5f, 4.0f, "%.2f",
                          ImGuiSliderFlags_AlwaysClamp)) {
      ps_overlay_prefs_changed();
   }

   modified |= ImGui::IsItemDeactivatedAfterEdit();

   ImGui::ColorEdit4("OSD text color", prefs->osd_text_color, ImGuiColorEditFlags_AlphaBar);
   modified |= ImGui::IsItemDeactivatedAfterEdit();

   static const char kPositionItems[] = "Top left\0Top right\0Bottom left\0Bottom right\0";
   if (ImGui::Combo("OSD position on screen", &prefs->osd_position, kPositionItems)) {
      // A corner picked here takes the card back from where it was dragged.
      prefs->osd_card_x = -1.0f;
      prefs->osd_card_y = -1.0f;
      modified = true;
   }

   if (modified) {
      ps_overlay_prefs_save();
   }
}

static void overlay_section(PSOverlayPrefs *prefs) {
   if (!ImGui::CollapsingHeader("Overlay & Styling", ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   bool modified = false;

   modified |= ps_md_checkbox("Group effect files with tabs instead of a tree", &prefs->variable_editor_tabs);
   modified |= ps_md_checkbox("Show drag values as sliders", &prefs->drag_as_slider);
   ImGui::SetItemTooltip("Some effects, qUINT's among them, mark values as drag boxes, which ReShade shows as a "
                         "number you drag, without a slider bar.\n\nOn: values with a range show as sliders with "
                         "step buttons.\nOff: drag boxes, as in ReShade.");

   static const char kDockItems[] = "Left\0Right\0";
   modified |= ImGui::Combo("Dock side", &prefs->dock_side, kDockItems);

   theme_picker(prefs);
   style_controls(prefs);
   font_controls(prefs);

   // Alpha and rounding do not move anything, so they apply while dragging.
   if (ps_md_slider_float("Global alpha", &prefs->global_alpha, 0.1f, 1.0f, "%.2f", ImGuiSliderFlags_AlwaysClamp)) {
      ps_overlay_prefs_changed();
   }

   modified |= ImGui::IsItemDeactivatedAfterEdit();

   if (ps_md_slider_float("Frame rounding", &prefs->frame_rounding, 0.0f, 12.0f, "%.0f",
                          ImGuiSliderFlags_AlwaysClamp)) {
      ps_overlay_prefs_changed();
   }

   modified |= ImGui::IsItemDeactivatedAfterEdit();

   if (modified) {
      ps_overlay_prefs_save();
   }

   quick_style_controls(prefs);
   background_controls(prefs);
   osd_controls(prefs);

   ImGui::Spacing();

   if (rs_confirm_button("Reset interface settings", ImGui::CalcItemWidth(),
                         "Do you really want to reset every interface setting to its default?")) {
      ps_overlay_prefs_reset();
   }

   ImGui::SetItemTooltip("Fonts, theme, style, background, keys, and OSD. Presets and effect settings are not "
                         "touched.");
}

void ps_settings_page_draw(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();

   folder_buttons();
   general_section(prefs);
   recording_section(prefs);
   presets_section();
   depth_section();
   frame_generation_section();
   steady_effects_section();
   overlay_section(prefs);
}
