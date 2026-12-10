#pragma once

// Record and Stop in the overlay, the recording indicator on screen, and the notices
// that effects are paused (ADR 0016). All of it is drawn after the recorder takes its
// frame, so none of it is recorded.

// Starts a recording with the choices saved in Settings, or stops the one running
// and gives the reason it stopped.
void ps_recording_toggle(const char *stop_reason);

// Record, or Stop with the time recorded so far, at the end of the overlay's tab
// strip. Starting from it closes the overlay, so the game can be played at once.
void ps_recording_tab_button(void);

// The same Record, or Stop with the time recorded so far, as a row in the simple view's
// rail. Starting from it closes the overlay too.
void ps_recording_nav_button(bool compact);

// For Home in both views: while recording, that effects are paused, and for a few
// seconds after, how the recording ended.
void ps_recording_home_notice(void);

// Follows the recorder once per present, whether or not the overlay is drawn, so the
// end of a recording is noticed. True while the indicator has something to show.
bool ps_recording_track(void);

// While the overlay is closed: a red dot and the time while recording, and how the
// recording ended for a few seconds after.
void ps_recording_draw_indicator(bool overlay_visible);
