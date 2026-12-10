# ADR 0041: The back buffer honors SRGBWriteEnable and SRGBTexture, as ReShade does

Status: proposed

Date: 2026-10-10

## Context

ReShade hands an effect the frame's raw bytes. A sampler that declares `SRGBTexture = true`
reads them through an sRGB view, which decodes them, and a pass that declares
`SRGBWriteEnable = true` writes through an sRGB view, which encodes them. The 8-bit RGBA and
BGRA frame formats have such a view; 10-bit and 16-bit float frames do not, so both flags do
nothing there.

PrismShade did this for textures an effect creates itself (`srgb_view`) and ignored both flags
for the back buffer. A pass with no `RenderTarget` wrote the frame in the plain format, and a
sampler on `BackBufferTex` read the plain texture.

The devs asked for presets to look like they do in ReShade on Windows. A sweep of 120 effects
from the devs' library, run through real ReShade 6.8.0 and PrismShade on the same synthetic
frame, found a group
that disagreed by 15 to 60 of 255 on average: `PiecewiseFilmicTonemap`, CShade's `cBloom` and
`cLipse`, `PPFX_SSDO`, `MMJCelShader`. Each declares `SRGBWriteEnable` on a pass that writes the
back buffer. In ReShade those frames come out sRGB-encoded (lighter), and in PrismShade they did
not.

A test copy of `PiecewiseFilmicTonemap` that writes known curve values into screen strips showed
it plainly. The curve is the identity for the default settings. Each strip stores half of the
value it shows, so the identity stores 0.125, 0.25 and 0.5 for the curve at 0.25, 0.5 and 1.0.
PrismShade stored exactly those. ReShade stored 0.388, 0.5375 and 0.7375, which are the sRGB
encodings (0.389, 0.537 and 0.735) of them. After this change PrismShade stored the same bytes
as ReShade in all eight strips.

The library has 62 effect files that mention `SRGBWriteEnable` and 61 that mention
`SRGBTexture`, out of 554 (counted by grep over `~/Library/Application Support/PrismShade/
Shaders`), and 38 `SRGBTexture` lines sit within four lines of a `BackBufferTex` reference. The
effects in the devs' current `Work.ini` do not use either flag, so MXAO and SSR are not
affected.

## Decision

- A back buffer pass with `SRGBWriteEnable` renders into an sRGB view of the frame when the frame
  format has one. The pipeline is built for that view format.
- A back buffer sampler with `SRGBTexture` reads an sRGB view of the effect color texture when
  the frame format has one.
- Frame formats without an sRGB variant ignore both flags, as ReShade does.
- The frame's sRGB view is created once per scene texture (kept on the permutation, keyed by
  the texture) and the color texture's view once per permutation, not per frame. The view only
  switches between the linear and the sRGB form of the same format, which needs no pixel format
  view usage.
- A pass whose sRGB view is missing at encode time is skipped rather than risk a format
  mismatch.

## Consequences

- Effects that use the flags on the back buffer now compute and look as they do in ReShade. In
  the sweep, `PiecewiseFilmicTonemap`, `CShade_AutoExposureBloom`, `CShade_ColorGrade`,
  `PPFXSSDO` and `MMJCelShader` went from a mean difference of 15 to 60 of 255 to 0.000, with
  a maximum of 1 on one of them.
- Presets that relied on the old output of those effects will change. They looked lighter or
  darker than on Windows before and look as they do on Windows now.
- The semantics check gained a back buffer sRGB check on an 8-bit frame, with controls: a pass
  without the flag stores the color as it is, a sampler without it reads bytes as they are,
  decode then encode is the identity, and a 10-bit frame ignores both flags. Removing the
  change makes two of those checks fail.
- Setting it back means passing the plain back buffer in the pass and binding the plain color
  texture; the flags stay parsed.
- Measured headless on an Apple M2 Pro, against a reference ReShade run. Not
  verified in game. The devs' present-stage frame is BGRA8, so the 8-bit path is the one a
  game frame takes. Before-UI frames (10-bit) are unchanged.
