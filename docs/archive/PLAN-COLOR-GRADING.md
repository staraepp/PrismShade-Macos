# Color grading suite — implementation plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Target: RoShade-parity creative grading (qUINT_lightroom, PD80_01A/01B, LevelsPlus,
MinimalColorGrading, HSLShift, SCurve) as a first-class PrismShade feature, with a
grading-desk UI and a measured performance budget.

## 1. Measured starting state (verified this session, not assumed)

- `engine/params/PSParams.h` already carries the primitive grade floats: `exposure`,
  `contrast`, `saturation`, `temperature`, `tint`, `lift[4]`, `gamma[4]`, `gain[4]`,
  `tonemap`, plus the finishing set (`vignette`, `grain`, `chroma`, `sharpen`, bloom).
- `engine/params/PSParamTable.h` holds **112 rows** = 112 floats = 28 blocks of 4. New
  parameters therefore start at **slot 112**.
- `engine/shader/shade.metal` `prismshade_fragment` applies, in order: exposure (`exp2`),
  `white_balance` (naive per-channel gain), `apply_cdl` (gain -> lift -> `pow(1/gamma)`),
  then the lighting block (legacy SSAO, AO/IL, GI, SSR), then linear contrast about a
  0.18 pivot, global saturation, bloom, sharpen, chroma, tonemap, vignette, grain,
  sqrt re-encode.
- **No grading control exists in the UI.** The tab bar is Home / Occlusion / Reflections /
  Global illum / Exposure. Every grade float above is unsurfaced, at its default, and
  already name-keyed for configs. This is the empty-UI invariant doing its job: the
  feature is half-built in the engine and entirely unwired.
- `lift[3]` / `gamma[3]` / `gain[3]` (the `liftW` / `gammaW` / `gainW` rows) exist, are
  saved, and are read by nothing.
- `lut` and `godrays` are dead slots: named, saved, referenced by no shader code.

So this is a **wiring plus depth** job, not a from-scratch feature: surface what exists,
correct the math that is wrong, and append what parity genuinely needs.

## 2. Gap analysis against the RoShade sources

| RoShade capability | PrismShade today | Required work |
| --- | --- | --- |
| Colorimetric white balance (CCT + Duv) | `temperature` as a naive +R/-B gain | Planckian locus -> CAT02 chromatic adaptation, CPU-built 3x3 |
| S-curve contrast (SCurve, PD80 curves) | single linear pivot multiply | log-pivot contrast with independent toe / shoulder |
| Levels (LevelsPlus) | none | black/white in, black/white out, midpoint gamma |
| 3-way color wheels (lightroom) | global ASC CDL only | range-weighted shadows/mids/highlights on the existing lift/gamma/gain, luma via the unused W components |
| Vibrance and range saturation (PD80_01B) | one global saturation | vibrance + per-range shadow/mid/highlight saturation |
| HSL per-band shift (HSLShift) | none | 8 hue bands x (hue shift, saturation, luma) |
| Channel mixer (PD80_01A) | none | 3x3 mixer + monochrome mode |
| Split toning | none | shadow tint, highlight tint, balance, strength |
| Local contrast / clarity | none | unsharp against the existing bloom mip chain (nearly free) |
| Output quality | direct sqrt encode | gamut-aware clip, tonemap hue restore, ordered dither |

## 3. Architectural decisions

### 3.1 Grade position relative to lighting (decision, with the risk stated)

Today white balance and CDL run **before** the AO / GI / SSR block, so bounce light and
reflections are added after the primary grade and escape it entirely. A grading suite must
grade the finished image. **Move white balance, offset and the wheels to immediately after
the SSR block**, keeping `exposure` where it is (exposure is the camera, and auto exposure
already meters the pre-grade intermediate — moving it would close a feedback loop the AE
design deliberately keeps open).

Risk: any config saved with non-default lift/gamma/gain will render slightly differently
after the move. Accepted, because the current order is the bug; call it out in the load
path notes rather than adding a compatibility switch that would double the shader paths.

### 3.2 Working space

Creative ops belong in log, not linear HDR. The existing lesson holds — linear HDR luma
keeps most geometry below 0.3, so display-referred thresholds never engage. Chain:

    linear (post-lighting)
      -> white balance (3x3 CAT02)      linear
      -> channel mixer (3x3)            linear      folded into the same 3x3
      -> offset                         linear
      -> log encode (AgX-style pivot)
      -> wheels (range-weighted LGG)    log
      -> contrast S-curve, toe, shoulder log
      -> levels                          log
      -> HSL bands                       log
      -> vibrance + range saturation     log
      -> split toning                    log
      -> log decode
      -> tonemap (existing selector)     linear -> display
      -> hue restore, fade, clarity, gamut clip
      -> dither -> sqrt encode

