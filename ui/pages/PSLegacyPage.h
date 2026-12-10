#pragma once

// The built-in effects of earlier PrismShade versions, such as the rim light,
// ambient occlusion and reflections, on a page of their own beside ReShade's
// Home. Laid out as the old Home was: the named-config bar, the effect list
// with a checkbox per effect, and the selected effects' settings below.
void ps_legacy_page_draw(void);

// Shows a built-in effect's settings even while it is off, counting effects
// from 0 in panel order. Out-of-range indices are ignored.
void ps_legacy_page_select_effect(int index);
