# ADR 0025: The depth resolve is checked on the GPU before it is forced

Status: accepted

Date: 2026-10-01

## Context

Roblox's scene pass on macOS is `Depth32Float`, 4 samples, with its store action set to throw
the depth away. The hook changes that pass so the depth survives: it attaches a single-sample
texture, sets the store action to `StoreAndMultisampleResolve` and the resolve filter to
`Max`, because the depth is reversed-Z and `Min` would pick the far sample (PLAYBOOK).

Metal has no query for which depth-resolve filters a GPU honours. Apple GPUs do; the code was
written and measured only on them. The testers' trouble is concentrated on a 2020 Intel iMac
with an AMD GPU, where nothing says that `Max` resolves as written, or at all. A GPU that
ignored the filter would give depth that looks plausible and is wrong at every edge, and the
depth effects built on it would be wrong without any diagnostic saying so. The hook changes
the game's own render pass, so a failure there is not local to one effect.

## Decision

- Before the hook forces the resolve on a pass, it asks `ps_depth_resolve_max_verified`
  (`PSDepthResolveProbe.{h,mm}`) for that device, depth format and sample count.
- The first ask runs a probe: an 8x8 multisample depth target is cleared to 0.2, one sample of
  every pixel is written with 0.8 (a fragment writing `[[sample_mask]]`), and the target is
  resolved once with `Max` and once with `Min`. Both centre pixels are read back. The probe
  passes only when `Max` returned about 0.8 and `Min` about 0.2, which a filter that was
  ignored (sample 0 gives 0.2) or swapped cannot do. The `Min` resolve is the negative control
  that shows the readback can tell the two apart.
- The result is remembered per device, format and sample count and logged once as a
  `DEPTHRESOLVE` line. A probe that fails, cannot run (the shader does not compile, the sample
  count is not supported, the GPU errors) or does not finish in 3 seconds counts as not
  verified.
- When not verified, the pass stays exactly as Roblox issued it, there is no resolved depth, and
  depth effects are off for that frame. The line says so. Color effects are not affected.
- Only `Depth32Float` and `Depth32Float_Stencil8` are probed: they are the only formats the
  effects runtime accepts as depth, and the probe reads a packed depth and stencil format with
  the depth-only blit option.

## Consequences

- On Apple GPUs the probe is one 8x8 pass at the first multisample scene pass, a few
  milliseconds including compiling the probe's shader from source. It returned 0.8 and 0.2 on
  an Apple M2 Pro for both formats at 2 and 4 samples (8 samples are not supported there).
- On an AMD or Intel GPU the probe either passes, and then the first journal says the filter
  was verified on that device, or fails and the journal says what it read. Either answer is
  evidence the devs did not have before. A false failure would switch depth effects off on a
  GPU that could have run them, and is visible in the same line.
- The probe renders through the same hooked encoder entry point as the game; its pass has no
  color attachment, so scene classification does not match it, as with the existing prime pass.
- `ps_depth_resolve_for` still primes and reads back its resolve target with two blocking
  waits on the render thread when the multisample depth size changes. That was not changed.
- Not verified on any non-Apple GPU or in a real Roblox session. The unit test runs the probe
  on whichever GPU the build machine has.
