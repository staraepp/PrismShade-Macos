#include "PSRecordingControls.h"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <string>

#include "PSInput.h"
#include "PSOverlay.h"
#include "PSOverlayIcons.h"
#include "PSOverlayPrefs.h"
#include "PSOverlayShell.h"
#include "PSOverlayTheme.h"
#include "PSRecorder.h"
#include "PSRecordingOptions.h"
#include "imgui.h"

namespace {

constexpr double kEndNoticeSeconds = 6.0;

struct RecordingView {
   PSRecorderPhase last_phase = PSRecorderPhase::idle;
   double ended_at = -1.0;  // seconds on the steady clock
};

RecordingView &view() {
   static RecordingView *state = new RecordingView();

   return *state;
}

bool is_capturing(PSRecorderPhase phase) {
   return phase == PSRecorderPhase::starting || phase == PSRecorderPhase::recording;
}

PSRecordOptions saved_options(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();
   PSRecordOptions options;
   options.max_height = kPSRecordingHeights[ps_recording_height_index(prefs->record_max_height)].value;
   options.frame_rate_cap = kPSRecordingRates[ps_recording_rate_index(prefs->record_frame_rate)].value;
   options.audio = prefs->record_audio;

   return options;
}

// ImGui's clock stops while the overlay draws nothing, so the notice keeps its own.
double now_seconds(void) {
   return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

bool within_end_notice(void) {
   double ended_at = view().ended_at;

   return ended_at >= 0.0 && now_seconds() - ended_at < kEndNoticeSeconds;
}

bool ended_recently(const PSRecorderStatus &status) {
   bool has_ended = status.phase == PSRecorderPhase::idle && !status.message.empty();

   return has_ended && within_end_notice();
}

std::string recording_line(const PSRecorderStatus &status) {
   return ps_recording_progress_text(status.seconds, status.bytes);
}

PSRecordingSound recording_sound(const PSRecorderStatus &status) {
   return ps_recording_sound(status.audio_report.state, status.audio_report.problem, status.seconds);
}

std::string ended_line(const PSRecorderStatus &status) {
   bool kept = !status.failed && !status.clip.empty();
   const char *sound_note = status.audio ? recording_sound(status).result_note : nullptr;

   return ps_recording_result_text(status.message, kept, status.seconds, status.bytes, status.dropped, sound_note);
}

// The launcher's word on the game's sound, for a clip that asked for it.
void sound_line(const PSRecorderStatus &status) {
   if (!status.audio) {
      return;
   }

   PSRecordingSound sound = recording_sound(status);

   if (sound.missing) {
      ImGui::PushStyleColor(ImGuiCol_Text, ps_theme_palette().danger);
      ImGui::TextUnformatted(sound.line.c_str());
      ImGui::PopStyleColor();
   } else {
      ImGui::TextDisabled("%s", sound.line.c_str());
   }
}

std::string record_key_text(void) {
   PSKeyBinding key = ps_overlay_prefs()->record_key;

   if (key.code < 0) {
      return "Set a Record key in Settings to start and stop without the overlay.";
   }

   char name[64];
   ps_input_key_name(key.code, key.modifiers, name, sizeof(name));

   return std::string("Record key: ") + name;
}

// A red dot the height of a line of text, drawn rather than taken from the icon font,
// which the OSD font lacks.
void recording_dot(void) {
   float size = ImGui::GetFontSize();
   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImVec2 centre = ImVec2(origin.x + size * 0.5f, origin.y + size * 0.5f);

   ImGui::GetWindowDrawList()->AddCircleFilled(centre, size * 0.3f, ImGui::GetColorU32(ps_theme_palette().danger));
   ImGui::Dummy(ImVec2(size, size));
   ImGui::SameLine(0.0f, ImGui::GetStyle().ItemInnerSpacing.x);
}

ImVec4 scaled(ImVec4 color, float amount) {
   return ImVec4(color.x * amount, color.y * amount, color.z * amount, color.w);
}

// Leading space in the Record label, where the red dot is drawn, so the words keep
// the style's text colour and stay readable on the tab.
constexpr const char *kDotRoom = "    ";

}  // namespace

void ps_recording_toggle(const char *stop_reason) {
   PSRecorderStatus status = ps_recorder_status();

   if (is_capturing(status.phase)) {
      ps_recorder_stop(stop_reason);

      return;
   }

   if (status.phase == PSRecorderPhase::idle) {
      ps_recorder_start(saved_options());
   }
}

static void record_tooltip(const PSRecorderStatus &status, bool capturing) {
   if (ImGui::BeginItemTooltip()) {
      ImGui::PushTextWrapPos(ImGui::GetFontSize() * 24.0f);

      if (capturing) {
         ImGui::TextUnformatted("Stop recording. Effects come back when it stops.");
         ImGui::TextDisabled("%s", recording_line(status).c_str());
         sound_line(status);
      } else {
         ImGui::TextUnformatted("Record the game as Roblox draws it, without PrismShade's effects or this "
                                "overlay, to edit and export in the PrismShade app. Effects pause until the "
                                "recording stops. Size, frame rate and sound are in Settings.");
      }

      ImGui::TextDisabled("%s", record_key_text().c_str());
      ImGui::PopTextWrapPos();
      ImGui::EndTooltip();
   }
}

static void toggle_from_overlay(bool was_capturing) {
   ps_recording_toggle("stopped from the overlay");

   // Out of the way, so the game can be played while it records.
   if (!was_capturing) {
      ps_overlay_set_visible(0);
   }
}

void ps_recording_nav_button(bool compact) {
   PSRecorderStatus status = ps_recorder_status();
   bool capturing = is_capturing(status.phase);
   bool finishing = status.phase == PSRecorderPhase::finishing;
   char label[64];

   if (capturing) {
      snprintf(label, sizeof(label), "Stop %s", ps_recording_elapsed_text(status.seconds).c_str());
   } else {
      snprintf(label, sizeof(label), "%s", finishing ? "Saving" : "Record");
   }

   ImGui::BeginDisabled(finishing);
   bool pressed = ps_shell_nav_button("##record_nav", label, capturing ? PSShellIcon::stop : PSShellIcon::record,
                                      capturing, compact);
   ImGui::EndDisabled();

   record_tooltip(status, capturing);

   if (pressed) {
      toggle_from_overlay(capturing);
   }
}

void ps_recording_tab_button(void) {
   PSRecorderStatus status = ps_recorder_status();
   const PSOverlayPalette &palette = ps_theme_palette();
   bool capturing = is_capturing(status.phase);
   bool finishing = status.phase == PSRecorderPhase::finishing;
   char label[64];
   int pushed = 0;

   // A darker red than the palette's keeps white text above 4.5:1 on the tab.
   if (capturing) {
      snprintf(label, sizeof(label), PS_ICON_STOP " %s###record", ps_recording_elapsed_text(status.seconds).c_str());
      ImGui::PushStyleColor(ImGuiCol_Tab, scaled(palette.danger, 0.72f));
      ImGui::PushStyleColor(ImGuiCol_TabDimmed, scaled(palette.danger, 0.72f));
      ImGui::PushStyleColor(ImGuiCol_TabHovered, scaled(palette.danger, 0.85f));
      ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(1.0f, 1.0f, 1.0f, 1.0f));
      pushed = 4;
   } else if (finishing) {
      snprintf(label, sizeof(label), "Saving###record");
   } else {
      snprintf(label, sizeof(label), "%sRecord###record", kDotRoom);
   }