`cgCurveMode` keeps a "linear pivot (legacy)" option so the current look stays reachable.

### 3.3 Collapse every linear matrix op onto the CPU

White balance, channel mixer and the linear part of saturation are all 3x3 matrices. Build
**one** 3x3 on the CPU each frame in `PSRenderPass` and ship it in twelve **volatile**
param slots. The shader does one `float3x3` multiply instead of reconstructing a Planckian
locus per pixel. Volatile means configs never store it and a load never stamps it, exactly
like `aeCurrentEV`.

### 3.4 Optional baked 3D LUT (the performance ceiling)

Everything from the log encode onward is a pure function of color. Bake it once into a
32x32x32 RGBA16Float 3D texture with a `prismshade_lut_bake` compute kernel, dispatched only
when a hash of the grade params changes, and let the composite replace roughly 200 ALU ops
with one trilinear fetch. `cgLutEnabled` selects the path; `cgLutAmount` cross-fades the
graded result against neutral, which doubles as a global grade-intensity control.

The LUT is a fast path, not the source of truth: the ALU chain stays, and a headless self
test compares the two per build (section 7).

### 3.5 Scopes without a stall

A histogram needs atomics, so it is a compute pass over the quarter-res pre-grade
intermediate into a `device atomic_uint[3][256]` buffer, read back through a 3-deep ring
exactly like the AE readback. It is dispatched **only** while the Color tab is open and
scopes are enabled (the UI writes a volatile request slot the renderpass reads). Never in
the default path, and never with a `waitUntilScheduled`.

## 4. Parameter contract (append-only, 104 new floats, 26 blocks of 4)

Appended at slot 112. Every row gets a name in `PSParamTable.h` or the build fails.
No fog. Nothing reordered. `lut` and `godrays` stay dead rather than being repurposed --
a slot that changes meaning silently corrupts every config that names it.

    B1   cgEnabled          cgPreset          cgSplitView        cgSplitPos
    B2   cgTempK            cgTintDuv         cgWbStrength       cgWbMode
    B3   cgOffsetR          cgOffsetG         cgOffsetB          cgOffsetMaster
    B4   cgWheelMode        cgWheelStrength   cgRangeShadow      cgRangeHighlight
    B5   cgContrast         cgContrastPivot   cgToe              cgShoulder
    B6   cgCurveMode        cgHighlightRoll   cgShadowLift       cgFade
    B7   cgVibrance         cgSatShadows      cgSatMidtones      cgSatHighlights
    B8   cgHueShiftRed      cgHueShiftOrange  cgHueShiftYellow   cgHueShiftGreen
    B9   cgHueShiftCyan     cgHueShiftBlue    cgHueShiftViolet   cgHueShiftMagenta
    B10  cgHueSatRed        cgHueSatOrange    cgHueSatYellow     cgHueSatGreen
    B11  cgHueSatCyan       cgHueSatBlue      cgHueSatViolet     cgHueSatMagenta
    B12  cgHueLumRed        cgHueLumOrange    cgHueLumYellow     cgHueLumGreen
    B13  cgHueLumCyan       cgHueLumBlue      cgHueLumViolet     cgHueLumMagenta
    B14  cgMixRR            cgMixRG           cgMixRB            cgMixGR
    B15  cgMixGG            cgMixGB           cgMixBR            cgMixBG
    B16  cgMixBB            cgMixEnabled      cgMono             cgMixAmount
    B17  cgSplitShadowR     cgSplitShadowG    cgSplitShadowB     cgSplitBalance
    B18  cgSplitHighR       cgSplitHighG      cgSplitHighB       cgSplitStrength
    B19  cgLevelsBlackIn    cgLevelsWhiteIn   cgLevelsBlackOut   cgLevelsWhiteOut
    B20  cgLevelsGamma      cgClarity         cgClarityRadius    cgDither
    B21  cgGamutClip        cgHueRestore      cgLutEnabled       cgLutAmount
    B22  cgScopeMode        cgScopeSource     cgDebugView        cgIsolate
    B23  cgMatrix0..3                                                    VOLATILE
    B24  cgMatrix4..7                                                    VOLATILE
    B25  cgMatrix8..11                                                   VOLATILE
    B26  cgFlags            cgLutDirty        cgScopeReady       cgPad    VOLATILE

