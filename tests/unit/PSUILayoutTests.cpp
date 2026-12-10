#include <cfloat>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "PSAttribution.h"
#include "PSMaterialTheme.h"
#include "PSMaterialWidgets.h"
#include "PSOverlayPrefs.h"
#include "PSOverlayShell.h"
#include "PSOverlayTheme.h"
#include "PSOverlayWalkthrough.h"
#include "PSReShadeWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"

// Overlay layout that settles or doesn't, run through a real ImGui context with
// no renderer: frames are begun and ended, and window sizes are read back.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

constexpr int kFrames = 120;
constexpr const char *kConfirm = "Reset all to default";

class HeadlessImGui {
 public:
   HeadlessImGui() {
      ImGui::CreateContext();

      ImGuiIO &io = ImGui::GetIO();

      io.IniFilename = nullptr;
      io.DisplaySize = ImVec2(1600.0f, 1000.0f);
      io.DeltaTime = 1.0f / 60.0f;
      io.Fonts->AddFontDefault();

      unsigned char *pixels = nullptr;
      int width = 0;
      int height = 0;
      io.Fonts->GetTexDataAsRGBA32(&pixels, &width, &height);
   }

   ~HeadlessImGui() { ImGui::DestroyContext(); }

   HeadlessImGui(const HeadlessImGui &) = delete;
   HeadlessImGui &operator=(const HeadlessImGui &) = delete;
};

PSOverlayPrefs prefs_with(float spacing_scale) {
   PSOverlayPrefs prefs;

   std::memset(&prefs, 0, sizeof(prefs));
   prefs.global_alpha = 1.0f;
   prefs.window_opacity = 1.0f;
   prefs.spacing_scale = spacing_scale;

   return prefs;
}

// The widths the confirmation popup of a Reset button takes on, frame by frame.
std::vector<float> confirm_popup_widths(float font_scale, float spacing_scale) {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(spacing_scale);
   std::vector<float> widths;

   ps_theme_apply(&prefs, font_scale);

   for (int frame = 0; frame < kFrames; frame++) {
      ImGui::NewFrame();
      ImGui::SetNextWindowPos(ImVec2(100.0f, 100.0f));
      ImGui::SetNextWindowSize(ImVec2(600.0f, 400.0f));
      ImGui::Begin("host");

      if (frame == 1) {
         ImGui::OpenPopup(kConfirm);
      }

      rs_confirm_button(kConfirm, ImGui::GetContentRegionAvail().x, "Return every parameter to its default?");
      ImGui::End();

      ImGuiContext &context = *ImGui::GetCurrentContext();

      if (context.OpenPopupStack.Size > 0 && context.OpenPopupStack[0].Window != nullptr) {
         widths.push_back(context.OpenPopupStack[0].Window->Size.x);
      }

      ImGui::EndFrame();
   }

   return widths;
}

void test_a_confirm_popup_settles_at_every_scale() {
   const float font_scales[] = {0.85f, 1.0f, 1.1f, 1.154f, 1.25f, 1.3f, 1.5f, 1.7f, 2.0f, 2.3f};
   const float spacing_scales[] = {0.5f, 1.0f, 1.15f, 1.5f, 2.0f};

   for (float font_scale : font_scales) {
      for (float spacing_scale : spacing_scales) {
         std::vector<float> widths = confirm_popup_widths(font_scale, spacing_scale);
         char what[160];

         std::snprintf(what, sizeof(what), "the Yes/No popup opens (font scale %.3f, spacing %.2f)",
                       (double)font_scale, (double)spacing_scale);
         expect(widths.size() > 40, what);

         if (widths.size() <= 40) {
            continue;
         }

         float early = widths[20];
         float late = widths.back();

         std::snprintf(what, sizeof(what),
                       "the Yes/No popup stops growing (font scale %.3f, spacing %.2f): %.0f px at frame 20, %.0f px "
                       "at the end",
                       (double)font_scale, (double)spacing_scale, (double)early, (double)late);
         expect(late <= early + 0.5f, what);
      }
   }
}


bool mentions(const std::string &text, const char *part) {
   return text.find(part) != std::string::npos;
}

