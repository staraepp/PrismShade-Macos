# ADR 0026: Effects survive GPU resets they did not cause, and read only what non-Apple drivers answer

Status: accepted

Date: 2026-10-01

## Context

The testers' trouble is on Intel Macs with AMD GPUs running macOS 26, and the devs do not
want a diagnosis loop with them. What other Metal projects have met on those GPUs was read
instead (docs/REFERENCES.md: MoltenVK's release notes, wgpu, Apple's forums and
documentation), and three of their findings apply to PrismShade's code as it stood.

1. When any process faults the GPU or macOS restarts it, every command buffer in flight is
   discarded as an "innocent victim" (`kIOGPUCommandBufferCallbackErrorInnocentVictim`),
   and a process can lose the GPU outright (`MTLCommandBufferErrorAccessRevoked`). macOS 26
   on AMD Macs restarts the GPU on its own more often than Apple silicon does. ADR 0019's
   fault attribution treated every failed command buffer as the effects' doing: it turned
   off the effect changed last, saved the preset without it, and after three such frames
   stopped effects until a reload. On those Macs that is a slow, silent switch-off.
2. MoltenVK carries workarounds for Metal counter sets on Intel Iris Plus (a use-after-free
   in the driver when `counterSets` is read repeatedly, versions 1.1.11 and 1.2.1) and for
   AMD's 10.15 blit timestamps. PrismShade reads `counterSets` to time techniques, a readout
   the Statistics page shows and nothing depends on.
3. Only Intel and AMD GPUs offer `Depth24Unorm_Stencil8`, and a game may pick it there.
   The effects runtime accepted `Depth32Float` and `Depth32Float_Stencil8` only, so depth
   on such a Mac would be refused with no path to work. MoltenVK's testing found Min and
   Max depth resolves correct for 24-bit and 32-bit depth and broken for 16-bit on some
   2016 MacBook Pros, which is why 16-bit stays unprobed.

## Decision

- A failed command buffer whose error is `AccessRevoked` or whose description names an
  innocent victim is logged as a GPU reset the effects did not cause and is otherwise
  ignored: no technique is turned off, nothing is saved, the failure count does not move
  (`ps_fx_gpu_error_blames_effects`, `PSFXSafety.{h,cpp}`). Timeouts, page faults, memory
  errors and plain internal errors are still the effects' to answer for.
- Technique GPU times use counter sets on Apple GPUs only. Elsewhere the Statistics page
  shows no GPU time and the log says why.
- `Depth24Unorm_Stencil8` is accepted as scene depth and probed for the Max resolve like the
  32-bit formats (ADR 0025). The probe reads each resolve through a `depth2d` sample into a
  float target, the path the runtime itself reads depth by, instead of a raw blit whose
  layout for packed 24-bit depth is undocumented. Apple GPUs cannot create the format, and
  asking is a validation failure rather than a nil, so the probe declines there without
  trying.

## Consequences

- A tester whose GPU macOS restarts keeps their effects; the journal shows the discarded
  frames. A GPU that keeps resetting shows as repeated discards, not as effects quitting.
- GPU times per technique are not available on Intel or AMD Macs. Frame GPU time, which the
  load limit uses, comes from the command buffer's own timestamps and is unaffected.
- On an AMD or Intel Mac that gives a 24-bit depth buffer, depth effects can now work; the
  `DEPTHRESOLVE` line says whether the probe passed. Not verified on any such GPU.
- The error classification matches a description string Apple does not document as stable;
  the unit test holds the strings seen in the wild. A changed wording would fall back to the
  old behaviour (blame the effects), never the other way.
