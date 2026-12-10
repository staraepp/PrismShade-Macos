#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <limits>
#include <string>
#include <system_error>
#include <unistd.h>
#include <vector>

#include "PSHeldInput.h"
#include "PSRecordingOptions.h"
#include "PSShortcuts.h"
#include "PSSimpleEffectList.h"
#include "PSStepValue.h"
#include "PSWalkthrough.h"

// Overlay logic that needs neither ImGui nor a GPU.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

PSSimpleTechnique technique(size_t id, bool enabled) {
   PSSimpleTechnique item;
   item.id = id;
   item.enabled = enabled;

   return item;
}

PSSimpleEmptyState empty_state(bool started, size_t effects, size_t compiling, size_t failed) {
   PSSimpleEmptyState state;
   state.started = started;
   state.effect_count = effects;
   state.compiling_count = compiling;
   state.failed_count = failed;

   return state;
}

bool mentions(const std::string &text, const char *part) {
   return text.find(part) != std::string::npos;
}

// A fresh install on a slow Mac: the preset turns nothing on and the library is still
// loading, which left the list empty with no word on why.
void test_empty_notice_says_why_the_list_is_empty() {
   PSSimpleEmptyState listed = empty_state(true, 543, 0, 0);
   listed.listed_count = 2;
   expect(ps_simple_empty_notice(listed).empty(), "a list with entries has no notice");

   std::string loading = ps_simple_empty_notice(empty_state(true, 543, 400, 0));
   expect(mentions(loading, "turns no effects on") && mentions(loading, "400 of 543"),
          "while the library loads the notice says the preset is empty and how many are still loading");

   std::string loaded = ps_simple_empty_notice(empty_state(true, 543, 0, 3));
   expect(mentions(loaded, "turns no effects on") && mentions(loaded, "543 effects found"),
          "a loaded library says the preset is empty and how many effects there are to add");

   std::string none = ps_simple_empty_notice(empty_state(true, 0, 0, 0));
   expect(mentions(none, "No effect files were found") && mentions(none, "Shaders folder"),
          "no effect files names the Shaders folder");

   std::string all_failed = ps_simple_empty_notice(empty_state(true, 12, 0, 12));
   expect(mentions(all_failed, "None of the 12 effects could load"), "a library that all failed says so");

   std::string some_failed_still_loading = ps_simple_empty_notice(empty_state(true, 12, 2, 10));
   expect(mentions(some_failed_still_loading, "still loading"), "failures do not count as all failed while some load");
}

void test_empty_notice_before_the_first_frame() {
   PSSimpleEmptyState fresh = empty_state(false, 543, 0, 0);
   fresh.seconds_not_started = 2.0;
   std::string early = ps_simple_empty_notice(fresh);
   expect(early == "Effects load when the game renders its first frame.", "the first seconds only say effects wait for a frame");

   fresh.seconds_not_started = kPSSimpleSceneDoubtSeconds;
   std::string late = ps_simple_empty_notice(fresh);
   expect(mentions(late, "has not seen one yet") && mentions(late, "save logs for the devs"),
          "after a while with no scene the notice says what that means and where the evidence goes");
}

// The devs' shared presets name "Zeal_RimLight (1).fx", a download's renamed copy that
// exists on no Mac, and the view only said some effects were missing.
void test_preset_notice_names_the_files() {
   expect(ps_simple_preset_notice({}, {}).empty(), "a complete preset has no notice");

   std::string one = ps_simple_preset_notice({"Zeal_RimLight (1).fx"}, {});
   expect(mentions(one, "an effect file that is not in the Shaders folder: Zeal_RimLight (1).fx")
          && mentions(one, "until it is added"), "one missing file is named in the singular");

   std::string two = ps_simple_preset_notice({"A.fx", "B.fx"}, {});
   expect(mentions(two, "effect files that are not in the Shaders folder: A.fx, B.fx") && mentions(two, "they are added"),
          "several missing files are listed");

   std::string many = ps_simple_preset_notice({"1.fx", "2.fx", "3.fx", "4.fx", "5.fx", "6.fx", "7.fx", "8.fx"}, {});
   expect(mentions(many, "6.fx and 2 more") && !mentions(many, "7.fx"), "a long list names six and counts the rest");

   std::string failed = ps_simple_preset_notice({}, {"Broken.fx"});
   expect(mentions(failed, "Failed to load: Broken.fx") && !mentions(failed, "Shaders folder"),
          "a failed file is told apart from a missing one");

   std::string both = ps_simple_preset_notice({"Gone.fx"}, {"Broken.fx"});
   expect(mentions(both, "Gone.fx") && mentions(both, "Failed to load: Broken.fx"), "missing and failed are both named");
}

