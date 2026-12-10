#pragma once

// The simple Home: a preset picker, one switch for every effect, and the
// effects the current preset uses, each with its own switch and settings.
// ReShade's full Home stays one click away in the advanced view.
void ps_simple_page_draw(void);

// Opens the settings of the effect with this index in the effect list once
// it is listed, for headless probes. Out-of-range indices are ignored.
void ps_simple_page_open_effect(int index);