void test_the_status_chip_tells_what_the_engine_is_doing() {
   PSShellEngine engine;
   engine.started = true;
   engine.effects_enabled = true;
   engine.enabled_count = 3;

   PSShellStatus running = ps_shell_engine_status(engine);
   expect(running.light == PSShellLight::on && running.label == "Engine on" && running.detail == "3 effects on",
          "a started engine with effects on says so and counts them");

   engine.enabled_count = 1;
   expect(ps_shell_engine_status(engine).detail == "1 effect on", "one effect is not plural");

   engine.enabled_count = 0;
   expect(ps_shell_engine_status(engine).detail == "No effects on", "an engine with nothing on says that");

   engine.enabled_count = 2;
   engine.bypass_reason = "no scene";
   PSShellStatus waiting = ps_shell_engine_status(engine);
   expect(waiting.light == PSShellLight::idle && mentions(waiting.tooltip, "no scene"),
          "effects that are on but not drawing are standing by, with the engine's reason");

   engine.bypass_reason.clear();
   engine.compiling_count = 12;
   PSShellStatus loading = ps_shell_engine_status(engine);
   expect(loading.light == PSShellLight::loading && loading.detail == "12 to go", "loading effects count what is left");

   engine.effects_enabled = false;
   expect(ps_shell_engine_status(engine).light == PSShellLight::off, "switched off is off, even while loading");

   PSShellEngine fresh;
   expect(ps_shell_engine_status(fresh).label == "Starting", "before the first frame the engine is starting");

   engine.effects_enabled = true;
   engine.recording = true;
   expect(ps_shell_engine_status(engine).label == "Recording", "a recording shows as recording");

   engine.faulted = true;
   expect(ps_shell_engine_status(engine).light == PSShellLight::fault, "a GPU fault outranks everything else");
}

void test_the_tone_recolours_only_the_default_and_dark_styles() {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(1.0f);

   prefs.style_index = PS_STYLE_DEFAULT;
   prefs.shell_tone = PS_SHELL_TONE_MIDNIGHT;
   ps_theme_apply(&prefs, 1.0f);

   PSShellSurface midnight = ps_shell_surface(prefs);
   expect(midnight.recolours_window && midnight.window.z > midnight.window.x, "midnight is tinted blue on the Default style");

   prefs.shell_tone = PS_SHELL_TONE_BLACK;
   PSShellSurface black = ps_shell_surface(prefs);
   expect(black.window.x < midnight.window.x && black.window.z < midnight.window.z, "black is darker than midnight");

   prefs.window_opacity = 0.5f;
   expect(ps_shell_surface(prefs).window.w == 0.5f, "the window opacity is the window's alpha");

   prefs.window_opacity = 1.0f;
   expect(black.sidebar.x < black.window.x && black.card.x > black.window.x,
          "the sidebar sits darker than the window and the cards lighter");

   prefs.style_index = PS_STYLE_LIGHT;
   ps_theme_apply(&prefs, 1.0f);

   PSShellSurface light = ps_shell_surface(prefs);
   expect(!light.recolours_window && light.window.x > 0.5f, "a light style keeps its own window colour whatever the tone");
   expect(light.card.x < light.window.x, "cards step darker on a light window");
}

struct ShellMeasure {
   float card_height = 0.0f;
   float card_bottom = 0.0f;
   float last_row_bottom = 0.0f;
   int flips = 0;
   bool value = false;
};

// Draws the shell's pieces in a host window, clicks the second switch once, and reports where the
// card and its last row ended.
ShellMeasure measure_shell(float font_scale, float spacing_scale, int style_index) {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(spacing_scale);
   ShellMeasure measure;
   bool first = false;
   bool second = false;
   ImVec2 second_centre = ImVec2(0.0f, 0.0f);

   prefs.style_index = style_index;
   prefs.material_dark = true;
   ps_theme_apply(&prefs, font_scale);

   for (int frame = 0; frame < 40; frame++) {
      ImGui::NewFrame();

      {
         PSShellStyleScope scope(prefs);
         ImGui::SetNextWindowPos(ImVec2(0.0f, 0.0f));
         ImGui::SetNextWindowSize(ImVec2(520.0f, 700.0f));
         ImGui::Begin("host", nullptr, ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);

         ps_shell_brand(false);
         ps_shell_nav_button("##nav", "Home", PSShellIcon::home, true, false);

         PSShellStatus status;
         status.label = "Engine on";
         status.detail = "2 effects on";
         ps_shell_status_chip(status, false);
         ps_shell_header("Home", "Your effect chain: switch effects on and change their settings.");

         if (ps_shell_card_begin("##card", ImVec2(-FLT_MIN, 0.0f))) {
            ps_shell_switch_row("##first", "Effects on", "", &first);
            ps_shell_switch_row("##second", "Effects over UI", "Menus and the HUD get them too", &second);

            if (second != measure.value) {
               measure.flips += 1;
               measure.value = second;
            }

            ImVec2 row_minimum = ImGui::GetItemRectMin();
            ImVec2 row_maximum = ImGui::GetItemRectMax();

            second_centre = ImVec2((row_minimum.x + row_maximum.x) * 0.5f, (row_minimum.y + row_maximum.y) * 0.5f);
            measure.last_row_bottom = row_maximum.y;
         }

         ps_shell_card_end();
         measure.card_height = ImGui::GetItemRectSize().y;
         measure.card_bottom = ImGui::GetItemRectMax().y;

         ImGui::End();
      }

      ImGuiIO &io = ImGui::GetIO();

      if (frame == 20) {
         io.AddMousePosEvent(second_centre.x, second_centre.y);
      } else if (frame == 22) {
         io.AddMouseButtonEvent(0, true);
      } else if (frame == 24) {
         io.AddMouseButtonEvent(0, false);
      }

      ImGui::EndFrame();
   }

   return measure;
}