void test_effect_costs() {
   expect(ps_simple_cost_text(0.0).empty(), "an effect not timed shows no cost");
   expect(ps_simple_cost_text(0.04) == "<0.1 ms", "a tiny cost is shown as under a tenth of a millisecond");
   expect(ps_simple_cost_text(1.26) == "1.3 ms", "a cost is rounded to a tenth of a millisecond");

   expect(ps_simple_total_cost_text(0.0, "MXAO", 0.0).empty(), "nothing timed gives no status line");
   expect(ps_simple_total_cost_text(4.32, "MXAO", 2.1) == "Effects take 4.3 ms of GPU time a frame, 2.1 of it MXAO.",
          "a costly effect taking a large share is named");
   expect(ps_simple_total_cost_text(4.32, "Vibrance", 0.3) == "Effects take 4.3 ms of GPU time a frame.",
          "a cheap effect is not named");
   expect(ps_simple_total_cost_text(3.0, "SSR", 1.0) == "Effects take 3.0 ms of GPU time a frame.",
          "an effect taking a small share is not named");
}

void test_lists_the_techniques_a_preset_turns_on() {
   PSSimpleEffectList list;
   std::vector<size_t> shown = list.update("look.ini", {technique(1, true), technique(2, false), technique(3, true)});

   expect(shown == std::vector<size_t>({1, 3}), "only the preset's enabled techniques are listed");
}

void test_keeps_a_technique_turned_off_until_the_preset_changes() {
   PSSimpleEffectList list;
   list.update("look.ini", {technique(1, true), technique(2, true)});

   std::vector<size_t> after_turning_off = list.update("look.ini", {technique(1, false), technique(2, true)});
   expect(after_turning_off == std::vector<size_t>({1, 2}), "a technique turned off stays listed so it can come back");

   std::vector<size_t> other_preset = list.update("other.ini", {technique(1, false), technique(2, true)});
   expect(other_preset == std::vector<size_t>({2}), "another preset lists only what it turns on");
}

void test_adds_a_technique_turned_on_later() {
   PSSimpleEffectList list;
   list.update("look.ini", {technique(1, true), technique(2, false)});

   std::vector<size_t> shown = list.update("look.ini", {technique(1, true), technique(2, true)});
   expect(shown == std::vector<size_t>({1, 2}), "a technique turned on joins the list");
}

void test_follows_render_order() {
   PSSimpleEffectList list;
   list.update("look.ini", {technique(1, true), technique(2, true)});

   std::vector<size_t> shown = list.update("look.ini", {technique(2, true), technique(1, true)});
   expect(shown == std::vector<size_t>({2, 1}), "the list follows the techniques' render order");
}

void test_skips_techniques_people_cannot_switch() {
   PSSimpleEffectList list;
   PSSimpleTechnique forced = technique(2, true);
   forced.listable = false;

   std::vector<size_t> shown = list.update("look.ini", {technique(1, true), forced});
   expect(shown == std::vector<size_t>({1}), "hidden and self-enabling techniques are never listed");
}

void test_forgets_techniques_that_disappear() {
   PSSimpleEffectList list;
   list.update("look.ini", {technique(1, true), technique(2, true)});

   std::vector<size_t> shown = list.update("look.ini", {technique(2, true)});
   expect(shown == std::vector<size_t>({2}), "a technique no longer loaded is not listed");
}

}  // namespace

void test_recording_sizes_known_or_default() {
   expect(kPSRecordingHeights[ps_recording_height_index(1440)].value == 1440, "a listed size is kept");
   expect(kPSRecordingHeights[ps_recording_height_index(0)].value == 0, "the presented size is a choice");
   expect(kPSRecordingHeights[ps_recording_height_index(1234)].value == kPSRecordingDefaultHeight,
          "an unknown size falls back to the default");
   expect(kPSRecordingRates[ps_recording_rate_index(30)].value == 30, "a listed rate is kept");
   expect(kPSRecordingRates[ps_recording_rate_index(0)].value == 0, "every frame is a choice");
   expect(kPSRecordingRates[ps_recording_rate_index(144)].value == kPSRecordingDefaultRate,
          "an unknown rate falls back to the default");
}

void test_recording_elapsed_text() {
   expect(ps_recording_elapsed_text(0.0) == "0:00", "a new recording reads 0:00");
   expect(ps_recording_elapsed_text(7.9) == "0:07", "seconds count whole seconds");
   expect(ps_recording_elapsed_text(725.0) == "12:05", "minutes and seconds");
   expect(ps_recording_elapsed_text(3723.0) == "1:02:03", "hours once a recording passes one");
   expect(ps_recording_elapsed_text(-3.0) == "0:00", "a negative span reads 0:00");
}

