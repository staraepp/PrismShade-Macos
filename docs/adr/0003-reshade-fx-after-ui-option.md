# ADR 0003: Offer ReShade's after-UI position for ReShade FX

Status: accepted as an opt-in; effects stay before the UI by default

Date: 2026-09-24

ReShade FX effects run on the scene grade, immediately before Roblox's UI composite, as ADR
0001 orders the frame. In-game captures (PLAYBOOK, 2026-09-24) confirmed that their output
reaches the screen there, beneath Roblox's UI, and that Roblox's composite then tonemaps
whatever they wrote: raw 1.0 shows as 253 of 255, and everyday scene values sit low. ReShade
runs on the presented back buffer instead, so its effects and every preset made for them
expect the final display image, with the game's UI in it. Colour-sensitive effects and
Windows presets therefore do not match at the grade. Inverting Roblox's composite is not a
stable alternative: its shaders fold in per-place post effects.

The runtime will therefore run effects at exactly one of two stages, chosen by the devs:

- Before UI, the default and the verified boundary: the scene grade, unchanged.
- After UI: the drawable present hook, before the frame capture and the PrismShade
  overlay, in its own command buffer on Roblox's queue, marked so scene detection ignores
  the effects' passes. Depth is passed only when a scene pass ended since the previous
  present, so a menu never samples a finished game's depth.

The choice is `ApplyEffectsAfterUI` in `ReShade.ini`'s `[PRISMSHADE]` section, the "After
UI" checkbox on Home, or `PS_FX_STAGE=after-ui|before-ui` for one launch. `ps_fx_render`
takes the caller's stage and returns before touching the frame key when it is not the
chosen one, so the two stages never alternate the effects' frame format.

After UI, effects change Roblox's UI as they do on Windows, and they render into the 8-bit
drawable, so switching stages rebuilds the enabled effects for the new format. Before UI
keeps the UI untouched but not ReShade's colours.

Before the after-UI stage may become the default, an in-game run must show, with the
`PS_FRAME_CAPTURE` and `PS_FX_CONTROL` controls: a probe effect's written values arriving
unchanged in the captured frame, DisplayDepth aligned with the scene, a switch between
stages in both directions without a fault, a menu screen without depth, and MSAA and
non-MSAA scenes. The devs decide the default after that run.

Decision, 2026-09-25: the in-game run on a 4x MSAA scene passed the first three controls
(PLAYBOOK). The devs keep effects on the scene grade, before the UI, by default: Roblox's
UI must stay intact, because players reject effects drawn over it, and the devs do not
want effects on the finished frame. The after-UI stage remains an opt-in for those who
want ReShade's exact colours at that cost.