void test_the_shell_settles_and_its_switches_flip_once() {
   const float font_scales[] = {0.85f, 1.0f, 1.154f, 1.5f, 2.0f};
   const float spacing_scales[] = {0.5f, 1.0f, 2.0f};
   const int styles[] = {PS_STYLE_DEFAULT, PS_STYLE_MATERIAL};

   for (int style : styles) {
      for (float font_scale : font_scales) {
         for (float spacing_scale : spacing_scales) {
            ShellMeasure measure = measure_shell(font_scale, spacing_scale, style);
            char what[200];

            std::snprintf(what, sizeof(what),
                          "a click flips a switch once (style %d, font scale %.3f, spacing %.2f): %d flips", style,
                          (double)font_scale, (double)spacing_scale, measure.flips);
            expect(measure.flips == 1 && measure.value, what);

            std::snprintf(what, sizeof(what), "the card fits its rows (style %d, font scale %.3f, spacing %.2f)",
                          style, (double)font_scale, (double)spacing_scale);
            expect(measure.card_height > 0.0f && measure.last_row_bottom <= measure.card_bottom, what);
         }
      }
   }
}

struct WidgetRun {
   int checkbox_flips = 0;
   int button_presses = 0;
   float slider_value = 0.0f;
   bool checked = false;
   float button_height = 0.0f;
   float frame_height = 0.0f;
};

// Draws a checkbox, a button and a slider in a host window and clicks each once: the checkbox and the
// button at their centres, the slider two fifths of the way along its frame (the Material slider keeps its
// right end for the value, so that is well inside the track under both styles).
WidgetRun run_material_widgets(int style_index, float font_scale) {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(1.0f);
   WidgetRun run;
   float slider = 0.0f;
   ImVec2 checkbox_at = ImVec2(0.0f, 0.0f);
   ImVec2 button_at = ImVec2(0.0f, 0.0f);
   ImVec2 slider_at = ImVec2(0.0f, 0.0f);

   prefs.style_index = style_index;
   prefs.material_dark = true;
   ps_theme_apply(&prefs, font_scale);

   for (int frame = 0; frame < 60; frame++) {
      ImGui::NewFrame();
      ImGui::SetNextWindowPos(ImVec2(0.0f, 0.0f));
      ImGui::SetNextWindowSize(ImVec2(520.0f, 400.0f));
      ImGui::Begin("host", nullptr, ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);

      bool before = run.checked;

      ps_md_checkbox("Check", &run.checked);
      ImVec2 check_minimum = ImGui::GetItemRectMin();
      checkbox_at = ImVec2(check_minimum.x + ImGui::GetFrameHeight() * 0.5f, check_minimum.y + ImGui::GetFrameHeight() * 0.5f);
      run.checkbox_flips += run.checked != before ? 1 : 0;

      run.button_presses += ps_md_button("Press") ? 1 : 0;
      ImVec2 button_minimum = ImGui::GetItemRectMin();
      ImVec2 button_maximum = ImGui::GetItemRectMax();
      button_at = ImVec2((button_minimum.x + button_maximum.x) * 0.5f, (button_minimum.y + button_maximum.y) * 0.5f);
      run.button_height = button_maximum.y - button_minimum.y;
      run.frame_height = ImGui::GetFrameHeight();

      ImGui::SetNextItemWidth(300.0f);
      ps_md_slider_float("##slider", &slider, 0.0f, 1.0f, "%.2f");
      ImVec2 slider_minimum = ImGui::GetItemRectMin();
      ImVec2 slider_maximum = ImGui::GetItemRectMax();
      slider_at = ImVec2(slider_minimum.x + (slider_maximum.x - slider_minimum.x) * 0.4f,
                         (slider_minimum.y + slider_maximum.y) * 0.5f);
      run.slider_value = slider;

      ImGui::End();

      ImGuiIO &io = ImGui::GetIO();
      const ImVec2 targets[3] = {checkbox_at, button_at, slider_at};

      for (int index = 0; index < 3; index++) {
         int start = 8 + 12 * index;

         if (frame == start) {
            io.AddMousePosEvent(targets[index].x, targets[index].y);
         } else if (frame == start + 2) {
            io.AddMouseButtonEvent(0, true);
         } else if (frame == start + 4) {
            io.AddMouseButtonEvent(0, false);
         }
      }

      ImGui::EndFrame();
   }

   return run;
}