void test_recording_size_text() {
   expect(ps_recording_size_text(0) == "0 MB", "nothing written reads 0 MB");
   expect(ps_recording_size_text(740000000ull) == "740 MB", "under a gigabyte reads in megabytes");
   expect(ps_recording_size_text(1260000000ull) == "1.3 GB", "a gigabyte and over reads in gigabytes");
   expect(ps_recording_size_text(61400000000ull) == "61.4 GB", "large recordings keep one decimal");
}

void test_recording_progress_text() {
   expect(ps_recording_progress_text(12.4, 0) == "Recording 0:12", "the size waits until it is measured");
   expect(ps_recording_progress_text(75.0, 1260000000ull) == "Recording 1:15, 1.3 GB",
          "the size follows once measured");
}

void test_recording_result_text() {
   std::string saved = ps_recording_result_text("Saved Recording 2026-09-29 at 16.07.31", true, 62.0,
                                                6100000000ull, 0);
   expect(saved == "Saved Recording 2026-09-29 at 16.07.31, 1:02, 6.1 GB", "a kept clip gives its length and size");

   std::string dropped = ps_recording_result_text("Saved Recording", true, 5.0, 900000000ull, 3);
   expect(dropped == "Saved Recording, 0:05, 900 MB, 3 frames dropped", "dropped frames are counted");

   std::string failed = ps_recording_result_text("Recording stopped: the disk is almost full (0.9 GB free)",
                                                 false, 30.0, 0, 0);
   expect(failed == "Recording stopped: the disk is almost full (0.9 GB free)", "a failure is told as it is");

   std::string silent = ps_recording_result_text("Saved Recording", true, 5.0, 900000000ull, 3,
                                                 "without game sound");
   expect(silent == "Saved Recording, 0:05, 900 MB, 3 frames dropped, without game sound",
          "a kept clip that asked for sound and has none says so");

   std::string failed_silent = ps_recording_result_text("Recording stopped: the encoder stopped", false, 5.0, 0,
                                                        0, "without game sound");
   expect(failed_silent == "Recording stopped: the encoder stopped", "a clip that was not kept has no notes");
}

void test_recording_sound_waits_for_the_launcher_and_roblox() {
   PSRecordingSound unanswered = ps_recording_sound(PSClipAudioState::unknown, "", 2.0);
   expect(unanswered.line == "Game sound: waiting for the PrismShade app", "the launcher has not answered yet");
   expect(unanswered.alert == nullptr && !unanswered.missing, "a new recording is given time to be answered");

   PSRecordingSound unheard = ps_recording_sound(PSClipAudioState::unknown, "", 6.0);
   expect(unheard.line == "No game sound: the PrismShade app has not answered. It records the sound while it "
                          "is open.",
          "a launcher silent for seconds is not coming");
   expect(unheard.missing && std::string(unheard.alert) == "No game sound", "the indicator says so");

   PSRecordingSound waiting = ps_recording_sound(PSClipAudioState::waiting, "Roblox has not played any sound yet",
                                                 30.0);
   expect(waiting.line == "Game sound: waiting for Roblox to play a sound", "Roblox has no sound open yet");
   expect(waiting.alert == nullptr && !waiting.missing, "waiting for Roblox needs nothing from the player");
   expect(std::string(waiting.result_note) == "without game sound", "a clip that ends waiting has no sound");

   PSRecordingSound starting = ps_recording_sound(PSClipAudioState::starting, "", 30.0);
   expect(starting.line == "Game sound: starting. The first time, macOS asks whether PrismShade may record "
                           "other apps' sound.",
          "starting says macOS may ask");
   expect(std::string(starting.alert) == "Game sound: starting", "the indicator shows a start that takes long");
}

void test_recording_sound_while_and_after_recording() {
   PSRecordingSound recording = ps_recording_sound(PSClipAudioState::recording, "", 30.0);
   expect(recording.line == "Game sound: recording", "sound is arriving");
   expect(recording.alert == nullptr && !recording.missing && recording.result_note == nullptr,
          "sound that arrives needs no word");

   std::string caution = "nothing heard so far; if Roblox is playing sound, macOS may not allow PrismShade to "
                         "record it";
   PSRecordingSound quiet = ps_recording_sound(PSClipAudioState::recording, caution, 30.0);
   expect(quiet.line == "Game sound: " + caution, "a caution while recording is shown in full");
   expect(!quiet.missing && quiet.result_note == nullptr, "quiet sound is still recorded");

   PSRecordingSound complete = ps_recording_sound(PSClipAudioState::complete, "", 30.0);
   expect(complete.line == "Game sound: recorded" && complete.result_note == nullptr, "finished sound");
}

