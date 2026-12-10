# ADR 0042: An unwritten out parameter reads as zero, as it does in Direct3D

Status: proposed

Date: 2026-10-10

## Context

ReShade FX passes every user-function argument through a temporary variable, and an
argument declared `out` is not copied into it. Upstream's SPIR-V generator, which PrismShade
vendors, leaves that temporary undefined until the function writes it. A function that writes an
`out` parameter on some paths and not others therefore hands the caller an undefined value on
the others. NiceGuy's `NGLighting` is an example: its ray march sets `a = 1` only when the ray
hits, and the caller reads `a` afterwards either way.

Real ReShade on Windows compiles through Direct3D, where the unwritten value reads as zero.
In Metal the temporary is a register that still holds whatever an earlier pixel left, so
no-hit pixels read the values of hit pixels.

A controlled comparison of `NGLighting` with real ReShade 6.8.0 and PrismShade on the same
synthetic frame found:

- Depth, normals, roughness, accumulation, the blue-noise texture, the other two noise
  sources, the scene color and the low-resolution depth all matched exactly.
- The ray-marched reflection color differed (mean 134 against 84 of 255) and so did the
  final lighting (46.1 against 31.8). A ray march with a fixed noise value and a fixed
  mirror direction, in a test copy of the effect, differed in the hit flag on 24% of the
  pixels (mean 130.4 against 108.6) while the hit distance matched exactly.
- The vendored code generator declares the temporaries without a value. The Metal source it
  produced for the effect shows the three declarations (`float _2082; float _2083;
  float _2084;`) read after a call that writes only on a hit.

With the temporary stored zero before the call, the fixed-noise ray march matched real
ReShade (mean difference 0.004 and 0.005 of 255, up from 27 and 62), and the effect as a whole
went from a mean difference of 9.8 to 0.25 of 255 (maximum 44 to 18).

## Decision

- In the vendored front end (`third_party/reshadefx/effect_parser_exp.cpp`), the temporary for a
  parameter that is `out` and not `in` is stored zero at the call.
- The semantics check asserts it: a function that writes its out parameters only on the left
  half of the frame returns zero on the right half. Before the change the right half read the
  left half's values.
- `third_party/reshadefx/PATCHES.md` records the edit.

## Consequences

- Effects that leave an `out` parameter unwritten on some paths read zero there, as on
  Windows, rather than a value left by another pixel. Every call with an out-only parameter
  gains one store of zero; where the callee writes the parameter on every path the store has
  no effect on the result, and Metal's optimizer can drop it.
- Presets that use such effects change: they looked as the undefined value made them look
  and look as they do on Windows now. `NGLighting` is the one found so far; the corpus
  sweep will show whether others change.
- This diverges from upstream's SPIR-V output on purpose. ReShade's own Vulkan and OpenGL
  backends keep the undefined value; the reference the devs compare against is Direct3D 11.
- Measured headless on an Apple M2 Pro against a reference ReShade run. Not run
  in game.
