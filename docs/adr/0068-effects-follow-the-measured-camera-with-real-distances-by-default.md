# ADR 0068: Effects follow the measured camera with real distances by default

Status: accepted

Date: 2026-10-30

Supersedes the default of [ADR 0055](0055-a-preset-can-make-effects-follow-the-measured-camera.md),
under which a preset had to ask to follow the camera, and its launcher switch. Builds on
[ADR 0010](0010-depth-as-on-windows-unless-a-preset-asks.md) and
[ADR 0011](0011-depth-of-field-reads-distance.md), whose per-effect distance it extends.

## Context

The devs found reflections still odd after ADR 0055: they do not stay on the objects they
reflect, and slide as the camera turns. qUINT SSR rebuilds view-space positions from its
`SSR_FIELD_OF_VIEW` slider and from depth through ReShade.fxh's linearization, which assumes a
near plane of 1 against Roblox's 0.1. Presets make up for the bent depth with an angle tuned by
eye (28.03 in the devs' current preset, 47.62, 56.79, 13.5), which matches the real 70 degrees
for only one camera tilt. ADR 0055 could replace the angle, but kept the bent depth, which
loses most of the reflection.

Measured headlessly on synthetic Roblox-like scenes with known geometry (vertical field of view
70, near plane 0.1, reversed-Z), against a ray-traced mirror floor, with the devs' presets
reduced to qUINT SSR and their own values. A throwaway copy of `qUINT_ssr.fx` wrote the
position its own tracer hit instead of a color; the library file was not changed. Median
distance from the true reflection, camera tilted down 4, 10, 16, 24 and 34 degrees:

| Preset | As set (depth as on Windows) | 70, depth as on Windows (ADR 0055) | 70, real distances |
| --- | --- | --- | --- |
| current, 28.03 | 7.7, 11.5, 16.2, 25.4, 30.4 px | 10.1, 10.3, 10.4, 10.5, 8.7 px | 7.4, 6.5, 6.7, 6.6, 5.5 px |
| shiny gloss, 47.62 | 2.5, 7.7, 13.9, 21.0, 20.3 px | not run | 1.6, 1.7, 1.6, 1.7, 1.8 px |
| true camera wet floor, 70 | | | 0.8, 0.9, 1.0, 1.0, 1.0 px |

A tuned angle drifts as the camera tilts, which is the sliding the devs see. With the true
angle and real distances the error stays flat; what remains is the tracer's step (the current
preset's Ray Increment of 3.0 is coarse). With the true angle on the bent depth, the
reflections found drop from 0.85 to 0.46 of the floor as the camera tilts, and to 0.22 in the
far scene. A fine march over the same rebuilt geometry, without qUINT's steps, gives 1.5 px at
every tilt for the true angle and real distances, and 5 to 45 px for the current preset.

## Decision

- An effect whose field-of-view uniform takes the measured angle (ADR 0055's names and rules)
  also reads depth as distance in that frame, as depth of field always does (ADR 0011). The
  angle and the depth go together: with no camera measured, no distance to give (unusable
  clip planes, or definitions the encoder cannot honour), or Performance Mode, the effect keeps
  the preset's number and depth as on Windows, the pair the number was tuned on.
- Following is on by default. A preset turns it off with `PrismShadeMeasuredFov=0`, which the
  overlay's Follow the game camera checkbox writes when turned off and removes when turned
  back on. `PrismShadeMeasuredFov=1`, written while it was opt-in, still reads as on.
- On Roblox the runtime requests the encoder hooks that read the camera when it starts, as
  Frame generation and Steady effects already do from their saved switches.
  `PS_GEOMETRY_CAPTURE=0` keeps them off whatever asks; `1` still forces them on. The
  launcher's "Measure the game camera" switch is removed; settings saved with it still load.
- The sliders and the saved preset keep the numbers the person set, as in ADR 0055.

## Consequences

- Presets differ from ReShade on Windows for effects with a field-of-view uniform (qUINT SSR,
  Barbatos SSR, SSR Lite, GI): their geometry is true instead of what Windows shows. A preset
  turns that off with the checkbox, per preset.
- The values around the angle were tuned on the bent geometry, so the look changes. Mean
  change of the floor from the unreflected frame, 0 to 255, over the same tilts: the current
  preset 34.4, 22.1, 19.6, 13.2, 7.7 becomes 21.3, 15.4, 11.1, 6.5, 1.7, weaker; shiny gloss 13.4,
  9.7, 6.9, 3.2, 1.7 becomes 17.3, 12.4, 8.6, 4.2, 1.0, stronger near the camera. The current
  preset finds reflections on 0.69 to 0.72 of the floor instead of 0.86 to 0.93 between 10 and
  24 degrees. qUINT's fresnel reads the rebuilt surface angle, which a tuned angle flattened
  toward grazing.
- Every Roblox session runs with the encoder hooks of ADR 0029 installed. Each draw is counted
  and returns, and while the camera is wanted the first mesh or parts draw of each scene
  encoder is read for it. Their frame-time cost has not been measured in game.
- MXAO is still not covered: qUINT's live path has no field-of-view uniform.
- Headless checks cover the pairing, the default, the opt-out key and the capture switch's
  decision. Not verified in game: the look on real Roblox frames with the devs' presets, the
  hooks' cost, and other places than the synthetic scenes.