void test_the_material_widgets_respond_like_the_ones_they_stand_for() {
   const int styles[] = {PS_STYLE_DEFAULT, PS_STYLE_MATERIAL};
   const float font_scales[] = {1.0f, 1.5f};

   for (int style : styles) {
      for (float font_scale : font_scales) {
         WidgetRun run = run_material_widgets(style, font_scale);
         char what[200];

         std::snprintf(what, sizeof(what), "a click flips the checkbox once (style %d, scale %.2f): %d flips", style,
                       (double)font_scale, run.checkbox_flips);
         expect(run.checkbox_flips == 1 && run.checked, what);

         std::snprintf(what, sizeof(what), "a click presses the button once (style %d, scale %.2f): %d presses", style,
                       (double)font_scale, run.button_presses);
         expect(run.button_presses == 1, what);

         std::snprintf(what, sizeof(what), "a click two fifths along the slider sets a value inside its range (style %d, scale %.2f): %.3f",
                       style, (double)font_scale, (double)run.slider_value);
         expect(run.slider_value > 0.25f && run.slider_value < 0.95f, what);

         std::snprintf(what, sizeof(what), "a button is a frame tall (style %d, scale %.2f): %.1f against %.1f", style,
                       (double)font_scale, (double)run.button_height, (double)run.frame_height);
         expect(std::fabs(run.button_height - run.frame_height) < 0.5f, what);
      }
   }
}

// A button as wide as it is tall, with a label wider than the room its padding leaves, is where ImGui puts the
// label at the left padding edge instead of the middle. The horizontal centre of the label's glyphs is read
// back from the last quad the button drew.
float label_centre_offset(const char *label, float font_scale) {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(1.0f);
   float offset = 1000.0f;

   prefs.style_index = PS_STYLE_MATERIAL;
   prefs.material_dark = true;
   ps_theme_apply(&prefs, font_scale);

   for (int frame = 0; frame < 3; frame++) {
      ImGui::NewFrame();
      ImGui::SetNextWindowPos(ImVec2(0.0f, 0.0f));
      ImGui::SetNextWindowSize(ImVec2(520.0f, 400.0f));
      ImGui::Begin("host", nullptr, ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);

      float side = ImGui::GetFrameHeight();

      ps_md_button(label, ImVec2(side, side));

      ImVec2 minimum = ImGui::GetItemRectMin();
      ImVec2 maximum = ImGui::GetItemRectMax();
      ImDrawList *draw = ImGui::GetWindowDrawList();
      int count = draw->VtxBuffer.Size;

      if (count >= 4) {
         float left = FLT_MAX;
         float right = -FLT_MAX;

         for (int index = count - 4; index < count; index++) {
            left = std::fmin(left, draw->VtxBuffer[index].pos.x);
            right = std::fmax(right, draw->VtxBuffer[index].pos.x);
         }

         offset = (left + right) * 0.5f - (minimum.x + maximum.x) * 0.5f;
      }

      ImGui::End();
      ImGui::EndFrame();
   }

   return offset;
}

void test_a_narrow_button_keeps_its_label_centred() {
   const float font_scales[] = {1.0f, 1.5f, 2.0f};

   for (float font_scale : font_scales) {
      float offset = label_centre_offset("W", font_scale);
      char what[200];

      std::snprintf(what, sizeof(what),
                    "the label of a square button sits in its middle (scale %.2f): %.2f px off", (double)font_scale,
                    (double)offset);
      expect(std::fabs(offset) < 1.5f, what);
   }
}

void test_text_that_does_not_fit_ends_in_an_ellipsis() {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(1.0f);

   prefs.style_index = PS_STYLE_MATERIAL;
   ps_theme_apply(&prefs, 1.0f);

   ImGui::NewFrame();
   ImGui::Begin("host");

   std::string name = "preview-preset-with-a-long-name";
   float width = ImGui::CalcTextSize(name.c_str()).x * 0.5f;
   std::string fitted = ps_md_fit_text(name, width);

   expect(ImGui::CalcTextSize(fitted.c_str()).x <= width, "a cut name fits the room it was given: " + fitted);
   expect(fitted.size() < name.size() + 3 && fitted != name, "a name wider than its room is cut: " + fitted);
   expect(fitted.compare(0, 4, "prev") == 0, "the cut keeps the start of the name: " + fitted);

   bool has_dots = fitted.size() >= 3 && fitted.compare(fitted.size() - 3, 3, "...") == 0;
   bool has_ellipsis = fitted.size() >= 3 && fitted.compare(fitted.size() - 3, 3, "\xE2\x80\xA6") == 0;

   expect(has_dots || has_ellipsis, "a cut name ends in an ellipsis: " + fitted);
   expect(ps_md_fit_text("short", 1000.0f) == "short", "a name that fits is left alone");

   // A cut never splits a multi-byte character: the text before the ellipsis is still valid UTF-8.
   std::string accents = "\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9";
   std::string cut_accents = ps_md_fit_text(accents, ImGui::CalcTextSize("ab").x);
   std::string kept = cut_accents.substr(0, cut_accents.find_first_of(".\xE2"));
   bool is_whole = kept.size() % 2 == 0;

   expect(is_whole, "a cut keeps whole characters");

   ImGui::End();
   ImGui::EndFrame();
}

