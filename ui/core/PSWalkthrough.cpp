#include "PSWalkthrough.h"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <system_error>

namespace {

const PSWalkthroughStep kSteps[] = {
   {"welcome", nullptr, PSWalkthroughPage::home, "Welcome to PrismShade",
    "This menu is where you choose the effects Roblox is drawn with. The next minute shows how it works. "
    "You can skip it now and replay it any time from Settings.",
    false},
   {"preset", "preset", PSWalkthroughPage::home, "Pick a preset",
    "A preset is a saved look. The arrows step through your presets and the list picks one. The refresh "
    "button loads the preset and every effect again, including shader files you added after Roblox opened.",
    true},
   {"effects", "effects", PSWalkthroughPage::home, "Switch effects on and off",
    "Each row is an effect in this preset. Its check box turns it on or off, and the game behind this menu "
    "changes right away. Try one.",
    true},
   {"settings", "first_effect", PSWalkthroughPage::home, "Change how strong an effect is",
    "Click an effect's name to open its settings. Drag a slider, press its step buttons for small changes, "
    "or hold Ctrl and click a slider to type an exact value.",
    true},
   {"add", "search", PSWalkthroughPage::home, "Find or add an effect",
    "The box filters this list while you type. Add effect lists effects this preset does not use yet; turn "
    "one on and it joins the list.",
    true},
   {"switches", "switches", PSWalkthroughPage::home, "The master switches",
    "Effects on turns every effect off at once, to compare with the plain game. Effects over UI also draws "
    "them over menus and the HUD. Performance mode is faster, but it locks effect values.",
    false},
   {"rail", "rail_nav", PSWalkthroughPage::home, "Home, Settings, About and Record",
    "Settings holds this menu's look, its keys and the recording options. About shows the version and "
    "licences. Record saves the game as Roblox draws it, without effects or this menu, to edit and export in "
    "the PrismShade app.",
    false},
   {"status", "status", PSWalkthroughPage::home, "What the engine is doing",
    "This light and line say whether effects are on, still loading or paused, and why. If something looks "
    "wrong, read it first.",
    false},
   {"advanced", "advanced", PSWalkthroughPage::home, "Need more control?",
    "Advanced view is ReShade's full interface: every effect, the render order, preprocessor definitions, "
    "and the Statistics and Log pages. Statistics shows how long each effect takes every frame. Simple view "
    "brings you back here.",
    false},
   {"done", nullptr, PSWalkthroughPage::home, "That is all",
    "Press %KEY% to hide this menu, and again to bring it back. Replay this walkthrough any time from "
    "Settings.",
    false},
};

constexpr size_t kStepCount = sizeof(kSteps) / sizeof(kSteps[0]);

float clamp_between(float value, float low, float high) {
   return std::min(std::max(value, low), std::max(low, high));
}

}  // namespace

size_t ps_walkthrough_step_count(void) {
   return kStepCount;
}

const PSWalkthroughStep &ps_walkthrough_step(size_t index) {
   return kSteps[std::min(index, kStepCount - 1)];
}

std::string ps_walkthrough_text(const PSWalkthroughStep &step, const char *overlay_key_name) {
   const std::string marker = "%KEY%";
   bool has_name = overlay_key_name != nullptr && overlay_key_name[0] != '\0';
   std::string name = has_name ? overlay_key_name : "the overlay key";
   std::string text = step.text;

   for (size_t at = text.find(marker); at != std::string::npos; at = text.find(marker, at + name.size())) {
      text.replace(at, marker.size(), name);
   }

   return text;
}

bool ps_walkthrough_should_offer(bool seen_before, bool offered_this_run, bool switched_off) {
   bool already_dealt_with = seen_before || offered_this_run;

   return !already_dealt_with && !switched_off;
}

std::string ps_walkthrough_mark_path(const std::string &support_folder) {
   if (support_folder.empty()) {
      return std::string();
   }

   return (std::filesystem::path(support_folder) / "walkthrough-seen").string();
}

bool ps_walkthrough_mark_exists(const std::string &support_folder) {
   std::string path = ps_walkthrough_mark_path(support_folder);

   if (path.empty()) {
      return false;
   }

   std::error_code error;

   return std::filesystem::exists(path, error) && !error;
}

bool ps_walkthrough_mark_write(const std::string &support_folder) {
   std::string path = ps_walkthrough_mark_path(support_folder);

   if (path.empty()) {
      return false;
   }

   std::error_code error;

   std::filesystem::create_directories(support_folder, error);

   if (error) {
      return false;
   }

   std::ofstream mark(path, std::ios::binary | std::ios::trunc);

   return static_cast<bool>(mark);
}

void PSWalkthrough::start(size_t step) {
   index_ = std::min(step, kStepCount - 1);
   active_ = true;
   end_ = PSWalkthroughEnd::none;
}

void PSWalkthrough::next(void) {
   if (!active_) {
      return;
   }

   bool on_last_step = index_ + 1 >= kStepCount;

   if (on_last_step) {
      active_ = false;
      end_ = PSWalkthroughEnd::finished;

      return;
   }

   index_ += 1;
}

