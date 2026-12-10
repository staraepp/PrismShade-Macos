# ADR 0051: The overlay opens a first-run walkthrough once

Status: accepted

Date: 2026-10-11

## Context

The simple view (ADR 0013, ADR 0034) is where people choose the effects Roblox is drawn with,
but nothing explains it: the preset arrows, the check boxes, the folded settings, the master
switches, the rail and the status chip are left for a new person to find. The devs asked for a
walkthrough of the in-game menu the first time it is used.

## Decision

- The first time the overlay is shown, a walkthrough of ten steps opens by itself over the
  simple view: welcome, preset, effects, settings, search and Add effect, master switches, rail,
  status chip, Advanced view, and a closing step that names the overlay key. Each step lights
  one part of the window, dims the rest, and puts a card with a title and a short text beside
  the window, in the game's view. The steps that describe something the person can do (preset,
  effects, settings, Add effect) leave the lit part usable; the others only show it.
- The dimmed part of the window is held by input-blocking windows, so a click cannot reach
  what the step is not about. The card has Next, Back and Skip tour buttons, and the keys work
  too: Right arrow and Enter go on, Left arrow goes back, Escape skips. While a control is being
  used (a slider held, the search box in use) it keeps its keys, and the Left and Right arrow
  page keys do nothing while the walkthrough runs.
- It opens by itself only when no `interface.ini` exists and the product's mark is missing.
  Preferences that exist already read as seen, so people who used PrismShade before it existed
  are not interrupted. Finishing or skipping saves `walkthrough_seen=1` and writes an empty
  `walkthrough-seen` file directly in the PrismShade support folder, which every game shares: a
  game's own folder starts without an `interface.ini`, and without the mark each new game would
  show the walkthrough again to a person who finished it elsewhere. An `interface.ini` that
  already reads as seen writes the mark too, so older installs are not shown it in their next
  game either. Closing the overlay without finishing leaves it
  unfinished: it resumes in the same run and opens again on the next launch, until it is
  finished or skipped. Reset interface settings keeps the flag.
- Settings has a Replay the walkthrough button under General. A replay opens the simple view
  and starts at step 1; it does not change `walkthrough_seen`.
- The pages mark the widgets a step may light (anchors). A mark that is not repeated for a few
  frames is forgotten, so a step whose widget is not drawn, such as the first effect row of an
  empty preset, lights nothing and puts its card beside the window instead of pointing at a
  stale place.
- The order of the steps, their text, the once-only rule and the card's placement are in
  `ui/core/PSWalkthrough.cpp`, which needs no ImGui. `ui/core/PSOverlayWalkthrough.cpp` draws
  it. Pages, the rail and Settings only mark anchors and ask for a replay through
  `PSOverlayWalkthrough.h`.
- Headless runs (`PS_OVERLAY_VISIBLE=1`, as the offscreen preview and the probes use) do not
  open it. `PS_OVERLAY_WALKTHROUGH=off` keeps it closed for any run, and
  `PS_OVERLAY_WALKTHROUGH=<n>` opens it on step n, counted from 1, without remembering it.

## Consequences

- A person who has never opened the overlay meets the walkthrough before anything else, and
  can leave it at any step with one click.
- The advanced view has nothing to light, since the steps point into the simple view. A replay
  switches to the simple view first; a first run is always in it, because the default is the
  simple view and the only way to the advanced view is a button the walkthrough holds.
- The card and the barriers are plain ImGui windows, so the walkthrough follows the theme,
  the font and the dock side.
- Verified: the step table, the once-only rule, the strip and card geometry in
  `prismshade_ui_units`; input blocking, the lit box staying usable only on the steps that
  say so, a forgotten mark, Next, Finish and Skip tour, and the card staying on the display at
  every step docked left and right in `prismshade_ui_layout`, with a positive control (no
  walkthrough: every button takes a click) and a known-bad one (barriers disabled: three of
  those checks fail); the keys (next, back, first and last step, Escape, no effect once ended, no
  effect while a control is held) in `prismshade_ui_layout`; the mark's path, writing and
  per-folder scope in `prismshade_ui_units`, with six mutations caught; all ten steps in the
  offscreen preview. Not verified: a run in Roblox, a touchpad or a game-captured mouse, the keys
  while a game owns the keyboard, and the first-run path against a real first launch.
