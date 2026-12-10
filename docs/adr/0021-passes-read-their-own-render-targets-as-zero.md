# ADR 0021: Passes read their own render targets as zero

Status: accepted

Date: 2026-09-30

## Context

A ReShade pass can sample a texture it also renders to. ReShade's parser reports that as
error X3020 but still compiles the effect, and ReShade at the revision PrismShade follows
(`7bf9de8b33bc`, `source/runtime.cpp`) binds the texture's own view; what the pass then
reads is up to the graphics API. Direct3D 11, which Roblox renders with on Windows,
unbinds a texture from shader inputs when it becomes a render target, so the pass reads
zero. Metal leaves sampling a texture while rendering to it undefined.

ADR 0014 blocked techniques named OS_ after they froze testers' Macs, named this read as a
candidate cause, and left the engine unchanged. The 2026-09-30 codebase audit (B02) found
that the same read is reachable from any effect with such a pass: the compiler accepted
X3020 and `PSFXBuild.mm` bound the texture as both the sampled input and the attachment.
The effects the launcher installs include six: RadiantGI (`PCGI_One` pass 1), AdaptiveTint
(`AdaptiveTintDebug` pass 0), dh_uber_rt (`DH_UBER_RT` pass 14), mdapt (`MDAPT` pass 2),
Scatter (`Scatter1` pass 4) and SnowScape (`OS_SnowScape` pass 0). Refusing them would
drop popular effects that run on Windows.

## Decision

- A sampler whose texture is a render target of the same pass is bound to the 1x1 texture
  that stands in for missing semantics, which reads (0, 0, 0, 0), as an unbound Direct3D 11
  input does. `ps_fx_pass_renders_to` in `engine/reshade/PSFXCompiler.cpp` decides from the
  pass and the texture, not from effect or technique names.
- The compiler keeps ReShade's X3020 report and adds a warning per pass and texture saying
  the texture reads as zero, so the effect log explains what changed.
- `prismshade_fx_semantics_check` never encodes a pass that samples one of its own render
  targets, so a regression fails the check instead of reaching the GPU.
- The OS_ block from ADR 0014 stays until an OS_ effect has run on a spare Mac without a
  crash.

## Consequences

- These passes compute what they compute on Windows with Direct3D 11. Under ReShade's
  Direct3D 12 and Vulkan back ends the read is undefined there too, so a look tuned on
  those can differ.
- The read no longer depends on how Apple GPUs order a render target's writes against its
  reads, which removes the candidate cause ADR 0014 named for these effects; whether it
  was the cause of the freezes is still unknown.
- Effect logs show an X3020 error next to a warning for each such pass, while the effect
  runs.

## Verification

On 2026-09-30 (M2 Pro, macOS 27):

- `prismshade_fx_unit_tests`: a pass sampling its render target through two samplers, and
  a second texture, compiles; both samplers of the render target are bound to zero and the
  other texture is not; one warning names it; a pass drawing to the screen is not affected.
- `prismshade_fx_semantics_check`, 68 checks: a pass adding 0.25 to its own render target
  shows 0.25 after three frames, and the control, reading through a copy, shows 0.75. With
  the binding change removed, the check refused to render that pass and failed.
- The installed library compiled (541 of 542, as before) and listed the six passes above.

Not verified: any of these effects in the game, and whether the read caused the freezes.