void PSWalkthrough::back(void) {
   if (active_ && index_ > 0) {
      index_ -= 1;
   }
}

void PSWalkthrough::skip(void) {
   if (!active_) {
      return;
   }

   active_ = false;
   end_ = PSWalkthroughEnd::skipped;
}

PSWalkthroughEnd PSWalkthrough::take_end(void) {
   PSWalkthroughEnd ended = end_;

   end_ = PSWalkthroughEnd::none;

   return ended;
}

float ps_walk_width(const PSWalkRect &rect) {
   return rect.right - rect.left;
}

float ps_walk_height(const PSWalkRect &rect) {
   return rect.bottom - rect.top;
}

bool ps_walk_has_area(const PSWalkRect &rect) {
   return ps_walk_width(rect) > 0.0f && ps_walk_height(rect) > 0.0f;
}

PSWalkRect ps_walk_shifted(const PSWalkRect &rect, float dx, float dy) {
   return PSWalkRect{rect.left + dx, rect.top + dy, rect.right + dx, rect.bottom + dy};
}

PSWalkRect ps_walk_pad_within(const PSWalkRect &rect, float amount, const PSWalkRect &limit) {
   PSWalkRect padded;

   padded.left = std::max(rect.left - amount, limit.left);
   padded.top = std::max(rect.top - amount, limit.top);
   padded.right = std::min(rect.right + amount, limit.right);
   padded.bottom = std::min(rect.bottom + amount, limit.bottom);

   return ps_walk_has_area(padded) ? padded : PSWalkRect{};
}

std::array<PSWalkRect, 4> ps_walk_strips(const PSWalkRect &panel, const PSWalkRect &lit) {
   PSWalkRect inside = ps_walk_pad_within(lit, 0.0f, panel);

   if (!ps_walk_has_area(inside)) {
      return {panel, PSWalkRect{}, PSWalkRect{}, PSWalkRect{}};
   }

   std::array<PSWalkRect, 4> strips = {
      PSWalkRect{panel.left, panel.top, panel.right, inside.top},
      PSWalkRect{panel.left, inside.bottom, panel.right, panel.bottom},
      PSWalkRect{panel.left, inside.top, inside.left, inside.bottom},
      PSWalkRect{inside.right, inside.top, panel.right, inside.bottom},
   };

   for (PSWalkRect &strip : strips) {
      if (!ps_walk_has_area(strip)) {
         strip = PSWalkRect{};
      }
   }

   return strips;
}

PSWalkPlacement ps_walk_place_card(const PSWalkRect *lit, float card_width, float card_height,
                                   const PSWalkRect &panel, float display_width, float display_height,
                                   float gap, float margin) {
   PSWalkPlacement centred;

   centred.x = static_cast<float>(static_cast<int>((display_width - card_width) * 0.5f));
   centred.y = static_cast<float>(static_cast<int>((display_height - card_height) * 0.5f));
   centred.side = PSWalkSide::centre;

   float lowest_y = margin;
   float highest_y = display_height - card_height - margin;
   float lowest_x = margin;
   float highest_x = display_width - card_width - margin;

   // Level with the lit box, or with the middle of the display when nothing is lit.
   float level_y = lit != nullptr ? (lit->top + lit->bottom) * 0.5f : display_height * 0.5f;
   float aligned_y = clamp_between(level_y - card_height * 0.5f, lowest_y, highest_y);

   bool panel_on_left = (panel.left + panel.right) * 0.5f < display_width * 0.5f;
   float outside_x = panel_on_left ? panel.right + gap : panel.left - gap - card_width;
   bool fits_outside = outside_x >= lowest_x && outside_x <= highest_x;

   if (fits_outside) {
      PSWalkPlacement placed;

      placed.x = static_cast<float>(static_cast<int>(outside_x));
      placed.y = static_cast<float>(static_cast<int>(aligned_y));
      placed.side = PSWalkSide::outside;

      return placed;
   }

   if (lit == nullptr) {
      return centred;
   }

   float aligned_x = clamp_between((lit->left + lit->right) * 0.5f - card_width * 0.5f, lowest_x, highest_x);
   float right_x = lit->right + gap;
   float left_x = lit->left - gap - card_width;
   float below_y = lit->bottom + gap;
   float above_y = lit->top - gap - card_height;

   PSWalkPlacement placed;

   if (right_x <= highest_x) {
      placed = {right_x, aligned_y, PSWalkSide::right};
   } else if (left_x >= lowest_x) {
      placed = {left_x, aligned_y, PSWalkSide::left};
   } else if (below_y <= highest_y) {
      placed = {aligned_x, below_y, PSWalkSide::below};
   } else if (above_y >= lowest_y) {
      placed = {aligned_x, above_y, PSWalkSide::above};
   } else {
      return centred;
   }

   placed.x = static_cast<float>(static_cast<int>(placed.x));
   placed.y = static_cast<float>(static_cast<int>(placed.y));

   return placed;
}