void test_the_material_style_gives_the_shell_tonal_surfaces() {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(1.0f);

   prefs.style_index = PS_STYLE_MATERIAL;
   prefs.material_dark = true;
   prefs.window_opacity = 0.5f;
   ps_theme_apply(&prefs, 1.0f);

   PSShellSurface dark = ps_shell_surface(prefs);
   expect(!dark.recolours_window, "the Material style keeps its own window colour whatever the tone");
   expect(dark.window.w == 0.5f && dark.sidebar.w == 0.5f && dark.card.w == 0.5f, "the window opacity reaches every surface");
   expect(dark.card.x > dark.window.x, "a card is a step lighter than the window in the dark scheme");
   expect(dark.frame.x > dark.card.x, "a field is lighter again than the card it sits in");

   prefs.material_dark = false;
   ps_theme_apply(&prefs, 1.0f);

   PSShellSurface light = ps_shell_surface(prefs);
   expect(light.window.x > 0.9f, "the light scheme's window is near white");
   expect(light.card.x < light.window.x, "a card is a step darker than the window in the light scheme");

   prefs.style_index = PS_STYLE_DEFAULT;
   ps_theme_apply(&prefs, 1.0f);
   expect(!ps_material_active(), "choosing another style turns the Material look off again");
}

}  // namespace

// A stand-in for the overlay window: three buttons in a panel on one side of the display, the middle
// one marked as the anchor of the preset step and of the switches step. The walkthrough is drawn
// after the panel, as the overlay does.
class WalkScene {
 public:
   WalkScene(bool docked_right) {
      ImGuiIO &io = ImGui::GetIO();

      io.ConfigInputTrickleEventQueue = false;
      ps_theme_apply(&prefs_, 1.0f);
      panel_position_ = ImVec2(docked_right ? io.DisplaySize.x - panel_size_.x : 0.0f, 0.0f);
   }

   void frame(ImVec2 mouse, bool mouse_down) {
      ImGuiIO &io = ImGui::GetIO();

      io.AddMousePosEvent(mouse.x, mouse.y);
      io.AddMouseButtonEvent(0, mouse_down);

      ImGui::NewFrame();
      ImGui::SetNextWindowPos(panel_position_);
      ImGui::SetNextWindowSize(panel_size_);
      ImGui::Begin("panel", nullptr,
                   ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoSavedSettings);

      if (ImGui::Button("above", ImVec2(200.0f, 30.0f))) {
         clicked_above += 1;
      }

      above_ = centre_of_last_item();
      ImGui::Dummy(ImVec2(0.0f, 40.0f));

      if (ImGui::Button("lit", ImVec2(200.0f, 30.0f))) {
         clicked_lit += 1;
      }

      lit_ = centre_of_last_item();

      if (mark_lit) {
         ps_walkthrough_mark_item("preset");
         ps_walkthrough_mark_item("switches");
      }

      ImGui::Dummy(ImVec2(0.0f, 40.0f));

      if (ImGui::Button("below", ImVec2(200.0f, 30.0f))) {
         clicked_below += 1;
      }

      below_ = centre_of_last_item();
      ImGui::End();

      PSWalkthroughFrame walk;

      walk.panel_position = panel_position_;
      walk.panel_size = panel_size_;
      walk.prefs = &prefs_;
      walk.overlay_key_name = "F8";

      PSWalkthroughEnd ended = ps_walkthrough_draw(walk);

      if (ended != PSWalkthroughEnd::none) {
         end = ended;
      }

      ImGui::EndFrame();
   }

   void settle(ImVec2 mouse, int frames) {
      for (int count = 0; count < frames; count++) {
         frame(mouse, false);
      }
   }

   // A key down for one frame and up for the next, with the mouse away from every control.
   void press(ImGuiKey key) {
      ImGuiIO &io = ImGui::GetIO();
      ImVec2 away(900.0f, 500.0f);

      io.AddKeyEvent(key, true);
      frame(away, false);
      io.AddKeyEvent(key, false);
      frame(away, false);
      frame(away, false);
   }

   void click(ImVec2 at) {
      settle(at, 3);
      frame(at, true);
      frame(at, true);
      frame(at, false);
      frame(at, false);
   }

   ImVec2 above() const { return above_; }
   ImVec2 lit() const { return lit_; }
   ImVec2 below() const { return below_; }
   ImVec2 panel_size() const { return panel_size_; }
   ImVec2 panel_position() const { return panel_position_; }

