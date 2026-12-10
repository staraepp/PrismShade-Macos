#pragma once

// Presets are the named configs stored by engine/config. The bar is ReShade's
// preset row on Home; the page is the preset manager shown under Settings.
void ps_presets_bar_draw(void);
void ps_presets_page_draw(void);

// Loads the previous (step < 0) or next (step > 0) preset in the folder.
void ps_presets_step(int step);

// Rescans the preset folder and reloads the active preset from disk.
void ps_presets_reload(void);

// Name of the active preset, or an empty string when none is active.
const char *ps_presets_active_name(void);
