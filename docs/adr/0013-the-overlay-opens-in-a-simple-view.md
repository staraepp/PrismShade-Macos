# ADR 0013: The overlay opens in a simple view

Status: accepted

Date: 2026-09-28

## Context

The in-game overlay is a translation of ReShade's interface, and on 2026-09-25 the devs chose
to keep ReShade's look as the default. A tester then reported that the F8 overlay "might be a
bit complicated for some people". On a typical Mac with the devs' effect library, ReShade's
Home lists every technique of more than 500 effects in one list, beside a render-order editor,
preprocessor definitions, and switches such as Performance Mode, Effects over UI and Real
distances, and its tab strip adds Legacy, Statistics and Log pages.

The devs chose a simple view with an Advanced switch, and the simple view as what people see
first.

## Decision

- The overlay has two views. The simple view is the default; the advanced view is ReShade's
  interface exactly as before.
- The simple view's Home shows the preset picker, one switch for every effect with Reload, and
  the effects the current preset uses: each with its own switch and, folded under it, the same
  settings widgets the advanced view draws. Effects the preset uses are the techniques on when
  it loaded plus any turned on since; one turned off stays listed until another preset loads.
  "Add an effect" turns on any other technique from a searchable list.
- The simple view's tab strip has Home, Settings and About. Legacy, Statistics and Log appear
  only in the advanced view.
- A button at the end of the tab strip switches views. The choice is an interface preference,
  `simple_view` in `interface.ini`, and a reset of the interface settings returns to the
  simple view.
- Launch probes that target ReShade's Home or an advanced-only page open the advanced view for
  that run without saving it; `PS_OVERLAY_VIEW=simple|advanced` picks one explicitly.

## Consequences

- Render order, preprocessor definitions, toggle keys, Performance Mode, Effects over UI and
  Real distances are changed only in the advanced view. Their values still apply in the simple
  view.
- Techniques an effect hides, and ones that turn themselves on for a timeout, are never
  listed in the simple view, since people can't switch them.
- An effect with several listed techniques draws its settings once, under the first of them.
- This supersedes the 2026-09-25 choice of ReShade's look for the first view only; the
  advanced view keeps following ReShade.
