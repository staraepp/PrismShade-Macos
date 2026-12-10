# ADR 0044: Float counter loops keep Direct3D's trip count

Status: proposed

Date: 2026-10-10

## Context

Effects write loops such as `for (float s = 0.0; s <= 1.0; s += 1.0 / 20.0)`. Evaluated as
IEEE single precision, the counter reaches 1.0000001 after 20 additions, so the body runs 20 times.
Direct3D, and so ReShade, runs it 20 times.

The sweep of the devs' effect library against real ReShade 6.8.0 found `HDRMotionBlur` 35 of 255 away from ReShade at
default values: ReShade returned the frame unchanged (effect size 0.000), PrismShade returned it
1.2 times brighter (effect size 35.000). Its blur loop sums `Sampled / 20.0` over a float counter
loop, and with no motion vectors every sample is the same pixel, so the sum is the pixel times the
number of passes through the loop. A copy of the effect that counts the passes showed 25 in
PrismShade and 20 in ReShade.

The cause is the GPU compiler, not the translation. The generated Metal source has the loop
exactly as written (`for (float s = 0.0; s <= 1.0; s += 0.05)`), and the LLVM IR that
`xcrun metal` writes for it keeps a single induction variable, one add and one compare. The count
changes later, when the GPU back end unrolls the loop and merges the exit tests of the copies:
five copies per test gives 5 x 5 = 25. That merge needs reassociation of the counter's float adds,
which Metal's relaxed and fast math modes allow (the runtime compiles effects with relaxed math on
macOS 15 and later, and macOS 14 gets fast math). Measured on the real effect on an Apple M2 Pro:

| Metal setting | passes through the loop |
|---|---|
| relaxed (the runtime's mode) | 25 |
| fast | 25 |
| safe | 20 |
| relaxed, with `#pragma clang fp reassociate(off)` | 20 |

A stand-alone loop of the same shape did not unroll in any of the modes, and neither did four
closer copies of the loop body in scratch effects, so whether a loop is affected depends on what
else the compiler sees. The pragma removes the one permission the merge needs and keeps every other
relaxation. The library has at least 17 files with a float counter loop in a one-line `for`
header (`HDRMotionBlur`, `PPFX_SSDO`, `PPFX_Bloom`, CShade `cBlur` and `cFlow`, the `AmbientLight`
legacy shader and others). qUINT MXAO and SSR have float counter loops too, but they step by
whole numbers (`i++`, `i += 1.0`), which a float holds exactly, so they run the same count on
every compiler. The sweep found one effect that disagreed, because the others were not unrolled
this way at their defaults.

## Decision

- When the generated Metal source of an entry point has a loop whose counter is a float or half
  and whose step is not a whole number (`s += 0.05`, `s += step`, or any step the check cannot
  read), `#pragma clang fp reassociate(off)` is inserted after `using namespace metal;`. Sources
  without such a loop are not changed, and neither are sources whose float counters step by whole
  numbers.
- The check is on the generated source, so a counter loop that SPIRV-Cross cannot write as a `for`
  header is not covered. None is known in the library.

## Consequences

- `HDRMotionBlur` matches ReShade: mean difference 35.000 before, 0.000 after (max 0).
- The devs' MXAO and SSR get no pragma: every entry point of the two reports no pragma in the
  compiled source, and their output against ReShade is as before (mean 0.000 on the six `ssr_default`
  and `ssr_work` rows, 0.001 to 0.002 on `both_work`). For scale, a scratch build that put the pragma
  on every shader measured, on 1280x720 (mean of three runs): SSR 1.72 to 1.83 ms (6%) and MXAO
  11.13 to 11.50 ms (3%). That is the most a shader that does get the pragma can be expected to lose,
  and the reason the pragma is not added everywhere.
- Effects that other float counter loops disagreed on without anyone seeing it now run the
  Direct3D count. Their look changes toward ReShade's.
- Setting it back is the single call `with_strict_reassociation` in `translate_entry_point`
  (`engine/reshade/PSFXCompiler.cpp`).
- Measured headless on an Apple M2 Pro, against a reference ReShade run. Not
  verified in game, on other GPU families, or on macOS 14, where the compiler may not know the
  pragma (unknown pragmas are ignored with a warning) and fast math stays on.

## Verification

- `prismshade_fx_unit_tests`: `test_strict_reassociation` compiles a float counter loop and an
  integer counter loop and a float loop that steps by whole numbers. The first has the pragma once,
  ahead of the shader code, only in the entry point that has the loop; the other two have none.
  Making `with_strict_reassociation` return its input makes the unit tests fail twice, and making the
  step check always report an inexact step fails the whole-number control.
- Real ReShade 6.8.0 against PrismShade on `HDRMotionBlur`: effect size 0.000 against 35.000 before,
  0.000 against 0.000 after; counting the passes in a copy gives 25 before and 20 after.
- The devs' MXAO and SSR preset and the six-technique preset against real ReShade: unchanged
  (see Consequences).