Existing slots the suite drives rather than duplicating: `exposure`, `contrast`,
`saturation`, `temperature`, `tint`, `lift[0..3]`, `gamma[0..3]`, `gain[0..3]`, `tonemap`,
`vignette`, `vignetteRadius`, `grain`, `chroma`, `sharpen`. The wheels write the existing
lift/gamma/gain including the previously unused W component, which becomes the per-wheel
luma offset.

Struct grows 112 -> 216 floats (864 bytes). `setFragmentBytes` limit is 4 KB: comfortable.
The MSL mirror in `shade.metal` gets the identical 26 appended blocks, field for field.

## 5. UI design

New **Color** tab, inserted directly after Home (most-used feature first), built from the
existing idiom: `feature_header_row` for the master toggle + advanced window + reset,
`section_header` collapsibles, `preset_row` chips, `slot_*` helpers.

### 5.1 Main tab (fits without scrolling at the default window size)

- **Presets** — two rows of four chips: Neutral, Cinematic, Warm Film, Cold Noir /
  Vibrant, Teal and Orange, Bleach Bypass, Vintage. Each is a `cg_apply_preset` writing a
  named set of slots, same shape as `ssr_apply_preset`.
- **Tone** — Exposure, Contrast, Toe, Shoulder, Highlight rolloff, Shadow lift, Fade, with
  a **live curve preview** above them: 128 CPU samples of the same tone function drawn with
  `ImDrawList`, so the toe and shoulder are visible while dragging rather than guessed.
- **Color** — Temperature in kelvin on a gradient-backed slider (the track is painted with
  the actual Planckian color so the control shows what it does), Tint, Vibrance,
  Saturation.
- **Wheels** — three trackballs (Shadows / Midtones / Highlights) drawn as hue-saturation
  discs with a draggable puck and a luma slider beneath, writing lift / gamma / gain plus
  the W component. Double-click resets the wheel, shift-drag is fine adjust.
- **Scopes** — RGB histogram plus clipped-shadow and blown-highlight percentages, with a
  before/after source toggle. Collapsed by default; opening it is what enables the compute
  pass.
- **Compare** — split-view wipe with a draggable divider, and a hold-to-preview neutral
  button.

### 5.2 Advanced window (`Color advanced`, tabbed, same pattern as the other features)

- **Curves** — levels black/white in, black/white out, midpoint gamma, curve mode.
- **HSL** — eight band rows, each a color swatch plus hue / saturation / luma sliders,
  with a per-band solo preview that isolates the band's mask in the viewport.
- **Mixer** — the 3x3 grid with per-row normalise buttons and a monochrome toggle.
- **Split tone** — shadow and highlight color pickers (`ColorEdit3` over three slots),
  balance, strength.
- **Output** — tonemap selector, gamut clip mode, hue restore, dither, LUT bake toggle and
  amount, with the measured bake time shown next to it.
- **Debug** — debug view selector (Off / Grade only / Clipping false-color / Band mask /
  Log space), isolate, scope source.

### 5.3 New reusable widgets (all land in `ui/`, all usable by the existing tabs)

1. `slot_color_wheel(label, slot_r, slot_g, slot_b, slot_w)` — the trackball.
2. `slot_temperature_slider(label, slot)` — gradient-painted track.
3. `curve_preview(width, height)` — CPU evaluation of the tone chain.
4. `histogram_widget(bins, mode)` — RGB or luma, with clipping readout.
5. `slot_color_edit(label, slot_r, slot_g, slot_b)`.
6. `slot_slider_bipolar(label, slot, low, high, format)` — centre tick, double-click to
   reset to the parameter's default, modified-dot when off default.

Item 6 needs one small engine addition: `float ps_params_default_slot(int slot)` in
`engine/params/PSParams.{h,mm}`, reading a static `ps_params_defaults` snapshot. Every
existing tab gets double-click-to-reset for free once it exists.

## 6. Work breakdown (ordered, with dependencies and file ownership)

A change spanning engine, shader, params and UI goes to ONE worker (playbook section 7).
Phases 1-3 are that worker in sequence; phase 4 can be a second worker only after the
contract in phase 0 is frozen and merged.

- **Phase 0 — freeze the contract.** Append the 26 blocks to `PSParams.h`, the mirror in
  `shade.metal`, the slot macros in `PSParamIndex.h`, the rows in `PSParamTable.h`, and the
  defaults in `PSParams.mm`. Add `ps_params_default_slot`. Build. The static assert passing
  is the gate: nothing else starts until it does.
