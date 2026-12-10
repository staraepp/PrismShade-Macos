# ADR 0027: Intel and AMD GPUs compile effects with precise transcendentals

Status: accepted

Date: 2026-10-01

## Context

Metal compiles `exp`, `log`, `pow`, `sin`, `cos`, `tan` and the other transcendentals as fast
approximations unless `MTLCompileOptions.mathFloatingPointFunctions` asks for the precise
ones (macOS 15 and later). `mathMode`, which PrismShade already sets to relaxed so that
infinities and NaN survive, does not cover these functions. The fast versions are each
vendor's own: the MLX project documents `fast::tanh` returning NaN past 44 on one GPU where
`precise::tanh` saturates to 1, and results differ between Apple, AMD and Intel GPUs. ReShade
effects were written against D3D, whose intrinsics are close to correctly rounded.

The devs verified the look of every effect on Apple silicon with the fast versions. A change
there would need every look re-checked in game, which the devs asked not to do. The testers'
problems are on Intel Macs with AMD and Intel GPUs, where no look has been verified yet.

## Decision

- On a GPU outside Apple's family (`supportsFamily:MTLGPUFamilyApple1` is false), effects
  compile with `MTLMathFloatingPointFunctionsPrecise`. Apple GPUs keep the fast functions.
- The log's `MATH functions=precise|fast on <GPU>` line, written when the first frame picks
  the Metal language version, says which a session got.
- Below macOS 15 the option does not exist and nothing changes.

## Consequences

- An effect looks the same on an Intel or AMD Mac as its author's D3D version for the parts
  that depend on transcendentals, at the cost of those functions being slower there. Those
  GPUs are also the slower ones; the load limit (ADR 0019) still pauses effects that take too
  long.
- Apple silicon is untouched: same options, same compiled code, same looks.
- One effect may now look different on the two GPU families where its author relied on a
  fast approximation's quirk. That is the D3D look on Intel and AMD, and the verified one on
  Apple silicon.
- Not verified on any Intel or AMD GPU; the build machine is Apple silicon, where the branch
  is not taken.
