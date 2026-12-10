# ADR 0066: Effect loops end after 16384 iterations

Status: accepted

Date: 2026-10-18

## Context

On 2026-10-18 the devs set qUINT MXAO's Sample Quality to Auto while playing Murder Mystery 2
and Roblox stopped responding until it was force quit. The session journal shows presents
frozen with no fault recorded.

Auto computes its sample count per pixel as `2 + floor(0.05 * MXAO_SAMPLE_RADIUS /
linear_depth)` (`qUINT_mxao.fx` line 403) with no upper bound. Effects read Roblox's raw
reversed-Z depth through ReShade's linearization, so the count grows without limit as
geometry comes close to the camera and is infinite at depth 0. At radius 13.681, measured on
an M2 Pro: raw depth 0.9 asks for 6159 samples, 0.99 for 67723, and 0.999 for 683368. At
480x254 a frame at 0.99 took 253 ms on the GPU; at the game's resolution such frames take
seconds.

ADR 0019's limits act when a command buffer completes. Effects are encoded into the game's
own command buffer, so a frame that never completes is never measured, and the game hangs
before any of those limits runs. Effect values are never clamped, so any effect whose loop
count comes from a value or from the frame can do the same.

A stop flag written by the CPU while a shader runs was measured too: on Apple GPUs a running
fragment loop did not reliably see the write, so it cannot bound a frame.

## Decision

The vendored ReShade FX parser gives every `for`, `while` and `do` loop a hidden counter.
The counter is set to zero where the loop starts and goes up once per iteration, and the loop
ends when its own condition is false or after 16384 iterations in one invocation (one pixel
or one compute thread), whichever comes first. The change is in `effect_parser_stmt.cpp`,
marked `PrismShade:` and listed in `third_party/reshadefx/PATCHES.md`.

- The cap is per loop and per entry, so nested loops each under the cap run as written, and a
  loop in a function starts again on each call.
- The counter goes up in the loop's continue block, so SPIRV-Cross still writes a plain `for`
  loop and the Metal compiler still unrolls loops with a constant bound.
- A loop cut short leaves the effect's result wrong for that pixel, not the frame stuck. The
  first such frame is slow enough for ADR 0019's 500 ms rule to turn off the effect changed
  last, with a notice, and save the preset without it; macOS may instead end the command
  buffer, which the same rule handles as a GPU error.
- 16384 is the devs' choice. No effect in the local library has a literal loop bound above it.

## Consequences

- MXAO on Auto close to the camera, measured in `prismshade_fx_runaway_probe`: 480x254
  frames at raw depth 0.99 take 70 ms instead of 253 ms, and at 0.999 and 1.0 (an infinite
  count) 87 ms and 50 ms. At 960x509 a frame at 0.999 takes 239 ms, so a full 1920x1018 frame
  is about one second, over the 500 ms rule.
- A loop that legitimately runs more than 16384 times per pixel or thread stops early. That
  differs from ReShade on Windows, where such a loop runs to the end or a driver timeout
  resets the GPU.
- Loops cost one more compare and add per iteration. The four effects timed at 1920x1018
  (MXAO, SSR, BloomingHDR, Clarity) are within run-to-run noise of their times before.
- With the count beside it, SPIRV-Cross declares a loop's own counter before the `for`
  (`float s = 0.0; uint c = 0u; for (; s <= 1.0 && c < 16384u; s += 0.05, c++)`), where ADR
  0044's check looked for `for (float`. The check now takes each variable a `for` steps and
  reads its type from its declaration. Across the 546 library effects that compile headless,
  the six that had the pragma keep it, qUINT MXAO and SSR still have none, and four more get
  it: `dh_Lain`, `dh_ambient_remove`, `dh_uber_rt` and `dh_undither`, whose float counters are
  declared before the loop and step by a uniform or another variable, the case ADR 0044's
  decision already names. Those four may lose a few percent of GPU time (ADR 0044's measure)
  and run Direct3D's loop count.
- The cap bounds one invocation, not a frame. A pass with many loops near the cap can still
  be slow; ADR 0019's limits remain the protection after the frame completes.
- `prismshade_fx_semantics_check` covers the cap for each loop kind, `continue`, function
  calls, and controls that stay under it. A Roblox run with MXAO on Auto has not been done.
