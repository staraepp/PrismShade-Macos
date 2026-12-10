# ADR 0050: The Sims 4 hands the effects its own depth without a scene pass

Status: accepted

Date: 2026-10-10

Builds on [ADR 0049](0049-non-roblox-games-end-themselves-when-the-gpu-stops-answering.md), which
removed the scene colour format from the `sims4` profile.

## Context

With the scene format gone, the fourth Sims 4 run (effects runtime on) was stable for 219 seconds
but the depth effects did nothing. The journal's present-effects line read
`sceneGaps=600 withoutDepth=600` in every window: no pass was ever classified as the scene, so the
effects ran on the presented image with no depth at all. Colour-only effects (Vibrance) have no
need of depth; SSR, MXAO and depth of field do.

The stall in the two crashed runs began with the first scene grade. The grade path replaces
render targets in the game's own passes, installs an `endEncoding` hook, and encodes extra passes
and a copy-back into the game's command buffer. The depth effects need none of that, only the
game's depth texture.

The recorded Sims 4 depth attachments are `Depth32Float_Stencil8` at the drawable size, single
sample, usage `ShaderRead | RenderTarget`, with one variant that is stored (`store=1`). The effects
runtime already accepts that format.

## Decision

A game profile may set `observes_depth`. The `sims4` profile does; Roblox and the generic profile
do not.

For such a profile, the render-command-encoder hook looks at each BGRA8 pass of the drawable's
size. When its depth attachment is the same size, single-sample, shader-readable and stored, the
hook keeps that texture as the present effects' depth and advances the scene epoch. The newest
such pass in a frame wins. The hook changes nothing about the pass: no descriptor edit, no resolve
swap, no `endEncoding` hook, no grade, no copy. The present effects, which run on the game's own
queue after the game's passes, read the texture directly.

`PS_OBSERVE_DEPTH=0` turns the observation off for a launch. The journal logs the first three
observed passes (`DEPTH OBSERVED`) and the heartbeat carries `depth_passes=`, the number observed.

## Consequences

- The Sims 4 depth effects can run without the grade path that stalled the GPU. This is untested
  in game when this record is written.
- The depth can be wrong in ways nobody has looked at yet: the newest stored drawable-sized depth
  pass may not be the main scene's (a later pass could reuse or clear the attachment before the
  effects run), and the depth convention is only tallied (clears to 1.0), not confirmed with a
  depth view. A `DisplayDepth` view in game decides this.
- Linearisation uses the ReShade defaults (far plane 1000). The Sims' real projection is not
  extracted, so SSR and MXAO distances can look off even with correct depth.
- The GPU watchdog of ADR 0049 stays on for the first run of this path.
