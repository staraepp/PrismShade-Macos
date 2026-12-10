#pragma once

#include <array>
#include <cstddef>
#include <string>

// The first-run walkthrough of the overlay's simple view: which steps there are, where in the
// window each one points, and where the card that explains it goes. Nothing here needs Dear ImGui
// or a renderer, so the order, the once-only rule and the geometry are covered by
// prismshade_ui_units. PSOverlayWalkthrough draws it.

enum class PSWalkthroughPage {
   home,
   settings,
   about,
};

struct PSWalkthroughStep {
   const char *id;
   // The anchor the step lights, as the pages mark it; null centres the card with nothing lit.
   const char *anchor;
   // The page the step needs. The overlay opens it before the step looks for its anchor.
   PSWalkthroughPage page;
   const char *title;
   // "%KEY%" stands for the name of the overlay key.
   const char *text;
   // The lit area stays usable, so the person can try what the step describes.
   bool try_it;
};

size_t ps_walkthrough_step_count(void);
const PSWalkthroughStep &ps_walkthrough_step(size_t index);

// The step's text with the overlay key's name in place of "%KEY%". An empty name reads as
// "the overlay key", since a person may have removed the shortcut.
std::string ps_walkthrough_text(const PSWalkthroughStep &step, const char *overlay_key_name);

// Whether the walkthrough opens by itself now: never seen before, not already offered in this
// run, and not switched off for the run.
bool ps_walkthrough_should_offer(bool seen_before, bool offered_this_run, bool switched_off);

// The mark that the walkthrough was seen anywhere on this Mac: an empty file named
// walkthrough-seen directly in the PrismShade support folder, which every game shares. A game's own
// folder starts without an interface.ini, so without this mark each new game would open the
// walkthrough again for a person who finished it elsewhere. Finishing or skipping writes it;
// a replay does not, and nothing in the program deletes it.
std::string ps_walkthrough_mark_path(const std::string &support_folder);
bool ps_walkthrough_mark_exists(const std::string &support_folder);
bool ps_walkthrough_mark_write(const std::string &support_folder);

// How a run of the walkthrough ended.
enum class PSWalkthroughEnd {
   none,
   finished,
   skipped,
};

// The walkthrough's place in its steps. A run that ends, finished or skipped, is reported once
// through take_end so the caller can remember it was seen.
class PSWalkthrough {
public:
   void start(size_t step = 0);

   bool active(void) const { return active_; }
   size_t index(void) const { return index_; }

   // Moves to the next step; on the last step it finishes.
   void next(void);
   void back(void);
   void skip(void);

   PSWalkthroughEnd take_end(void);

private:
   bool active_ = false;
   size_t index_ = 0;
   PSWalkthroughEnd end_ = PSWalkthroughEnd::none;
};

struct PSWalkRect {
   float left = 0.0f;
   float top = 0.0f;
   float right = 0.0f;
   float bottom = 0.0f;
};

float ps_walk_width(const PSWalkRect &rect);
float ps_walk_height(const PSWalkRect &rect);
bool ps_walk_has_area(const PSWalkRect &rect);

PSWalkRect ps_walk_shifted(const PSWalkRect &rect, float dx, float dy);

// The rect grown by `amount` on every side, then cut to fit inside `limit`.
PSWalkRect ps_walk_pad_within(const PSWalkRect &rect, float amount, const PSWalkRect &limit);

// The four strips of the panel around the lit box, above, below, left and right of it. Strips
// with no area are empty. With the lit box they cover the panel exactly once.
std::array<PSWalkRect, 4> ps_walk_strips(const PSWalkRect &panel, const PSWalkRect &lit);

enum class PSWalkSide {
   outside,
   right,
   left,
   below,
   above,
   centre,
};

struct PSWalkPlacement {
   float x = 0.0f;
   float y = 0.0f;
   PSWalkSide side = PSWalkSide::centre;
};

// Where the card goes. Beside the overlay window, in the game's view, at the height of the lit
// box, when there is room; otherwise beside the lit box (right, left, below, above); otherwise
// the middle of the display. With no lit box it sits in the middle of the display.
PSWalkPlacement ps_walk_place_card(const PSWalkRect *lit, float card_width, float card_height,
                                   const PSWalkRect &panel, float display_width, float display_height,
                                   float gap = 16.0f, float margin = 16.0f);
