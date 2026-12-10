#pragma once

#include <cstddef>

#include "PSOverlayPrefs.h"
#include "PSWalkthrough.h"
#include "imgui.h"

// Draws the first-run walkthrough over the overlay window with Dear ImGui. The pages mark the
// widgets a step may light; the walkthrough dims the rest of the window, keeps input out of the
// dimmed part, and puts a card beside the window that says what the lit part does. The order of
// the steps and the geometry are in PSWalkthrough.

// Marking. Call these while the page is drawn. A mark that is not repeated for a few frames is
// forgotten, so a page that is no longer shown lights nothing.
ImVec2 ps_walkthrough_mark_start(void);

// The box from `start` (taken with ps_walkthrough_mark_start before the first widget of a row)
// to the last widget drawn.
void ps_walkthrough_mark(const char *anchor, ImVec2 start);

// The last widget drawn, or the window being drawn.
void ps_walkthrough_mark_item(const char *anchor);
void ps_walkthrough_mark_window(const char *anchor);

// A box the page worked out itself, in screen coordinates.
void ps_walkthrough_mark_rect(const char *anchor, ImVec2 low, ImVec2 high);

struct PSWalkthroughFrame {
   ImVec2 panel_position;
   ImVec2 panel_size;
   // Where the card takes its surface colours from, so it matches the window it explains.
   const PSOverlayPrefs *prefs = nullptr;
   // The overlay key's name as the settings show it; empty when the shortcut was removed.
   const char *overlay_key_name = "";
   // The steps point into the simple view's rail and Home. In the advanced view they have
   // nothing to light, so the card sits beside the window with nothing lit.
   bool simple_view = true;
};

void ps_walkthrough_start(size_t step);
bool ps_walkthrough_active(void);
size_t ps_walkthrough_step_index(void);

// The page the current step needs, while the walkthrough runs.
bool ps_walkthrough_wanted_page(PSWalkthroughPage *page);

// Settings asks for a replay; the overlay takes the request and opens the simple view first.
void ps_walkthrough_request_replay(void);
bool ps_walkthrough_take_replay_request(void);

// Draws the walkthrough for this frame, after the overlay window. Returns how a run ended on this
// frame, so the caller can remember that it was seen.
PSWalkthroughEnd ps_walkthrough_draw(const PSWalkthroughFrame &frame);

// For tests: forgets every mark and ends any run.
void ps_walkthrough_reset(void);
