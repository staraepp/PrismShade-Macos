# ADR 0034: The simple view is a sidebar shell

Status: accepted

Date: 2026-10-08

Supersedes the simple view's navigation and its advanced-only switches in
[ADR 0013](0013-the-overlay-opens-in-a-simple-view.md).

## Context

ADR 0013 made the simple view the overlay's first screen but kept ReShade's tab strip as its
frame, so the simple view still looked like ReShade with fewer tabs. The devs shared another
overlay as a reference and asked for ours to look more like it: a sidebar with the app's name,
a titled page beside it, the preset and effect list in cards, switches at the foot, a status
chip for the engine, a blue main colour the devs can change, and no built-in effect pages in
the navigation. They also asked to keep a ReShade look, so the controls inside the shell stay
ReShade's widgets (sliders with step buttons, combos, flat frames).

## Decision

- In the simple view the window is a sidebar shell. The rail holds the logo and name, Home,
  Settings and About, Record or Stop, the engine status chip, and the Advanced view button. The
  page sits beside it under a title with one line saying what it is for.
- The advanced view is unchanged: ReShade's tab strip and pages, drawn in the style the devs
  chose. The shell's colours are scoped to the simple view, so the advanced view never takes
  them.
- The rail shows icons only when the window is narrower than 30 font heights. The window opens
  38 font heights wide in the simple view unless the devs resized it before.
- Home keeps the simple view's contents: the preset (with previous and next, and Reload), a
  search over the preset's effects and an Add effect button, the effects in a card, and a card
  of switches at the foot: Effects on, Effects over UI and Performance mode. The last two are
  now changed in the simple view too. While Performance mode is on the effect values stay
  fixed, and the simple view says to turn it off below.
- The engine status chip reads the runtime summary: starting, loading effects with how many are
  left, standing by with the engine's reason, effects off, recording, a GPU fault, or on with
  how many effects. The mapping needs no ImGui and is tested.
- The main colour is the overlay's accent. By default the accent is the overlay's own blue and
  the style's colours are untouched; the Look card at the top of Settings offers swatches, a
  colour picker, a tone (charcoal, midnight or black) and the window opacity. The tone is a
  new interface preference, `shell_tone`, saved with themes as `ShellTone`. It recolours the
  shell's window, frames and popups only under the Default and Dark styles; any other style
  keeps its own colours and the card says so.
- The built-in effect pages (Colour, LUT, Occlusion and the rest) are not in the shell's
  navigation. They stay on the advanced view's Legacy page.

## Consequences

- Everything that changes the look of the simple view reads the ImGui style and the theme
  palette, so a saved theme, the accent, the font and the spacing still apply to it.
- A narrow window shows the rail as icons; the Record row keeps its dot and tooltip.
- The Settings page is the same page in both views. The simple view puts the Look card above
  it and gives its labels more room.
- Verified in the offscreen preview (Home, Settings and About, the compact rail, two tones and
  accents, an unfolded effect, no widget ID clashes under the mouse sweep) and by the layout
  tests (the status mapping, the tone rules, the shell settling at font scales 0.85 to 2.0 and
  spacing 0.5x to 2x, a click flipping a switch once). Clicks, the Add effect list, Record and
  the glass effect over a game frame have not been run in Roblox.