void test_recording_sound_that_is_missing() {
   PSRecordingSound unavailable = ps_recording_sound(PSClipAudioState::unavailable,
                                                     "game sound needs macOS 14.2 or later", 1.0);
   expect(unavailable.line == "No game sound: game sound needs macOS 14.2 or later", "this Mac cannot tap sound");
   expect(unavailable.missing && std::string(unavailable.alert) == "No game sound", "shown as missing");
   expect(std::string(unavailable.result_note) == "without game sound", "and noted when the clip is saved");

   PSRecordingSound failed = ps_recording_sound(PSClipAudioState::failed, "", 30.0);
   expect(failed.line == "No game sound" && failed.missing, "a failure without a reason");
}

void test_step_buttons_stop_at_the_limit() {
   expect(ps_step_value<uint32_t>(2, 4, false, 0, 10, false) == 0,
          "an unsigned 2 stepped down by 4 stops at the minimum 0, not "
             + std::to_string(ps_step_value<uint32_t>(2, 4, false, 0, 10, false)));
   expect(ps_step_value<uint32_t>(8, 4, true, 0, 10, false) == 10, "an unsigned 8 stepped up by 4 stops at 10");
   expect(ps_step_value<int32_t>(-3, 4, false, -5, 5, false) == -5, "a signed -3 stepped down by 4 stops at -5");
   expect(ps_step_value<float>(0.5f, 1.0f, false, 0.0f, 1.0f, false) == 0.0f, "a float stops at its minimum");
}

// Ctrl lets a step pass the limits, as in ReShade, but never past what the type holds.
void test_step_buttons_with_ctrl_stop_at_the_type() {
   constexpr uint32_t kMaxUnsigned = std::numeric_limits<uint32_t>::max();
   constexpr int32_t kMinSigned = std::numeric_limits<int32_t>::min();

   expect(ps_step_value<uint32_t>(10, 4, true, 0, 10, true) == 14, "Ctrl steps an unsigned 10 up past 10 to 14");
   expect(ps_step_value<uint32_t>(2, 4, false, 0, 10, true) == 0,
          "Ctrl steps an unsigned 2 down by 4 to 0, not "
             + std::to_string(ps_step_value<uint32_t>(2, 4, false, 0, 10, true)));
   expect(ps_step_value<uint32_t>(kMaxUnsigned - 1, 4, true, 0, 10, true) == kMaxUnsigned,
          "Ctrl steps an unsigned value near its top to the top");
   expect(ps_step_value<int32_t>(kMinSigned + 1, 4, false, -5, 5, true) == kMinSigned,
          "Ctrl steps a signed value near its bottom to the bottom");
   expect(ps_step_value<float>(0.5f, 1.0f, false, 0.0f, 1.0f, true) == -0.5f, "Ctrl steps a float past its minimum");
}

std::string listed(const int *values, int count) {
   std::string text;

   for (int position = 0; position < count; position++) {
      text += (text.empty() ? "" : ",") + std::to_string(values[position]);
   }

   return text;
}

void test_held_input_is_released_once() {
   PSHeldInput held;
   PSHeldRelease release;

   held.key(546, true);
   held.key(547, true);
   held.key(547, false);
   held.button(0, true);
   held.button(1, true);
   held.button(1, false);
   held.take(release);

   std::string keys = listed(release.keys, release.key_count);
   std::string buttons = listed(release.buttons, release.button_count);
   expect(keys == "546", "the key still held is released: " + keys);
   expect(buttons == "0", "the button still held is released: " + buttons);

   held.take(release);
   expect(release.key_count == 0 && release.button_count == 0, "what was released is not released again");

   held.key(-1, true);
   held.key(kPSHeldKeys, true);
   held.button(kPSHeldButtons, true);
   held.take(release);
   expect(release.key_count == 0 && release.button_count == 0, "keys and buttons out of range are not held");
}

PSShortcutKeys unbound_shortcuts() {
   PSShortcutKeys keys;

   for (int shortcut = 0; shortcut < PS_SHORTCUT_COUNT; shortcut += 1) {
      keys.packed[shortcut] = -1;
   }

   return keys;
}

constexpr int kF8 = 0x64;
constexpr int kKeyP = 0x23;
constexpr int kShift = 2;

