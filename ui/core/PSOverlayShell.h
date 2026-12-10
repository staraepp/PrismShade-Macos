#pragma once

#include <cstddef>
#include <string>

#include "PSOverlayPrefs.h"
#include "imgui.h"

// The simple view's sidebar shell: the rail, status chip, header, cards and switches it is
// made of, drawn with Dear ImGui's draw list and plain widgets. They read the ImGui style and
// the theme palette, so the accent, font size and spacing the devs chose apply. The shell's
// layout and its pages are composed in PSOverlay.mm.

enum class PSShellIcon {
   home,
   settings,
   about,
   legacy,
   statistics,
   log,
   record,
   stop,
};

enum class PSShellLight {
   on,
   loading,
   idle,
   off,
   fault,
};

struct PSShellStatus {
   PSShellLight light = PSShellLight::off;
   std::string label;
   std::string detail;
   std::string tooltip;
};

// What the engine is doing, as far as the status chip tells it.
struct PSShellEngine {
   bool started = false;
   bool effects_enabled = true;
   bool faulted = false;
   bool recording = false;
   size_t effect_count = 0;
   size_t enabled_count = 0;
   size_t compiling_count = 0;
   size_t failed_count = 0;
   // The reason the engine names for drawing nothing this frame, if it does.
   std::string bypass_reason;
};

PSShellStatus ps_shell_engine_status(const PSShellEngine &engine);

// The rail shrinks to icons when the window is narrower than this many font heights.
float ps_shell_compact_below(void);
float ps_shell_rail_width(float window_width);

// Surface colours behind the shell. The sidebar and cards sit a step darker and lighter than
// the window; the window itself only changes with the Default and Dark styles, which the
// tone choice recolours.
struct PSShellSurface {
   ImVec4 window;
   ImVec4 sidebar;
   ImVec4 card;
   ImVec4 frame;
   ImVec4 popup;
   ImVec4 border;
   bool recolours_window = false;
};

PSShellSurface ps_shell_surface(const PSOverlayPrefs &prefs);

// The surface of the scope alive now; one worked out from the ImGui style when there is none.
PSShellSurface ps_shell_current_surface(void);

// Pushes the shell's window, frame, popup and border colours for the span it lives in. Create
// it before the overlay window begins, since the window's own background is read there.
class PSShellStyleScope {
public:
   explicit PSShellStyleScope(const PSOverlayPrefs &prefs);
   ~PSShellStyleScope();

   PSShellStyleScope(const PSShellStyleScope &) = delete;
   PSShellStyleScope &operator=(const PSShellStyleScope &) = delete;

private:
   PSShellSurface surface_;
   const PSShellSurface *previous_ = nullptr;
   int pushed_ = 0;
};

// Logo mark, name and a line below it.
void ps_shell_brand(bool compact);

// A full-width row in the rail. Returns true when pressed. It sets no tooltip; the rail adds
// one when it shows icons only.
bool ps_shell_nav_button(const char *id, const char *label, PSShellIcon icon, bool selected,
                         bool compact);

// Status light and text at the foot of the rail, and the height it takes.
void ps_shell_status_chip(const PSShellStatus &status, bool compact);
float ps_shell_status_chip_height(bool compact);

// A page's title with the accent bar beside it, and one line of what it does below.
void ps_shell_header(const char *title, const char *subtitle);

// A bordered, rounded panel. A height of 0 fits the panel to its content. Always call
// ps_shell_card_end, whatever this returns.
bool ps_shell_card_begin(const char *id, ImVec2 size);

// The room a card keeps above and below its content.
float ps_shell_card_padding_y(void);
void ps_shell_card_end(void);

// The height of one switch row, with or without its hint line.
float ps_shell_switch_row_height(bool has_hint);

// A label with a hint line below it and a pill switch at the right edge. Returns true when it
// flips.
bool ps_shell_switch_row(const char *id, const char *label, const char *hint, bool *value);

// The height of one switch tile.
float ps_shell_switch_tile_height(void);

// A tile `width` wide with the label at the top and On or Off beside a pill switch below it, for
// switches laid out in a grid. Returns true when it flips.
bool ps_shell_switch_tile(const char *id, const char *label, bool *value, float width);

// What the look card changed: `apply` when the style must be rebuilt, `save` when the change
// is final and belongs in the preferences file.
struct PSShellLookChange {
   bool apply = false;
   bool save = false;
};

// The accent swatches, the tone choice and the window opacity, so the simple view can be
// recoloured without a visit to the advanced Settings page.
PSShellLookChange ps_shell_look_card(PSOverlayPrefs *prefs);
