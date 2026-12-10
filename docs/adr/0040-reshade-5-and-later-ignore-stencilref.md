# ADR 0040: Effects ignore StencilRef, as ReShade 5 and later do

Status: proposed

Date: 2026-10-10

## Context

An effect's pass can declare `StencilRef`. PrismShade handed that value to Metal as the stencil
reference, which is what the ReShade FX language documents. qUINT MXAO uses it: its first pass
writes reference 1 only where the AO is worth computing, and the AO passes test `EQUAL` to 1.
The first pass discards a pixel when its AO radius would be under one pixel (about 37 studs
away for the devs' working preset at 720p), or when it is past the fade end.

The devs asked for PrismShade to look like ReShade on Windows. A controlled comparison, with
real ReShade 6.8.0 and PrismShade fed the same synthetic color image and the same reversed-Z
depth buffer, showed one difference in MXAO: past that cutoff, real ReShade still darkens, and
PrismShade did not. Where the two disagreed, the AO term (MXAO debug view) read 248 to 254 in
real ReShade and exactly 255 in PrismShade, at 43 to 100 studs.

The cause is in ReShade, not in the translation. ReShade 4.9.1 applied the value
(`runtime_d3d11.cpp` passes `stencil_reference_value` to `OMSetDepthStencilState`). From
ReShade 5.0.0 to 6.8.0 the shared runtime (`runtime.cpp`) builds the depth-stencil state
without a reference value, and the D3D11 backend binds the state with reference 0. Every pass
therefore writes 0 and tests against 0 on a stencil cleared to 0, and `EQUAL` passes
everywhere. Of the pass fields the FX parser records, `stencil_reference_value` is the only one
`runtime.cpp` never reads. A two-pass test effect (pass one discards the right half and replaces with
reference 1, pass two draws red where the stencil equals 1) drew red on the whole frame in real
ReShade 6.8.0. The same test drew only the left half in PrismShade before this change, and
matched ReShade exactly after it.

## Decision

- Every pass uses stencil reference 0, whatever `StencilRef` says. The parser keeps reading
  the value; `PSFXBuild.mm` does not pass it on.
- The semantics check asserts the ReShade 5 and later behavior: `EQUAL` against 0 draws
  everywhere on a cleared stencil, `NOTEQUAL` against 0 draws nowhere, and the stencil is
  still cleared at the first stencil pass of each technique run.

## Consequences

- MXAO now reaches as far as it does on Windows: up to its own fade end, not up to the
  one-pixel radius cutoff. For the devs' working preset that is out to about 165 studs instead
  of about 37. Distant surfaces get the same AO ReShade gives them, so a scene looks a little
  stronger in the distance than it did.
- Other effects that rely on a non-zero `StencilRef` to mask passes now behave as they do in
  ReShade 5 and later. They no longer mask. This matches Windows and differs from the
  language documentation and from ReShade 4.x.
- Setting it back is one line in `PSFXBuild.mm`: `built.stencil_reference = pass.stencil_reference_value;`.
- Measured, headless, on an Apple M2 Pro: with this change PrismShade and ReShade 6.8.0 differ
  by at most 21 of 255 on a few pixels (none above 2 on more than 0.00% of the frame) and by at
  most 0.002 of 255 on average in 18 preset and distance combinations. It was not run in Roblox.
- Not verified in game. The look of MXAO at a distance changes and needs the devs' eyes.