// The overlay key set to a letter, then that letter typed into a new preset's
// name: the overlay closed on the first keystroke and the letter never arrived.
void test_shortcuts_wait_while_a_name_is_typed() {
   PSShortcutKeys keys = unbound_shortcuts();
   keys.packed[PS_SHORTCUT_OVERLAY] = ps_shortcut_pack(kKeyP, 0);

   expect(ps_shortcut_for_press(&keys, ps_shortcut_pack(kKeyP, 0), true) == PS_SHORTCUT_NONE,
          "a shortcut fired while its letter was typed into a field");
   expect(ps_shortcut_for_press(&keys, ps_shortcut_pack(kKeyP, 0), false) == PS_SHORTCUT_OVERLAY,
          "the shortcut did not fire once nothing was being typed");
}

void test_shortcut_goes_to_the_first_key_bound_to_it() {
   PSShortcutKeys keys = unbound_shortcuts();
   keys.packed[PS_SHORTCUT_OVERLAY] = ps_shortcut_pack(kF8, 0);
   keys.packed[PS_SHORTCUT_RECORD] = ps_shortcut_pack(kF8, 0);
   keys.packed[PS_SHORTCUT_EFFECTS] = ps_shortcut_pack(kF8, kShift);

   expect(ps_shortcut_for_press(&keys, ps_shortcut_pack(kF8, 0), false) == PS_SHORTCUT_OVERLAY,
          "F8 did not reach the overlay first");
   expect(ps_shortcut_for_press(&keys, ps_shortcut_pack(kF8, kShift), false) == PS_SHORTCUT_EFFECTS,
          "Shift + F8 did not reach the effect toggle");
   expect(ps_shortcut_for_press(&keys, ps_shortcut_pack(kKeyP, 0), false) == PS_SHORTCUT_NONE,
          "a key nothing is bound to reached a shortcut");
   expect(ps_shortcut_for_press(&keys, -1, false) == PS_SHORTCUT_NONE, "no key reached a shortcut");

   PSShortcutKeys nothing = unbound_shortcuts();
   expect(ps_shortcut_for_press(&nothing, -1, false) == PS_SHORTCUT_NONE,
          "an unbound shortcut matched an unbound press");
}

// Two shortcuts on one key: the later one never responds, and Settings says so.
void test_shortcut_conflicts_name_the_silent_key() {
   PSShortcutKeys keys = unbound_shortcuts();
   keys.packed[PS_SHORTCUT_OVERLAY] = ps_shortcut_pack(kF8, 0);
   keys.packed[PS_SHORTCUT_RECORD] = ps_shortcut_pack(kF8, 0);
   keys.packed[PS_SHORTCUT_FPS] = ps_shortcut_pack(kF8, 0);
   keys.packed[PS_SHORTCUT_EFFECTS] = ps_shortcut_pack(kKeyP, 0);
   keys.packed[PS_SHORTCUT_RELOAD] = ps_shortcut_pack(kKeyP, 0);

   PSShortcutConflict conflicts[PS_SHORTCUT_COUNT];
   int count = ps_shortcut_conflicts(&keys, conflicts, PS_SHORTCUT_COUNT);

   expect(count == 3, "expected three silent shortcuts, got " + std::to_string(count));
   expect(count == 3 && conflicts[0].responds == PS_SHORTCUT_EFFECTS && conflicts[0].silent == PS_SHORTCUT_RELOAD,
          "reload did not yield to the effect toggle");
   expect(count == 3 && conflicts[1].responds == PS_SHORTCUT_OVERLAY && conflicts[1].silent == PS_SHORTCUT_FPS,
          "FPS did not yield to the overlay");
   expect(count == 3 && conflicts[2].responds == PS_SHORTCUT_OVERLAY && conflicts[2].silent == PS_SHORTCUT_RECORD,
          "record did not yield to the overlay");

   expect(ps_shortcut_conflicts(&keys, conflicts, 1) == 1, "the capacity was not honored");

   PSShortcutKeys nothing = unbound_shortcuts();
   expect(ps_shortcut_conflicts(&nothing, conflicts, PS_SHORTCUT_COUNT) == 0, "unbound shortcuts conflicted");

   expect(std::string(ps_shortcut_label(PS_SHORTCUT_RECORD)) == "Record key", "the record label changed");
   expect(std::string(ps_shortcut_label(PS_SHORTCUT_NONE)).empty(), "no shortcut has a label");
}

const char *kKnownAnchors[] = {"preset", "effects", "first_effect", "search", "switches", "rail_nav", "status", "advanced"};

bool near_value(float a, float b) {
   return a - b < 0.001f && b - a < 0.001f;
}