   ImGui::BeginDisabled(finishing);
   bool pressed = ImGui::TabItemButton(label, ImGuiTabItemFlags_Trailing);
   ImGui::EndDisabled();
   ImGui::PopStyleColor(pushed);

   bool draws_dot = !capturing && !finishing;

   if (draws_dot) {
      ImVec2 tab_min = ImGui::GetItemRectMin();
      ImVec2 tab_max = ImGui::GetItemRectMax();
      float room = ImGui::CalcTextSize(kDotRoom).x;
      float radius = std::min(room * 0.36f, ImGui::GetFontSize() * 0.3f);
      ImVec2 centre = ImVec2(tab_min.x + ImGui::GetStyle().FramePadding.x + room * 0.45f,
                             (tab_min.y + tab_max.y) * 0.5f);

      ImGui::GetWindowDrawList()->AddCircleFilled(centre, radius, ImGui::GetColorU32(palette.danger));
   }

   record_tooltip(status, capturing);

   if (!pressed) {
      return;
   }

   toggle_from_overlay(capturing);
}

void ps_recording_home_notice(void) {
   PSRecorderStatus status = ps_recorder_status();
   const PSOverlayPalette &palette = ps_theme_palette();

   ImGui::PushTextWrapPos();

   if (is_capturing(status.phase)) {
      recording_dot();
      ImGui::Text("%s. Effects are paused until it stops.", recording_line(status).c_str());
      sound_line(status);
      ImGui::Spacing();
   } else if (status.phase == PSRecorderPhase::finishing) {
      ImGui::TextDisabled("Saving the recording.");
      ImGui::Spacing();
   } else if (ended_recently(status)) {
      ImGui::PushStyleColor(ImGuiCol_Text, status.failed ? palette.danger : palette.success);
      ImGui::TextUnformatted(ended_line(status).c_str());
      ImGui::PopStyleColor();
      ImGui::Spacing();
   }

   ImGui::PopTextWrapPos();
}

