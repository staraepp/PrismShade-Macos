# ADR 0056: The launcher draws an Aurora background and moves with the pointer

Status: accepted

Date: 2026-10-15

## Context

The devs asked for the launcher to look as good as it can, with grain, shaders, interactions and
animation that catch the eye. The launcher had native glass, an optional Waves shader, a three.js
logo and almost no motion. The games app already uses Motion and Paper Shaders for its backdrop
([ADR 0039](0039-games-app-uses-shader-and-element-libraries.md)) and draws lighter shaders on
Intel Macs ([ADR 0046](0046-games-app-draws-lighter-shaders-on-intel-macs.md)). The launcher's
earlier rounds rejected fake CSS glass, glowing gradient buttons, bubbles and a full-bleed art
backdrop, and require that nothing moves while Roblox runs and that no page scrolls at 1060 by 700.

## Decision

- Aurora is a new background choice. It is a Paper Shaders mesh gradient in four shades of the
  accent with film grain, capped at 900,000 pixels per frame. It is the first-run default. An Intel
  Mac starts on Glass, detected with `sysctl machdep.cpu.brand_string` through the `is_intel_mac`
  command, and an Intel Mac that picks Aurora draws it at 40 percent of the pixels and 60 percent of
  the speed. Saved settings are not changed.
- Aurora holds one still frame while Roblox runs, while the window is hidden and under Reduce
  motion, through the `useBackgroundPlaying` rule the other moving backgrounds use. Without WebGL it
  is a static gradient in the same colours. The shader code loads after the first paint.
- The logo stage's backdrop shader gained two slow ribbons of accent light and film grain, driven by
  the stage's own clock, so it stands still whenever the stage is held.
- Interaction uses Motion through `LazyMotion` with the `m` component, so the animation features
  (about 19 kB gzipped) load after the first render. The small game tiles lean towards the pointer
  with a faint highlight, the large card on Home stays still and carries only the highlight, the Play
  button leans towards the pointer, the sidebar and choice highlights slide, and toggles stretch
  while pressed. The "playing now" count shows its number at once: a count-up made the line jitter as
  the digits changed width, and a large card that tilted was rejected by the devs. Everything runs on
  pointer events, so touch works. `MotionConfig reducedMotion="user"` and `useReducedMotion` stop the movement under Reduce
  motion; the highlight still follows the pointer.
- The browser preview takes `?lowpower` to show the Intel path.

## Consequences

- The first-run look differs by machine, and the devs' own saved setting stays on Glass until they
  pick Aurora.
- The main script grew by about 32 kB gzipped (176 kB to 208 kB); Aurora and the animation features
  are separate chunks.
- Motion's `useReducedMotion` reads the system setting once, when a component mounts, so a change in
  System Settings applies after the launcher restarts.
- Frame pacing held 60 Hz with Aurora, Waves and Glass in a Chromium browser preview. That does not
  measure GPU cost, and the Aurora has not been run in the Tauri window, on an Intel Mac or beside
  Roblox. The devs should confirm it feels smooth in each.
