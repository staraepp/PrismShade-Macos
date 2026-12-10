# ADR 0043: Render target slots after a gap are not bound, and the zero-read rule follows

Status: proposed

Date: 2026-10-10

## Context

A ReShade pass can name up to eight render targets (`RenderTarget`, `RenderTarget0` to
`RenderTarget7`). ReShade binds them from slot 0 up to the first empty slot
(`runtime.cpp`, v6.8.0: `for (; render_target_count < 8 && !pass.render_target_names[render_target_count].empty(); ++render_target_count)`),
and a pass whose slot 0 is empty draws to the back buffer alone
(`if (pass.render_target_names[0].empty())` binds `back_buffer_rtv`). A name in a later slot
after a gap is never bound.

`PSFXBuild.mm` and the compiler's output-kind table already followed that rule. The ADR 0021
rule did not: `ps_fx_pass_renders_to` looked at every slot, so a texture named only in a slot
after a gap counted as "rendered to in this pass", and a sampler on it was bound to the
texture that reads zero.

Scatter (`Scatter1`) is the effect that showed it. Its last pass names `NoiseTex` in
`RenderTarget1`, leaves slot 0 empty and samples `NoiseTex`. In ReShade the pass draws to the
back buffer and reads `NoiseTex` as it is. PrismShade read zero, and the sweep of the devs'
library against real ReShade 6.8.0 showed a frame that changed by 91.7 of 255 on average where
ReShade changed it by 2.978. After the change PrismShade changes it by 2.983. Scatter reads the
`timer` uniform, so single pixels still differ (mean 3.25 of 255), while the size of the effect
agrees.

## Decision

- `ps_fx_pass_renders_to` stops at the first empty slot, as ReShade's binding does. A texture
  only named after a gap is not a render target of the pass, so a sampler on it keeps its
  texture.
- Textures in the slots ReShade binds are unchanged: a sampler on one of them still reads
  zero (ADR 0021), which is what Direct3D 11 gives ReShade too.
- ADR 0021 stays accepted. This ADR narrows what counts as "the pass renders to the texture"
  to the targets ReShade binds.

## Consequences

- Effects that name a later slot after a gap (Scatter is the one found in the library) read
  their texture as ReShade does. Nothing else in the 546 files that compile changed
  compilation: the compile check gives the same 545 of 546 as before.
- The compiler still reports ReShade's X3020 for the cases that remain (a texture in a bound
  slot that the pass also samples).
- Measured headless on an Apple M2 Pro against a reference ReShade run.
  Not verified in game.

## Verification

- `prismshade_fx_unit_tests`: `test_render_target_slots` checks that a texture named only in
  slot 1 and a texture named in slot 2 after an empty slot 1 are not bound, and, as controls,
  that slot 0 and slot 1 are bound when slots 0 and 1 are both named, which keeps the ADR 0021
  behavior for the bound targets.
- `prismshade_fx_semantics_check`: `check_render_target_slots` renders a pass that names
  `Stored` only in `RenderTarget1`. The pass draws to the back buffer and reads `Stored` as
  itself (0.25 + 0.5 = 0.75), and the control, a pass with `RenderTarget = Stored` that samples
  it, reads zero (0.5). Restoring the old loop makes the unit test fail twice and the semantics
  check once.
- Real ReShade 6.8.0 against PrismShade on `Scatter1`, the size of the effect: 91.7 against 2.978 of
  255 before, 2.983 against 2.978 after (pixels still differ through the `timer` uniform).