   int clicked_above = 0;
   int clicked_lit = 0;
   int clicked_below = 0;
   bool mark_lit = true;
   PSWalkthroughEnd end = PSWalkthroughEnd::none;

 private:
   static ImVec2 centre_of_last_item() {
      ImVec2 low = ImGui::GetItemRectMin();
      ImVec2 high = ImGui::GetItemRectMax();

      return ImVec2((low.x + high.x) * 0.5f, (low.y + high.y) * 0.5f);
   }

   PSOverlayPrefs prefs_ = prefs_with(1.0f);
   ImVec2 panel_size_ = ImVec2(420.0f, 600.0f);
   ImVec2 panel_position_ = ImVec2(0.0f, 0.0f);
   ImVec2 above_;
   ImVec2 lit_;
   ImVec2 below_;
};

struct CardRect {
   bool found = false;
   ImVec2 position;
   ImVec2 size;
};

CardRect card_rect() {
   CardRect card;
   ImGuiWindow *window = ImGui::FindWindowByName("##wt_card");

   if (window != nullptr) {
      card.found = true;
      card.position = window->Pos;
      card.size = window->Size;
   }

   return card;
}

// The card's Next and Skip buttons sit on its last line, at the right and left edge of its content.
ImVec2 card_button(const CardRect &card, bool next) {
   float font = ImGui::GetFontSize();
   float y = card.position.y + card.size.y - font * 0.9f - ImGui::GetFrameHeight() * 0.5f;
   float x = next ? card.position.x + card.size.x - font - font * 1.5f : card.position.x + font + font * 1.5f;

   return ImVec2(x, y);
}

void test_the_walkthrough_blocks_the_panel_except_the_lit_box() {
   HeadlessImGui imgui;
   WalkScene scene(false);

   // Without a walkthrough every button takes a click.
   ps_walkthrough_reset();
   scene.settle(ImVec2(900.0f, 500.0f), 3);
   scene.click(scene.above());
   scene.click(scene.lit());
   scene.click(scene.below());
   expect(scene.clicked_above == 1 && scene.clicked_lit == 1 && scene.clicked_below == 1,
          "with no walkthrough running, all three buttons take a click");

   // The preset step lights the middle button and leaves it usable.
   scene.clicked_above = scene.clicked_lit = scene.clicked_below = 0;
   ps_walkthrough_start(1);
   scene.settle(ImVec2(900.0f, 500.0f), 3);
   scene.click(scene.above());
   scene.click(scene.lit());
   scene.click(scene.below());
   expect(scene.clicked_lit == 1, "the lit button takes a click while a step lets the person try it");
   expect(scene.clicked_above == 0, "the button above the lit box is blocked");
   expect(scene.clicked_below == 0, "the button below the lit box is blocked");

   // The switches step lights the same button but does not let it be pressed.
   scene.clicked_above = scene.clicked_lit = scene.clicked_below = 0;
   ps_walkthrough_start(5);
   scene.settle(ImVec2(900.0f, 500.0f), 3);
   scene.click(scene.lit());
   expect(scene.clicked_lit == 0, "a lit box the step only shows takes no click");

   ps_walkthrough_reset();
}

void test_the_walkthrough_forgets_a_mark_that_is_no_longer_drawn() {
   HeadlessImGui imgui;
   WalkScene scene(false);

   ps_walkthrough_reset();
   ps_walkthrough_start(1);
   scene.settle(ImVec2(900.0f, 500.0f), 5);
   scene.click(scene.lit());
   expect(scene.clicked_lit == 1, "the preset step lights the marked button");

   // The page that drew the mark is gone: after a few frames nothing is lit, so the whole panel is held.
   scene.clicked_lit = 0;
   scene.mark_lit = false;
   scene.settle(ImVec2(900.0f, 500.0f), 40);
   scene.click(scene.lit());
   expect(scene.clicked_lit == 0, "a mark that is not repeated stops lighting its box");

   CardRect card = card_rect();

   expect(card.found, "the card is still drawn when its anchor is missing");
   expect(card.position.x >= scene.panel_position().x + scene.panel_size().x,
          "with nothing lit the card sits beside the panel, not over it");

   ps_walkthrough_reset();
}

