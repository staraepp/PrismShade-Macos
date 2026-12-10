#pragma once

struct PSFXEffectView;

// ReShade's Home tab for the ReShade FX runtime: preset bar, effect search,
// the technique list with its checkboxes, the splitter, the variable editor,
// and the Reload row.
void ps_home_page_draw(void);

// One effect's "Reset all to default" button and variables, drawn as the
// variable editor draws them, without its preprocessor definitions.
void ps_home_page_draw_effect_settings(const PSFXEffectView &effect);

// Focuses an effect by its index in the effect list: the variable editor
// opens its section and scrolls to it, even while the effect is off.
// Out-of-range indices are ignored.
void ps_home_page_select_effect(int index);

// Loads the previous (step < 0) or next (step > 0) ReShade preset in the
// current preset's folder.
void ps_home_page_step_preset(int step);

// File name of the current ReShade preset, without its extension.
const char *ps_home_page_preset_name(void);

// True when a toggle-key field was active this frame, so the overlay records
// the next key press for it instead of passing it on. Clears the request.
bool ps_home_page_take_key_capture(void);