void test_walkthrough_steps_are_complete() {
   size_t count = ps_walkthrough_step_count();

   expect(count >= 5, "the walkthrough has enough steps to teach something");
   expect(ps_walkthrough_step(0).anchor == nullptr, "it opens on a centred welcome");
   expect(ps_walkthrough_step(count - 1).anchor == nullptr, "it closes on a centred step");

   for (size_t index = 0; index < count; index += 1) {
      const PSWalkthroughStep &step = ps_walkthrough_step(index);
      std::string label = std::string("step ") + step.id;

      expect(step.title[0] != '\0', label + " has a title");
      expect(step.text[0] != '\0', label + " has some text");

      for (size_t other = index + 1; other < count; other += 1) {
         expect(std::string(step.id) != ps_walkthrough_step(other).id, label + " has its own id");
      }

      if (step.anchor != nullptr) {
         bool known = false;

         for (const char *anchor : kKnownAnchors) {
            known |= std::string(step.anchor) == anchor;
         }

         expect(known, label + " lights an anchor the pages mark");
      }
   }

   expect(&ps_walkthrough_step(count + 5) == &ps_walkthrough_step(count - 1), "a step past the end reads as the last");
}

void test_walkthrough_names_the_overlay_key() {
   const PSWalkthroughStep &done = ps_walkthrough_step(ps_walkthrough_step_count() - 1);

   expect(ps_walkthrough_text(done, "F8").find("Press F8 to hide") == 0, "the key's name goes into the text");
   expect(ps_walkthrough_text(done, "F8").find("%KEY%") == std::string::npos, "no placeholder is left behind");
   expect(ps_walkthrough_text(done, "").find("Press the overlay key to hide") == 0,
          "a removed shortcut reads as the overlay key");
   expect(ps_walkthrough_text(done, nullptr).find("the overlay key") != std::string::npos, "so does a missing name");
   expect(ps_walkthrough_text(ps_walkthrough_step(1), "F8") == ps_walkthrough_step(1).text,
          "a step with no placeholder is unchanged");
}

void test_walkthrough_offers_itself_once() {
   expect(ps_walkthrough_should_offer(false, false, false), "a first run is offered");
   expect(!ps_walkthrough_should_offer(true, false, false), "a run that was seen before is not");
   expect(!ps_walkthrough_should_offer(false, true, false), "nor is one already offered in this run");
   expect(!ps_walkthrough_should_offer(false, false, true), "nor one that is switched off");
}

void test_walkthrough_seen_mark_is_one_file_in_the_support_folder() {
   namespace fs = std::filesystem;

   fs::path folder = fs::temp_directory_path() / ("ps_walkthrough_mark_" + std::to_string(::getpid()));
   std::error_code ignored;

   fs::remove_all(folder, ignored);

   std::string support = folder.string();

   expect(ps_walkthrough_mark_path(support) == (folder / "walkthrough-seen").string(),
          "the mark is a file named walkthrough-seen in the support folder");
   expect(ps_walkthrough_mark_path("").empty(), "no folder gives no path");
   expect(!ps_walkthrough_mark_exists(support), "nothing is marked in a folder that is not there");
   expect(!ps_walkthrough_mark_exists(""), "an empty folder name is never marked");
   expect(!ps_walkthrough_mark_write(""), "nothing is written for an empty folder name");

   expect(ps_walkthrough_mark_write(support), "the mark is written, creating the folder");
   expect(ps_walkthrough_mark_exists(support), "a written mark is found");
   expect(fs::file_size(folder / "walkthrough-seen") == 0, "the mark is an empty file");
   expect(ps_walkthrough_mark_write(support), "writing it again succeeds");
   expect(ps_walkthrough_mark_exists(support), "and it is still there");

   fs::path other = folder / "games" / "other-game";

   fs::create_directories(other);
   expect(!ps_walkthrough_mark_exists(other.string()), "a game's own folder does not see the product's mark");

   fs::remove_all(folder, ignored);
}

void test_walkthrough_moves_through_its_steps() {
   PSWalkthrough walk;
   size_t count = ps_walkthrough_step_count();

   expect(!walk.active(), "it starts idle");

   walk.next();
   expect(!walk.active() && walk.index() == 0, "next does nothing while idle");

   walk.start();
   expect(walk.active() && walk.index() == 0, "start opens the first step");

   walk.back();
   expect(walk.index() == 0, "back stops at the first step");

   walk.next();
   walk.next();
   expect(walk.index() == 2, "next moves one step each time");

   walk.back();
   expect(walk.index() == 1, "back moves one step");

   for (size_t step = walk.index(); step + 1 < count; step += 1) {
      walk.next();
   }

   expect(walk.active() && walk.index() == count - 1, "the last step is reached");
   expect(walk.take_end() == PSWalkthroughEnd::none, "it has not ended yet");

   walk.next();
   expect(!walk.active(), "next on the last step finishes");
   expect(walk.take_end() == PSWalkthroughEnd::finished, "and says it finished");
   expect(walk.take_end() == PSWalkthroughEnd::none, "once");
}

