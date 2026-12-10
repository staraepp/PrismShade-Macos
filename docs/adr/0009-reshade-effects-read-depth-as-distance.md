# ADR 0009: ReShade effects read Roblox's depth as distance

Status: accepted

Date: 2026-09-26

## Context

ReShade effects linearize depth with `ReShade.fxh` or a copy of it, such as qUINT's: the
sample is multiplied, a logarithmic curve is undone, reversed depth is flipped, and the
result is linearized as if the camera's near plane were 1 and its far plane
`RESHADE_DEPTH_LINEARIZATION_FAR_PLANE`. Until now PrismShade handed effects Roblox's depth
unchanged. Roblox writes reversed-Z with a near plane of about 0.1 studs, so the curve the
effects computed was neither linear nor in studs: a point 12 studs away read as about 0.11
of the far plane, and 100 studs as about 0.5.

The devs saw qUINT's depth of field neither focus nor blur with presets that set
`fADOF_HyperFocus` to 0.1. The depth probe showed the centre of the screen past 0.1 on
that curve 75% of the time, where ADOF's clamp makes the focus and the background read the
same (`docs/PLAYBOOK.md`). FocalDOF, which has no clamp, worked. The same curve bends flat
floors for effects that rebuild positions from depth, the strongest explanation found for
SSR reflections sliding with the camera (`docs/RESHADE-FX-RESEARCH.md`, finding 1).

PrismShade chooses the depth texture effects read, so it can hand them whatever makes
their own linearization exact (finding 2 there).

## Decision

- Effects get depth encoded so that their own linearization returns the distance in studs
  over their far plane, clamped to 1. The sky, and anything past the far plane, reads as
  the far plane, as before.
- Distance comes from Roblox's reversed-Z value through the clip planes the built-in
  effects use, `depthNear` and `depthFar` in `PSParams`, handed to `ps_fx_render` as
  `PSFXClipPlanes`. PrismShade keeps one camera model: when camera extraction measures the
  real planes, both follow.
- The encoding follows the `RESHADE_DEPTH_*` values each effect was compiled with: the
  value the preprocessor ended with, then the definitions it was given, then `ReShade.fxh`'s
  defaults. Per-effect and per-preset definitions are honoured, and each distinct set is
  encoded once per frame.
- Planes that are not positive and increasing give effects no depth, and the log says so.
- This applies to every effect and preset. There is no setting to turn it off; the devs
  chose that over an opt-in toggle.

## Consequences

- Presets written against Roblox on Windows see different depth. Distances are now in
  studs, so settings measured in depth units change meaning: qUINT ADOF's
  `fADOF_HyperFocus` 0.1 means 100 studs, MXAO and SSR radii are in studs, and fog starts
  where its settings say in studs. Presets tuned on the old curve may need their radii or
  fog distances adjusted.
- Geometry rebuilt from depth is linear, so flat surfaces stay flat for SSR, MXAO and
  normals. Effects still assume their own field of view (finding 3).
- `depthNear` of 0.1 matches a measurement on macOS: first person, looking straight down
  at flat ground, read 0.0213, about 0.096 at the roughly 4.5 studs a standard character's
  camera sits above the floor. A DevForum report of 0.5 on macOS concerned the OpenGL
  renderer. Whether Roblox's projection has a far plane, and whether it is 3000 studs, is
  not measured; it changes distances beyond a few hundred studs only.
- A wrong near plane would scale every distance by the same factor, which keeps shapes
  and focus correct and moves only absolute distances.
- Depth is one more full-screen pass per distinct set of definitions, into a pooled
  single-channel float texture.