// Runs on every present, so it asks for the phase alone and copies no strings.
bool ps_recording_track(void) {
   PSRecorderPhase phase = ps_recorder_phase();
   RecordingView &state = view();
   bool ended = state.last_phase != PSRecorderPhase::idle && phase == PSRecorderPhase::idle;

   if (ended) {
      state.ended_at = now_seconds();
   }

   state.last_phase = phase;

   return phase != PSRecorderPhase::idle || within_end_notice();
}

void ps_recording_draw_indicator(bool overlay_visible) {
   PSRecorderStatus status = ps_recorder_status();
   bool recording = is_capturing(status.phase) || status.phase == PSRecorderPhase::finishing;
   bool shows_end = ended_recently(status);

   if (overlay_visible || (!recording && !shows_end)) {
      return;
   }

   const PSOverlayPalette &palette = ps_theme_palette();
   ImGuiViewport *viewport = ImGui::GetMainViewport();

   // Top left, unless the OSD is there.
   bool on_right = ps_overlay_prefs()->osd_position == PS_OSD_TOP_LEFT;
   float margin = 8.0f;
   ImVec2 position = ImVec2(on_right ? viewport->WorkPos.x + viewport->WorkSize.x - margin
                                     : viewport->WorkPos.x + margin,
                            viewport->WorkPos.y + margin);

   ImGui::SetNextWindowPos(position, ImGuiCond_Always, ImVec2(on_right ? 1.0f : 0.0f, 0.0f));
   ImGui::SetNextWindowBgAlpha(0.6f);

   ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoNav | ImGuiWindowFlags_NoMove |
                            ImGuiWindowFlags_NoInputs | ImGuiWindowFlags_NoSavedSettings |
                            ImGuiWindowFlags_NoFocusOnAppearing | ImGuiWindowFlags_AlwaysAutoResize;

   ImGui::Begin("##recording_indicator", NULL, flags);

   if (recording) {
      recording_dot();

      if (status.phase == PSRecorderPhase::finishing) {
         ImGui::TextUnformatted("Saving");
      } else {
         ImGui::Text("REC %s", ps_recording_elapsed_text(status.seconds).c_str());
      }

      bool shows_sound = status.audio && status.phase != PSRecorderPhase::finishing;
      PSRecordingSound sound = shows_sound ? recording_sound(status) : PSRecordingSound();

      if (sound.alert != nullptr) {
         ImGui::PushStyleColor(ImGuiCol_Text, sound.missing ? palette.danger : palette.text);
         ImGui::TextUnformatted(sound.alert);
         ImGui::PopStyleColor();
      }
   } else {
      ImGui::PushStyleColor(ImGuiCol_Text, status.failed ? palette.danger : palette.text);
      ImGui::TextUnformatted(ended_line(status).c_str());
      ImGui::PopStyleColor();
   }

   ImGui::End();
}