void test_walkthrough_skip_and_restart() {
   PSWalkthrough walk;

   walk.start(3);
   expect(walk.index() == 3, "start can open a given step");

   walk.skip();
   expect(!walk.active(), "skip ends it");
   expect(walk.take_end() == PSWalkthroughEnd::skipped, "and says it was skipped");

   walk.skip();
   expect(walk.take_end() == PSWalkthroughEnd::none, "skipping while idle ends nothing");

   walk.start(1000);
   expect(walk.index() == ps_walkthrough_step_count() - 1, "a step past the end opens the last step");

   walk.start();
   expect(walk.index() == 0 && walk.active(), "a replay starts from the first step");
}

void test_walk_rect_helpers() {
   PSWalkRect limit = {0.0f, 0.0f, 100.0f, 80.0f};
   PSWalkRect lit = {10.0f, 10.0f, 30.0f, 20.0f};
   PSWalkRect padded = ps_walk_pad_within(lit, 4.0f, limit);

   expect(near_value(padded.left, 6.0f) && near_value(padded.top, 6.0f) && near_value(padded.right, 34.0f) &&
             near_value(padded.bottom, 24.0f),
          "padding grows a box on every side");

   PSWalkRect edge = ps_walk_pad_within({2.0f, 2.0f, 98.0f, 78.0f}, 10.0f, limit);

   expect(near_value(edge.left, 0.0f) && near_value(edge.top, 0.0f) && near_value(edge.right, 100.0f) &&
             near_value(edge.bottom, 80.0f),
          "padding stops at the limit");

   expect(!ps_walk_has_area(ps_walk_pad_within({200.0f, 200.0f, 220.0f, 220.0f}, 4.0f, limit)),
          "a box outside the limit has no area left");

   PSWalkRect moved = ps_walk_shifted(lit, -5.0f, 7.0f);

   expect(near_value(moved.left, 5.0f) && near_value(moved.top, 17.0f) && near_value(moved.right, 25.0f) &&
             near_value(moved.bottom, 27.0f),
          "shifting moves a box without resizing it");
}

float strip_area_total(const std::array<PSWalkRect, 4> &strips) {
   float total = 0.0f;

   for (const PSWalkRect &strip : strips) {
      total += ps_walk_has_area(strip) ? ps_walk_width(strip) * ps_walk_height(strip) : 0.0f;
   }

   return total;
}

void test_walk_strips_tile_the_panel() {
   PSWalkRect panel = {0.0f, 0.0f, 600.0f, 900.0f};
   PSWalkRect cases[] = {
      {100.0f, 200.0f, 300.0f, 260.0f},
      {0.0f, 0.0f, 600.0f, 40.0f},
      {550.0f, 860.0f, 700.0f, 960.0f},
      {0.0f, 400.0f, 600.0f, 900.0f},
   };

   for (const PSWalkRect &lit : cases) {
      std::array<PSWalkRect, 4> strips = ps_walk_strips(panel, lit);
      PSWalkRect inside = ps_walk_pad_within(lit, 0.0f, panel);
      float lit_area = ps_walk_width(inside) * ps_walk_height(inside);

      expect(near_value(strip_area_total(strips) + lit_area, 600.0f * 900.0f),
             "the strips and the lit box cover the panel exactly once");
   }

   std::array<PSWalkRect, 4> none = ps_walk_strips(panel, PSWalkRect{});

   expect(near_value(strip_area_total(none), 600.0f * 900.0f) && ps_walk_has_area(none[0]),
          "with nothing lit one strip covers the panel");

   std::array<PSWalkRect, 4> outside = ps_walk_strips(panel, {700.0f, 10.0f, 800.0f, 40.0f});

   expect(near_value(strip_area_total(outside), 600.0f * 900.0f),
          "a lit box outside the panel leaves the whole panel covered");
}