void test_next_and_skip_move_and_end_the_walkthrough() {
   HeadlessImGui imgui;
   WalkScene scene(false);
   size_t count = ps_walkthrough_step_count();

   ps_walkthrough_reset();
   ps_walkthrough_start(0);
   scene.settle(ImVec2(900.0f, 500.0f), 5);

   for (size_t step = 0; step + 1 < count; step++) {
      expect(ps_walkthrough_step_index() == step, "the walkthrough is on the expected step");
      scene.click(card_button(card_rect(), true));
      scene.settle(ImVec2(900.0f, 500.0f), 3);
   }

   expect(ps_walkthrough_step_index() == count - 1, "Next reaches the last step");
   expect(scene.end == PSWalkthroughEnd::none, "the walkthrough has not ended before Finish");

   scene.click(card_button(card_rect(), true));
   expect(scene.end == PSWalkthroughEnd::finished, "Finish ends the walkthrough as finished");
   expect(!ps_walkthrough_active(), "the walkthrough is no longer active after Finish");

   scene.settle(ImVec2(900.0f, 500.0f), 3);
   expect(!card_rect().found || card_rect().position.x < -1000.0f || !ps_walkthrough_active(),
          "no walkthrough is drawn after Finish");

   scene.end = PSWalkthroughEnd::none;
   ps_walkthrough_start(2);
   scene.settle(ImVec2(900.0f, 500.0f), 5);
   scene.click(card_button(card_rect(), false));
   expect(scene.end == PSWalkthroughEnd::skipped, "Skip tour ends the walkthrough as skipped");
   expect(!ps_walkthrough_active(), "the walkthrough is no longer active after Skip");

   ps_walkthrough_reset();
}

void test_arrow_keys_enter_and_escape_drive_the_walkthrough() {
   HeadlessImGui imgui;
   WalkScene scene(false);
   size_t count = ps_walkthrough_step_count();

   ps_walkthrough_reset();
   ps_walkthrough_start(0);
   scene.settle(ImVec2(900.0f, 500.0f), 5);

   scene.press(ImGuiKey_RightArrow);
   expect(ps_walkthrough_step_index() == 1, "the right arrow goes to the next step");
   scene.press(ImGuiKey_Enter);
   expect(ps_walkthrough_step_index() == 2, "Enter goes to the next step");
   scene.press(ImGuiKey_KeypadEnter);
   expect(ps_walkthrough_step_index() == 3, "the keypad Enter goes to the next step");
   scene.press(ImGuiKey_LeftArrow);
   expect(ps_walkthrough_step_index() == 2, "the left arrow goes back a step");

   ps_walkthrough_start(0);
   scene.settle(ImVec2(900.0f, 500.0f), 3);
   scene.press(ImGuiKey_LeftArrow);
   expect(ps_walkthrough_step_index() == 0, "the left arrow stays on the first step");

   ps_walkthrough_start(count - 1);
   scene.settle(ImVec2(900.0f, 500.0f), 3);
   scene.end = PSWalkthroughEnd::none;
   scene.press(ImGuiKey_RightArrow);
   expect(scene.end == PSWalkthroughEnd::finished, "the right arrow on the last step finishes the walkthrough");

   ps_walkthrough_start(2);
   scene.settle(ImVec2(900.0f, 500.0f), 3);
   scene.end = PSWalkthroughEnd::none;
   scene.press(ImGuiKey_Escape);
   expect(scene.end == PSWalkthroughEnd::skipped, "Escape skips the walkthrough");
   expect(!ps_walkthrough_active(), "the walkthrough is over after Escape");

   // With the walkthrough over the keys do nothing to it.
   scene.press(ImGuiKey_RightArrow);
   expect(!ps_walkthrough_active(), "a key does not restart a walkthrough that ended");

   // A control being used keeps its keys: hold the lit button down, press a key, let go.
   ps_walkthrough_start(1);
   scene.settle(ImVec2(900.0f, 500.0f), 5);

   ImGuiIO &io = ImGui::GetIO();
   ImVec2 lit = scene.lit();

   scene.frame(lit, true);
   scene.frame(lit, true);
   io.AddKeyEvent(ImGuiKey_RightArrow, true);
   scene.frame(lit, true);
   io.AddKeyEvent(ImGuiKey_RightArrow, false);
   scene.frame(lit, true);
   expect(ps_walkthrough_step_index() == 1, "an arrow key does not move the walkthrough while a control is held");
   scene.frame(lit, false);
   scene.frame(lit, false);
   scene.press(ImGuiKey_RightArrow);
   expect(ps_walkthrough_step_index() == 2, "the arrow key works again once the control is released");

   ps_walkthrough_reset();
}

void test_the_card_stays_on_the_display_at_every_step() {
   for (int docked_right = 0; docked_right < 2; docked_right++) {
      HeadlessImGui imgui;
      WalkScene scene(docked_right == 1);
      ImGuiIO &io = ImGui::GetIO();

      for (size_t step = 0; step < ps_walkthrough_step_count(); step++) {
         ps_walkthrough_reset();
         ps_walkthrough_start(step);
         scene.settle(ImVec2(800.0f, 500.0f), 6);

         CardRect card = card_rect();
         char what[160];

         std::snprintf(what, sizeof(what), "the card is drawn at step %zu (docked right %d)", step + 1, docked_right);
         expect(card.found, what);

         if (!card.found) {
            continue;
         }

         bool inside = card.position.x >= 0.0f && card.position.y >= 0.0f &&
                       card.position.x + card.size.x <= io.DisplaySize.x + 0.5f &&
                       card.position.y + card.size.y <= io.DisplaySize.y + 0.5f;

         std::snprintf(what, sizeof(what), "the card is inside the display at step %zu (docked right %d)", step + 1,
                       docked_right);
         expect(inside, what);
      }
   }

   ps_walkthrough_reset();
}

