#pragma once

// One row of the effect list, shown as "label [source]" like a ReShade
// technique. The enable slot is the effect's own on/off parameter; the draw
// function is the feature panel shown in the variable editor.
struct PSEffectPanel {
   const char *label;
   const char *source;
   const char *tooltip;
   int enable_slot;
   void (*draw)(void);
};

// Panels keep a stable index so headless probes can select them by number.
// The list order is presentation only: the render coordinator owns the order
// in which effects are applied.
int ps_effect_panel_count(void);
const PSEffectPanel *ps_effect_panel(int index);