void test_walk_card_goes_beside_the_window() {
   PSWalkRect panel = {0.0f, 0.0f, 570.0f, 1018.0f};
   PSWalkRect lit = {20.0f, 300.0f, 540.0f, 340.0f};
   PSWalkPlacement placed = ps_walk_place_card(&lit, 360.0f, 240.0f, panel, 1920.0f, 1018.0f);

   expect(placed.side == PSWalkSide::outside, "a card goes into the game's view beside a left-docked window");
   expect(near_value(placed.x, 570.0f + 16.0f), "it starts a gap beyond the window");
   expect(near_value(placed.y, 320.0f - 120.0f), "it is level with the lit box");

   PSWalkRect right_panel = {1350.0f, 0.0f, 1920.0f, 1018.0f};
   PSWalkRect right_lit = {1370.0f, 300.0f, 1890.0f, 340.0f};
   PSWalkPlacement mirrored = ps_walk_place_card(&right_lit, 360.0f, 240.0f, right_panel, 1920.0f, 1018.0f);

   expect(mirrored.side == PSWalkSide::outside && near_value(mirrored.x, 1350.0f - 16.0f - 360.0f),
          "a right-docked window gets the card on its left");

   PSWalkPlacement welcome = ps_walk_place_card(nullptr, 360.0f, 240.0f, panel, 1920.0f, 1018.0f);

   expect(welcome.side == PSWalkSide::outside && near_value(welcome.y, 1018.0f * 0.5f - 120.0f),
          "a card with nothing lit sits beside the window, level with the middle");
}

void test_walk_card_stays_inside_the_display() {
   PSWalkRect panel = {0.0f, 0.0f, 570.0f, 1018.0f};
   PSWalkRect top = {20.0f, 2.0f, 540.0f, 30.0f};
   PSWalkRect bottom = {20.0f, 990.0f, 540.0f, 1016.0f};

   for (const PSWalkRect *lit : {&top, &bottom}) {
      PSWalkPlacement placed = ps_walk_place_card(lit, 360.0f, 240.0f, panel, 1920.0f, 1018.0f);

      expect(placed.y >= 16.0f && placed.y + 240.0f <= 1018.0f - 16.0f, "a card near an edge is kept on the display");
   }
}

void test_walk_card_falls_back_beside_the_lit_box() {
   PSWalkRect panel = {0.0f, 0.0f, 700.0f, 700.0f};
   PSWalkRect lit = {20.0f, 300.0f, 400.0f, 340.0f};
   PSWalkPlacement placed = ps_walk_place_card(&lit, 360.0f, 240.0f, panel, 800.0f, 700.0f);

   expect(placed.side != PSWalkSide::outside && placed.side != PSWalkSide::centre,
          "with no room beside the window the card goes beside the lit box");
   expect(placed.x >= 0.0f && placed.x + 360.0f <= 800.0f && placed.y >= 0.0f && placed.y + 240.0f <= 700.0f,
          "and stays on the display");

   PSWalkRect everything = {0.0f, 0.0f, 360.0f, 240.0f};
   PSWalkPlacement stuck = ps_walk_place_card(&everything, 360.0f, 240.0f, {0.0f, 0.0f, 360.0f, 240.0f}, 360.0f, 240.0f);

   expect(stuck.side == PSWalkSide::centre, "with no room anywhere it sits in the middle");
}

int main() {
   test_empty_notice_says_why_the_list_is_empty();
   test_empty_notice_before_the_first_frame();
   test_preset_notice_names_the_files();
   test_effect_costs();
   test_lists_the_techniques_a_preset_turns_on();
   test_keeps_a_technique_turned_off_until_the_preset_changes();
   test_adds_a_technique_turned_on_later();
   test_follows_render_order();
   test_skips_techniques_people_cannot_switch();
   test_forgets_techniques_that_disappear();
   test_recording_sizes_known_or_default();
   test_recording_elapsed_text();
   test_recording_size_text();
   test_recording_progress_text();
   test_recording_result_text();
   test_recording_sound_waits_for_the_launcher_and_roblox();
   test_recording_sound_while_and_after_recording();
   test_recording_sound_that_is_missing();
   test_step_buttons_stop_at_the_limit();
   test_step_buttons_with_ctrl_stop_at_the_type();
   test_held_input_is_released_once();
   test_shortcuts_wait_while_a_name_is_typed();
   test_shortcut_goes_to_the_first_key_bound_to_it();
   test_shortcut_conflicts_name_the_silent_key();
   test_walkthrough_steps_are_complete();
   test_walkthrough_names_the_overlay_key();
   test_walkthrough_offers_itself_once();
   test_walkthrough_seen_mark_is_one_file_in_the_support_folder();
   test_walkthrough_moves_through_its_steps();
   test_walkthrough_skip_and_restart();
   test_walk_rect_helpers();
   test_walk_strips_tile_the_panel();
   test_walk_card_goes_beside_the_window();
   test_walk_card_stays_inside_the_display();
   test_walk_card_falls_back_beside_the_lit_box();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d overlay unit test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("Overlay unit tests passed\n");

   return 0;
}
