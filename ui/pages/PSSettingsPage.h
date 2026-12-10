#pragma once

void ps_settings_page_draw(void);

// Opens and scrolls to the Presets section on the next drawn frame.
void ps_settings_page_open_presets(void);

// Opens and scrolls to the Depth section on the next drawn frame.
void ps_settings_page_open_depth(void);

// True when a key-binding field was waiting for a key this frame. Clears the
// request, so it only stays true while the field is drawn and active.
bool ps_settings_page_take_key_capture(void);