struct AttributionDrawn {
   bool inside = false;
   float page_height = 0.0f;
   float line_height = 0.0f;
};

// A window the way the overlay lays one out: a page child that leaves room below it, then the line.
AttributionDrawn draw_attribution_in_window(float width, float font_scale) {
   HeadlessImGui imgui;
   PSOverlayPrefs prefs = prefs_with(1.0f);
   AttributionDrawn drawn;

   ps_theme_apply(&prefs, font_scale);

   for (int frame = 0; frame < 4; frame++) {
      ImGui::NewFrame();
      ImGui::SetNextWindowPos(ImVec2(50.0f, 50.0f));
      ImGui::SetNextWindowSize(ImVec2(width, 500.0f));
      ImGui::Begin("host", nullptr, ImGuiWindowFlags_NoSavedSettings);

      float reserved = ps_attribution_height(ImGui::GetContentRegionAvail().x);

      if (ImGui::BeginChild("##page", ImVec2(0.0f, -reserved), ImGuiChildFlags_None)) {
         drawn.page_height = ImGui::GetWindowHeight();
      }

      ImGui::EndChild();
      ps_attribution_draw();

      ImGuiWindow *window = ImGui::GetCurrentWindow();

      drawn.line_height = ImGui::GetItemRectSize().y;
      drawn.inside = ImGui::GetItemRectMax().y <= window->InnerRect.Max.y + 0.5f
         && ImGui::GetItemRectMin().x >= window->InnerRect.Min.x - 0.5f
         && ImGui::GetItemRectMax().x <= window->InnerRect.Max.x + 0.5f;
      ImGui::End();
      ImGui::EndFrame();
   }

   return drawn;
}

void test_the_attribution_line_names_the_people_and_the_address() {
   expect(std::strcmp(ps_attribution_line(), "Created and maintained by the people at discord.gg/prismshade.") == 0,
          "the attribution line reads as agreed");
}

void test_the_attribution_line_fits_under_the_page_at_every_width_and_scale() {
   const float widths[] = {180.0f, 330.0f, 450.0f, 700.0f, 1200.0f};
   const float font_scales[] = {0.85f, 1.0f, 1.3f, 2.0f};

   for (float width : widths) {
      for (float font_scale : font_scales) {
         AttributionDrawn drawn = draw_attribution_in_window(width, font_scale);
         char what[160];

         std::snprintf(what, sizeof(what), "the attribution line stays inside the window (width %.0f, font scale %.2f)",
                       (double)width, (double)font_scale);
         expect(drawn.inside, what);
         std::snprintf(what, sizeof(what), "the page above it keeps room (width %.0f, font scale %.2f)", (double)width,
                       (double)font_scale);
         expect(drawn.page_height > 100.0f, what);
      }
   }

   AttributionDrawn wide = draw_attribution_in_window(1200.0f, 1.0f);
   AttributionDrawn narrow = draw_attribution_in_window(180.0f, 1.0f);

   expect(narrow.line_height > wide.line_height * 1.5f, "a narrow window wraps the line instead of cutting it off");
}

int main() {
   test_the_attribution_line_names_the_people_and_the_address();
   test_the_attribution_line_fits_under_the_page_at_every_width_and_scale();
   test_a_confirm_popup_settles_at_every_scale();
   test_the_status_chip_tells_what_the_engine_is_doing();
   test_the_tone_recolours_only_the_default_and_dark_styles();
   test_the_shell_settles_and_its_switches_flip_once();
   test_the_material_widgets_respond_like_the_ones_they_stand_for();
   test_a_narrow_button_keeps_its_label_centred();
   test_text_that_does_not_fit_ends_in_an_ellipsis();
   test_the_material_style_gives_the_shell_tonal_surfaces();
   test_the_walkthrough_blocks_the_panel_except_the_lit_box();
   test_the_walkthrough_forgets_a_mark_that_is_no_longer_drawn();
   test_next_and_skip_move_and_end_the_walkthrough();
   test_arrow_keys_enter_and_escape_drive_the_walkthrough();
   test_the_card_stays_on_the_display_at_every_step();

   if (g_failures != 0) {
      std::fprintf(stderr, "%d overlay layout test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("Overlay layout tests passed\n");

   return 0;
}