- **Phase 1 — shader.** Restructure the tail of `prismshade_fragment` into the section 3.2
  chain; add `prismshade_lut_bake` (compute) and `prismshade_scope` (compute). Every block behind
  a uniform branch on a CPU-computed flag bit, so a neutral grade costs a handful of
  compares.
- **Phase 2 — renderpass.** Per-frame CPU build of the 3x3 and `cgFlags`; the 3D LUT
  texture, dirty hash and bake dispatch; the histogram buffer and readback ring; the env
  probes; `/tmp/prismshade_grade.txt`.
- **Phase 3 — UI.** The six widgets, the Color tab, the advanced window, the presets, the
  reset function.
- **Phase 4 — verification** (section 7).
- **Phase 5 — docs.** `CLAUDE.md` (how it works, state, diagnostics list, new lessons),
  `docs/PLAYBOOK.md` sections 3 / 5 / 9, `docs/ARCHITECTURE.md`, `engine/README.md`. Code
  and docs move together or the work is incomplete.

## 7. Verification (headless, every claim with a positive control)

No screenshots. Every result comes from a `/tmp` artifact, and every clean result is paired
with something in the same artifact proving the measurement ran.

New env probes, mirroring `PS_AO_ENABLED` and friends:
`PS_CG_ENABLED=1`, `PS_CG_PRESET=<n>`, `PS_CG_TEMP=<kelvin>`, `PS_CG_DEBUG=<n>`,
`PS_CG_LUT=0|1`.

New artifact `/tmp/prismshade_grade.txt`: the resolved 3x3, `cgFlags`, LUT bake count and
bake milliseconds, and the ALU-vs-LUT delta from the self test.

1. **Neutral identity (the load-bearing test).** `PS_CG_ENABLED=1` with every grade slot at
   default must leave the image bit-identical: `changed=0` in
   `/tmp/prismshade_pixels.txt`. Positive control in the same run: `PS_CG_TEMP=3200`
   produces `changed=1`. A grading suite whose neutral is not an identity is broken, and
   this is the one property that is fully checkable without a display.
2. **Prove the test can fail.** Force `cgContrast` to 1.05 in the neutral run and confirm
   `changed=1`, then restore and confirm `changed=0`. Report both states.
3. **LUT equivalence.** After each bake, evaluate both paths over a fixed 512-color set on
   the GPU and log the max absolute delta. Gate: below 1/512. This is what keeps the fast
   path honest.
4. **Cost.** `/tmp/prismshade_perf.txt` A/B, `cgEnabled` 0 vs 1, same scene, same other
   features off. Budget: ALU path at or under +0.15 ms per composite, LUT path at or under
   +0.03 ms. Remember the composite runs about 2.5 times per present, so the per-frame cost
   is 2.5x the per-composite number -- budget against the `FRAME` cadence in
   `/tmp/prismshade_fps.txt`, never against `GRADE #N`.
5. **Scope gating.** With the Color tab closed, the histogram dispatch count in
   `/tmp/prismshade_grade.txt` stays at zero while `OVERLAY #N` climbs -- absence with its
   control.
6. **Config round trip.** Save a wild grade, reset to defaults, load, and confirm every
   `cg*` non-volatile slot returns; `/tmp/prismshade_config.txt` must show
   applied = 100 saved cg rows, unknown = 0, missing = 0, and no volatile slot written.
7. **Validation clean.** Zero Metal validation errors in `/tmp/rbx_launch.log`, with the
   PrismShade load banner quoted as the control that the dylib actually loaded.
8. The look itself is the one thing that needs eyes: the user confirms visually in a game.

## 8. Risks and mitigations

- **Register pressure.** `prismshade_fragment` already carries DoF, bloom, AO, GI and SSR.
  Another ~200 ALU ops plus HSL can spill and cost more than the arithmetic suggests.
  Mitigation: uniform gating, and the LUT path as the escape hatch. Measure, do not assume:
  the phase 4 A/B is what decides whether the LUT path becomes the default.
- **Order change breaks existing configs' look.** Stated in 3.1, accepted deliberately.
- **HSL banding at low bit depth.** The scene target is RGB10A2Unorm; hue-band saturation
  boosts expose quantisation. `cgDither` exists for exactly this and defaults on.
- **Preset sprawl.** Eight presets is the cap. Anything beyond that belongs in a saved
  config, which is already a shipped feature.

## 9. Explicitly out of scope

Fog (permanently excluded). External `.cube` LUT loading. A drag-editable spline curve
widget (parametric toe/shoulder covers it at a fraction of the parameter cost). Retiring
the dead `lut` and `godrays` slots. Any change to the AO, GI, SSR or AE feature paths
beyond the ordering move in 3.1.
