# Deband — implementation plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Terminal debanding pass for PrismShade. Removes quantization contouring from the
sqrt-encoded RGB10A2 scene target after every other stage has had its say.

## 1. Why this feature belongs here, and why it must be last

The scene target is `RGB10A2Unorm` carrying gamma-2.0 (sqrt) encoded HDR. That is
1024 codes per channel across the whole tonal range. Three things in this engine
widen the gap between adjacent codes until it becomes a visible contour:

- **Colour grading.** Log-space wheels, S-curve contrast and levels stretch tonal
  regions. A 3-code sky gradient stretched by a contrast curve becomes a 9-code
  gradient with two-thirds of the intermediate values missing.
- **LUTs.** A 33-grid table interpolated trilinearly is itself a piecewise-linear
  approximation; coarse tables contour on their own.
- **Auto exposure and tonemapping.** Both remap codes non-uniformly.

Everything that creates banding runs inside or before the composite, so the deband
pass must run **after the composite**. Sharpening already owns the post-composite
slot and amplifies band edges (a band edge is exactly the kind of low-amplitude
step an unsharp operator finds), so deband must run **after sharpening too**. It
is the terminal stage of the whole chain.

It also stays in the **encoded** domain. The sqrt encoding is already perceptual,
so a threshold expressed in code steps is perceptually uniform, and no decode
round trip is paid. This is the same argument that moved sharpening out of the
composite; see the lesson "Sharpen the presented image, not the pre-grade copy".

### The subtlety that decides the whole design

Averaging taps produces a value **between** two codes. The target is still 10-bit,
so that value snaps straight back onto a code and the band returns unchanged.
Smoothing alone is a no-op on an integer target.

Deband therefore is not "blur the flat regions". It is **reconstruct the true
value, then randomize the quantization error so the reconstructed value survives
as a spatial average**. Dither is not a finishing touch here; it is the half of
the algorithm that makes the other half visible. The dither control ships enabled
and its "Off" position is labelled as diagnostic only.

## 2. Placement in the pipeline

Today `PSRenderPass.mm` retargets the composite so that whichever pass is last
performs the write into the scene texture, which is what keeps sharpening free of
an extra full-res copy. Deband extends the same chain by one link.

    composite -> [sharp_target] -> sharpen -> [deband_target] -> deband -> scene

Four gate combinations, all of them one write into `scene` and no extra blits:

| sharpen | deband | composite writes | sharpen writes  | deband writes |
|---------|--------|------------------|-----------------|---------------|
| off     | off    | scene            | -               | -             |
| on      | off    | sharp_target     | scene           | -             |
| off     | on     | deband_target    | -               | scene         |
| on      | on     | sharp_target     | deband_target   | scene         |

`composite_target` becomes `sharp_active ? sharp_target : (deband_active ? deband_target : scene)`
and the sharpen destination becomes `deband_active ? deband_target : scene`.

Cost when both are on: one extra full-res `RGB10A2Unorm` target, 31 MB at
3840x2042. Allocated only while deband is enabled and released the moment it is
not, matching `release_sharp_targets` / `release_clarity_targets`.

### Interaction with other debug views

Sharpening already refuses to run when another feature's debug view is active,
because those paths return a diagnostic image an edge operator would corrupt. The
same rule applies to deband, and `other_debug_active` in the sharpen gate gains
`debandDebugView` so the two terminal diagnostic paths cannot fight over the
image. Exactly one of them may own the frame.

### Interaction with film grain and output dither

Grain is applied inside the composite before the sqrt re-encode, so deband sees a
grained image and its flatness test sees grain as detail. This is handled
honestly rather than papered over: the detection signal is optionally
low-passed first (`debandPrefilter`, the same "blur first" idea flash3kyuu_deband
uses), so grain raises the noise floor of the test rather than defeating it. The
panel says so in a hint line: heavy grain already masks banding, and the two are
alternatives, not partners.

`cgDither` (the composite's one-LSB triangular noise) and deband's dither are the
same job done at two points. When deband is enabled the panel shows a note that
the composite dither is redundant; it is not force-disabled, because doing so
would make a config load change a slot the user did not set.

### Repeated grades per present

The scene signature matches about 2.5 times per present, so like the composite and
like sharpening, this pass runs more than once per frame. Deband is naturally
tolerant of that: a second evaluation over an already-flattened region finds all
taps nearly equal and moves the pixel by almost nothing, so the smoothing half is
self-limiting. The dither half does re-apply. With amplitude capped at one code
the accumulation is bounded and below the visible threshold, and the ramp probe
in §8 measures the per-grade delta so the claim is checked rather than asserted.

Caching the pass per present the way SSR does would be wrong here: the composite
rewrites the scene texture on every grade, so a skipped deband would simply lose
the deband for that grade.

## 3. Algorithm

One fragment shader, `prismshade_deband`, reading the previous link's output at
texture(0) and depth at texture(1).

Per iteration `i` in `[0, iterations)`:

1. **Pick a tap radius.** `radius_i = range * (i + 1) / iterations` - narrow to wide,
   in pixels scaled off screen height (`range / 1080.0`), so a window resize keeps
   the look. Radii shrink across iterations: the first pass reaches far to find
   the true value of a wide band, later passes clean up narrow ones.
2. **Pick a tap direction.** A per-pixel hash of `(pixel coordinate, iteration,
   frame phase)` gives an angle. The taps are placed on a rotated cross, never on
   an axis-aligned grid, because axis-aligned taps on a horizon-parallel band all
   land inside the same band and read it as flat.
3. **Take the taps** by sample mode:
   - mode 0, **Line**: 2 taps, the pair either side of centre. Cheapest.
   - mode 1, **Square**: 4 taps, the reference pattern.
   - mode 2, **Mixed**: 4 taps plus the average of the two axes. Best quality,
     and the default.
4. **Flatness test.** Convert centre and taps to a luma plus two chroma
   differences. The region is flat when every tap is within `thresholdY` of the
   centre in luma and within `thresholdC` in chroma, with thresholds expressed in
   **code steps** (`lsb = 1.0 / 1023.0`) because that is the unit banding is
   actually reasoned about in. The test is a `smoothstep` over
   `[threshold, threshold * (1 + gradientGuard)]` rather than a binary compare, so
   the mask does not pop between neighbouring pixels as the scene moves.
5. **Reconstruct.** `mix(centre, mean(taps), flat_weight * strength * masks)`.
6. **Clamp.** The total move is limited to `maxDelta` code steps. This is the
   safety rail that stops a mis-detected soft gradient from being dragged
   somewhere it does not belong.

After the loop, **dither**: triangular noise, amplitude `ditherAmount` code steps,
by mode - ordered Bayer 8x8 (stable, zero shimmer, faint pattern), white
triangular (a hash pair, cheapest), or hash-scattered blue-noise-ish (best
perceptually). Animated mode advances the noise phase from `ssrFrameIndex`, which
already steps exactly once per present in the drawable hook and wraps at 4096. No
new counter, and no risk of stepping the phase 2.5 times a frame - which the
lesson log already records as the way animated jitter turns into full-screen
shimmer.

**Early out.** If iteration 0 finds the neighbourhood not flat, later iterations
are skipped. On detailed geometry most pixels exit after the first tap set, so the
worst case (open sky) and the typical case differ by roughly 2x. Branch divergence
inside a quad is the only waste and it is small.

**Masks.** All computed from the depth texture the sharpen pass already binds:
- `skyBoost` multiplies strength where reversed-Z depth reads exactly 0. Sky is
  where banding lives and where there is no real detail to protect, so this
  defaults to a genuine boost rather than a fade.
- `shadowBoost` raises strength in the lower tonal range, where a stretched
  gradient has the fewest codes to work with.
- `highlightProtect` pulls strength back near clipping.
- `depthFade` optionally ramps strength with distance for the case where only
  distant fog-free haze bands.

## 4. Param contract

Twenty floats appended to `PSParams`, after `dirtSoftness`. Twenty is a multiple
of four, so the MSL mirror's 16-byte rounding stays satisfied and the existing
static assert holds. Each gets a `PS_PARAM_ROW` in `PSParamTable.h`, none marked
volatile, so every one persists into a config by name.

| # | name | UI label | range | default | unit / meaning |
|---|------|----------|-------|---------|----------------|
| 1 | `debandEnabled` | Deband | 0/1 | 0 | master gate |
| 2 | `debandStrength` | Strength | 0..1 | 0.85 | blend toward the reconstruction |
| 3 | `debandRange` | Range | 4..64 | 24 | max tap radius, px at 1080p |
| 4 | `debandIterations` | Iterations | 1..4 | 2 | tap sets, shrinking radius |
| 5 | `debandThresholdY` | Luma threshold | 0.5..16 | 3.5 | code steps |
| 6 | `debandThresholdC` | Chroma threshold | 0.5..16 | 3.0 | code steps |
| 7 | `debandSampleMode` | Pattern | 0..2 | 2 | Line / Square / Mixed |
| 8 | `debandGradientGuard` | Detail guard | 0..1 | 0.35 | soft-knee width on the flat test |
| 9 | `debandDitherMode` | Dither | 0..3 | 3 | Off / Ordered / White / Scattered |
| 10 | `debandDitherAmount` | Dither amount | 0..3 | 1.0 | code steps |
| 11 | `debandAnimate` | Animate noise | 0/1 | 1 | phase from `ssrFrameIndex` |
| 12 | `debandPrefilter` | Grain tolerance | 0..1 | 0.5 | low-pass on the detection signal |
| 13 | `debandSkyBoost` | Sky boost | 0..2 | 0.6 | extra strength where depth == 0 |
| 14 | `debandShadowBoost` | Shadow boost | 0..2 | 0.5 | extra strength in the low range |
| 15 | `debandHighlightProtect` | Highlight protect | 0..1 | 0.4 | pull back near clipping |
| 16 | `debandDepthFade` | Distance fade | 0..1 | 0.0 | strength ramp with linear depth |
| 17 | `debandMaxDelta` | Max change | 1..32 | 8 | clamp on the move, code steps |
| 18 | `debandDebugView` | Debug view | 0..5 | 0 | see §6 |
| 19 | `debandSplitPos` | Split position | 0..1 | 0.5 | wipe seam |
| 20 | `debandPreset` | - | 0..4 | 0 | which preset is lit |

Matching `PS_SLOT_DEBAND_*` defines in `PSParamIndex.h`, defaults in
`ps_params_defaults`, and launch probes in `ps_params_set_defaults`:
`PS_DEBAND_ENABLED`, `PS_DEBAND_STRENGTH`, `PS_DEBAND_THRESHOLD`, `PS_DEBAND_RANGE`,
`PS_DEBAND_ITER`, `PS_DEBAND_DEBUG`.

**Contract freeze warning.** `PSParams.h` already carries a 41-float lens-flare
block (`streak*` / `ghost*` / `halo*` / `dirt*`) with env probes but no shader,
renderpass or UI wiring - another feature mid-flight. The lesson log records what
happens when two sessions append at once: the table names slots the struct does
not have. This append must not run concurrently with that one.

## 5. Renderpass integration

In `PSRenderPass.mm`, mirroring the sharpen block exactly:

- `g_deband_pipeline` built in the pipeline block against the scene colour format,
  and folded into the existing all-pipelines-valid check.
- `g_deband_target` plus its width/height/format, with `refresh_deband_if_needed`
  and `release_deband_targets` alongside the sharp ones.
- Gate: `params.enabled >= 0.5 && params.debandEnabled >= 0.5 && (strength > 0 ||
  ditherAmount > 0 || debugView > 0.5) && !other_debug_active`. When the gate is
  shut the target is released and nothing is allocated or encoded - the same
  property the sharpening probe proves with `PS_SHARP_AMOUNT=0`.
- Lock shape is the one every feature block follows and the one whose violation
  produced an `_os_unfair_lock_recursive_abort`: lock, refresh, copy handles to
  locals, unlock, then encode. No encode under `g_resource_lock`, no nesting.
- Sources list `{ deband_input, depth_source }` through `blit_fullscreen_list`.
- `probe_deband` on the 300-frame tick writing `/tmp/prismshade_deband.txt`, and
  a `DEBAND target WxH` line into `/tmp/prismshade_scene.txt` on allocation.
- `ps_render_deband_state(float *applied_fraction, float *max_run)` in
  `PSRenderPass.h`, following `ps_render_dof_state`, so the panel can show live
  numbers without the UI reaching into engine internals.
- The existing perf line gains `deband=%d dbstr=%.2f dbiter=%.0f`.

Estimated cost at 3840x2042, mode Mixed, 2 iterations: 8 colour taps plus one
depth tap per pixel, which is the same fetch count the shipped sharpen pass pays.
Expect 0.2-0.4 ms, less on detailed scenes because of the early out.

## 6. UI and UX

New tab **Deband**, appended after **Sharpness** so tab order continues to follow
pipeline order. Same construction as every other panel: `feature_header_row`,
`section_header` groups, `slot_slider` / `slot_combo` / `slot_checkbox`, right
click on any slider to reset that slot, and an advanced window for the controls
that do not earn main-panel space.

### Main panel

**Presets** (`preset_row`, four buttons, lighting `debandPreset`)
- *Light* - strength 0.6, threshold 2.5, range 16, 1 iteration. Insurance, no risk.
- *Sky* - strength 0.9, threshold 4.5, range 40, 2 iterations, sky boost 1.2. For
  the case this feature exists for.
- *Strong* - strength 1.0, threshold 6, range 48, 3 iterations. Heavy grades.
- *Grain veil* - strength 0.5, dither 1.6, scattered noise. Leans on noise rather
  than reconstruction, for scenes where detail must not be touched at all.

**Detection** - Luma threshold, Chroma threshold, Range, Iterations. Thresholds
read in code steps with a `%.1f` format and a hint line: "Steps of the 10-bit
target. Raise until bands disappear, lower if fine gradients lose shape."

**Strength** - Strength, Max change, Detail guard.

**Noise** - Dither mode combo, Dither amount, Animate checkbox. Hint under Off:
"Diagnostic only - without dither the reconstruction quantizes straight back onto
the codes it came from."

**Readout** (`stat_row_fmt`, the pattern the DoF focus readout uses) - target
size, taps per pixel derived from pattern and iterations, and the measured
debanded fraction and ramp run length from `ps_render_deband_state`. This turns an
invisible feature into one with a number attached, which is the whole UX problem
with debanding: users cannot tell whether it is doing anything.

**Compare** - the split wipe, same shape as `sharp_split_row`, with the hint "Left
of the seam is debanded, right is the untouched image."

### Advanced window ("Deband advanced")

- *Sampling* - Pattern combo, Grain tolerance, with the note about grain and
  banding being alternatives.
- *Masking* - Sky boost, Shadow boost, Highlight protect, Distance fade, all
  wrapped in the depth-unavailable `BeginDisabled` guard the sharpen panel uses,
  with the same "these apply once you are in a game" line.
- *Debug* - view combo and split position.

### Debug views

0. Off
1. **Banding finder** - local contrast amplified about 32x around the neighbourhood
   mean. Bands become obvious stripes. This is the view that lets a user find
   banding at all, and it works with the feature at strength 0, so it doubles as
   the before image.
2. **Flat mask** - white where the flatness test passed.
3. **Applied delta** - the move, centred on mid grey and amplified.
4. **Split screen** - the wipe.
5. **Test ramp** - a synthetic 10-bit quantized horizontal gradient, debanded by
   the live settings. Deterministic, independent of what is on screen, and the
   basis of the measurement in §8.

### UX details that matter

- The whole panel is disabled, not hidden, when the feature is off, so the
  controls stay discoverable.
- Threshold sliders show code steps, not normalized floats. A user tuning deband
  thinks in "how many steps of banding am I seeing".
- Iterations is an int slider, not a float, because 2.5 iterations is meaningless.
- Presets write `debandPreset` so the active one stays lit after a config load.
- Every slot persists by name, so a saved look carries its deband settings and a
  config written before this feature existed loads with deband simply absent and
  defaulted off - which is exactly what the name-keyed config store is for.

## 7. Performance

| lever | effect |
|-------|--------|
| Pattern Line vs Mixed | 2 taps vs 8 taps per pixel |
| Iterations | linear in taps, but the early out reclaims most of it off-sky |
| Early out | detailed scenes exit after iteration 0 |
| Gate | strength 0 and dither 0 allocates nothing and encodes nothing |
| Target | one extra full-res target only while enabled and sharpening is also on |

There is deliberately no half-resolution mode. Debanding at half res and upscaling
reintroduces interpolation contours, which is the artifact being removed.

## 8. Verification

No screenshots. Structural, measured, with a control.

**The ramp probe is the centrepiece.** Debug view 5 renders a synthetic gradient
quantized to 10 bits, then debands it with the live settings. `probe_deband` blits
one 256-pixel row of the result into a shared buffer on the 300-frame tick and the
completion handler computes, from the raw codes, the number of distinct values and
the longest run of identical values. Written to `/tmp/prismshade_deband.txt`
alongside the params that produced it, because a live user at the panel can change
settings mid-run and a reading that does not carry its inputs proves nothing.

    deband pid=NNN 3840x2042 ramp distinct=NN maxrun=NN applied=0.NN
       strength=... thresholdY=... range=... iter=... dither=... mode=...

- **Banded control**: `PS_DEBAND_ENABLED=1 PS_DEBAND_DEBUG=5 PS_DEBAND_STRENGTH=0`
  gives a large `maxrun` - the untouched staircase.
- **Debanded reading**: the same run at `PS_DEBAND_STRENGTH=1` must collapse
  `maxrun` toward 1 and raise `distinct`.
- **Prove it can fail**: with the dither stage stubbed out, `maxrun` must stay
  high even at strength 1, because reconstruction alone re-quantizes. Restore, and
  it must drop again. That failing state is the direct experimental proof of the
  claim in §1 and is worth reporting in both directions.
- **Idle control**: `PS_DEBAND_ENABLED=1 PS_DEBAND_STRENGTH=0` with no debug view
  must produce **no** `DEBAND target` line at all, which proves the gate never
  allocates or encodes.
- **Positive control that measurement ran**: the `DEBAND target WxH` line in
  `/tmp/prismshade_scene.txt` and the pid on every probe line.
- **Pipeline control**: `/tmp/prismshade_sharp.txt` must still show its target at
  the same size with deband on, proving the retarget chain did not break
  sharpening.
- **Validation control**: `/tmp/rbx_launch.log` clean of Metal validation errors,
  which is what catches a mismatched MSL mirror or an unbound texture argument.

The centre-pixel `changed` flag in `/tmp/prismshade_pixels.txt` is a weak signal
here and is treated as such: on HOME the 3D scene is not redrawn, so the graded
output persists and re-enters as the next before-pixel, exactly as the sharpening
lesson records. Read values, not the flag. The ramp probe exists precisely because
it does not depend on scene content and works on HOME.

## 9. Work order

One worker. The change spans params, shader, renderpass and UI, which §7 requires
be kept in one pair of hands.

1. `engine/params/PSParams.h` - append the 20 floats after `dirtSoftness`.
2. `engine/params/PSParamIndex.h` - 20 `PS_SLOT_DEBAND_*` defines.
3. `engine/params/PSParamTable.h` - 20 rows. The static assert is the gate; if it
   fires, the append is wrong, and it does not get worked around.
4. `engine/params/PSParams.mm` - defaults and the six env probes.
5. `engine/shader/shade.metal` - mirror the 20 floats field-for-field in the MSL
   `PSParams`, then add `prismshade_deband` and its hash / Bayer / flat-test helpers.
6. `engine/renderpass/PSRenderPass.mm` + `.h` - pipeline, target lifetime, the
   retarget chain, `other_debug_active`, `probe_deband`, `ps_render_deband_state`,
   perf line.
7. `ui/PSOverlay.mm` - tab entry, panel, advanced window, presets, reset.
8. Build, inject, run the §8 control matrix.
9. Docs in the same turn as the code: `CLAUDE.md` (§Current design intent wiring
   list, §How it works step 5, §State, plus new lessons), `docs/PLAYBOOK.md` §5
   diagnostics list and §9 env probes, `docs/ARCHITECTURE.md`, `engine/README.md`.

New lessons to bank when this lands:

- Reconstruction without dither is a no-op on an integer target - the averaged
  value quantizes straight back onto the code it came from. Dither is half the
  algorithm, not a finish.
- Axis-aligned deband taps read a horizon-parallel band as flat. Rotate the tap
  cross per pixel from a hash.
- Deband runs after sharpening, not before: an unsharp operator finds a band edge
  and amplifies it, and debanding first would just hand it a cleaner edge to
  sharpen back into a contour.

## 10. Rejected alternatives

- **Fusing deband into the sharpen pass.** Saves a pass and a 31 MB target, but
  the taps would read the unsharpened source while the write carries the sharpened
  value, so the flatness test would describe an image that is not the one being
  written. Halos at edges. Rejected on correctness.
- **Debanding before grading.** Cheapest place to sit, and wrong: most of the
  banding this feature exists to remove is created by the grade, the LUT and the
  tonemap, all of which run later.
- **Half-resolution deband.** Reintroduces interpolation contours, which is the
  artifact being removed.
- **Caching one evaluation per present, as SSR does.** The composite rewrites the
  scene on every grade, so a skipped deband loses the deband for that grade.
- **Force-disabling `cgDither` when deband is on.** It would make a config load
  silently change a slot the user set. A hint line in the panel instead.

## 11. What shipped, and where it diverged from this plan

Implemented and verified 2026-08-19. The plan held on placement, the param contract, the
chain retarget and the UI shape. Five things changed under measurement.

**The ramp probe needed a second metric, and that changed the headline number.**
The plan proposed distinct-value count and longest run as the measurement. Measured, those
two respond ONLY to the dither: with strength pinned at 0, turning dither on alone moved
distinct from 12 to 174. They prove noise reached the target, not that the value was
reconstructed. `probe_deband` therefore also averages the row in 8-pixel blocks - which
cancels the dither and leaves the staircase - fits a least-squares line to those block
means and reports the RMS residual in code steps as `linerr`. That number moves only with
reconstruction. The two halves of the algorithm now report on separate, mutually blind
metrics:

| strength | dither | distinct | maxrun | linerr |
|----------|--------|----------|--------|--------|
| 0        | 0      | 12       | 24     | 0.456  |
| 0        | 1      | 174      | 5      | 0.459  |
| 0.85     | 0      | 69       | 15     | 0.159  |
| 0.85     | 1      | 173      | 7      | 0.149  |

**The test pattern was wrong twice before it measured anything.** The first ramp stepped 4
codes, above the 3.5 step default luma threshold, so the flat test never engaged and all
four cells read identically. The second stepped every 5.9 px, which the probe's own 8 px
block average erased before the measurement saw it. The shipped ramp is 64 steps of 2 codes
- bands about 20 px wide - which is both what a graded sky actually bands at and inside the
shipped defaults, so the built-in measurement exercises the settings the user gets.

**The plan's claim that reconstruction alone is a no-op was too strong.** Reconstruction
alone does move pixels onto different codes (distinct 12 -> 69). What it cannot do is
remove the staircase without the dither carrying the sub-code detail through the write, and
that is what the linerr column measures. The design consequence is unchanged and the
dither still ships on by default with its Off position labelled diagnostic.

**Env probes moved out of `ps_params_set_defaults`.** The first run read `enabled=0` under
an `PS_DEBAND_ENABLED=1` launch because a startup config loads afterwards and resets every
slot it was written too early to know about. The probes now live in `ps_params_apply_env`,
called from the injection constructor after `ps_config_apply_startup` - the ordering
`ps_lut_startup` already used. This was silently defeating every feature's probe, not only
this one.

**Sample mode 2 is 8 taps, not 4, and is not the default.** Mixed adds the four diagonals
rather than reducing to the same cross, so the ladder is Line 2 / Square 4 / Mixed 8 taps
per iteration. The default is Square with 2 iterations, which lands at 13 taps per pixel
including the prefilter and the depth fetch - comparable to the shipped sharpen pass. Sky
and Strong presets select Mixed.

One UX guard was added that the plan did not anticipate: reach is `range * height / 1080`,
and when it lands under the band width the pass runs, pays for every tap and changes
nothing. With the test ramp active the readout now says so in as many words.

### Controls on file

- `DEBAND target 1512x920` in `/tmp/prismshade_scene.txt`; idle
  (`PS_DEBAND_ENABLED=1 PS_DEBAND_STRENGTH=0 PS_DEBAND_DITHER=0`, no debug) emits none while
  GRADE lines keep climbing.
- Zero Metal validation errors with deband and sharpening both active, and both target
  lines present, which is the three-link chain encoding correctly.
- Config store: 404 params, 35 volatile, 369 saved, all 20 deband rows saved. A config
  written before this feature loads with `unknown=0` and the deband keys simply missing.


## 12. Audit remediation (Opus audit, same day)

An independent audit of the shipped engine code found eight correctness defects, four
optimizations and five quality ceilings. What was acted on, and what it measured.

### Fixed

- **Sky and shadow boost were dead over ~90% of their range.** Both multiplied a blend
  weight that is consumed as `saturate(flat * mask_gain)`; at the shipped strength of 0.85
  anything past ~0.18 produced a bit-identical image, so the Sky preset's 1.2 was
  indistinguishable from 0.13. They now scale the detection thresholds instead, which is
  the lever that actually matters: classify more of the frame as flat. `mask_gain` is
  strength x highlight protect x distance fade, clamped to 1.
- **The detection statistic rejected the mid-slope of every gradient.** `max |tap - centre|`
  on a smooth ramp reads slope x radius, so it grows with the legitimate gradient: at
  defaults anything steeper than 3.5 codes / 24 px was refused outright - which is an
  ordinary graded sky. The statistic is now the second difference over symmetric pairs,
  `|t+ + t- - 2*reference|`, identically zero for a linear ramp of any slope and large only
  at a step or a corner. The first difference survives as a loose 8x hard reject so a real
  high-contrast edge is still protected. This is the single largest quality change here and
  it costs nothing - it reuses taps already fetched. Measured on the ramp probe: `linerr`
  0.440 -> 0.124 at the DEFAULT range of 24, where the old statistic needed range 40 to
  reach 0.159.
- **Pair-based detection also fixed two related defects**: the prefilter previously
  low-passed only the centre and not the taps (so it cut noise 0.8x, not the implied 0.5x),
  and `max` over N taps grows with N, so Mixed (8 taps) detected strictly *less* flat area
  than Line (2 taps) - the higher quality mode was the more conservative detector.
- **The gate opened for a pass that could not change a pixel.** Selecting Dither = Off sets
  the mode, not the amount, so Strength 0 + Dither Off still allocated a full-res target and
  encoded a full-screen no-op. The gate now tests the mode as well.
- **`debandThresholdY == 0` disabled the whole feature while `debandThresholdC == 0`
  disabled only the chroma test** - opposite conventions for the same input, reachable via
  `PS_DEBAND_THRESHOLD=0` which writes both. Zero now means "test disabled" on both.
- **The split wipe compared two images the user never sees.** Turning it on stood sharpening
  down for the whole frame, so the "after" half was deband-without-sharpen. View 4 is now
  excluded from the stand-down, since unlike views 1/2/3/5 it returns real scene content.
- **The sky test read through a linear depth sampler.** `raw_depth <= 0.0` is a strict
  compare on an interpolated value, so a one-texel seam along every horizon silhouette lost
  its sky classification - exactly where sky banding is worst. Point sampler now.
- **Dither was applied coherently 2-3 times per present.** The phase is per-present but the
  grade runs ~2.5x per present, so the same noise field was added k times: amplitude scales
  with k, not sqrt(k). In flat regions the next grade's smoothing takes most of it back; in
  detailed regions nothing does, and k varies frame to frame, so the noise floor there
  flickered between 2 and 3 codes. Dither is now scaled by `saturate(flat_peak)` - detail
  does not need dither anyway.
- **The tap offsets spilled to private memory.** `float2 offsets[8]` indexed by a runtime
  loop counter left an `alloca [8 x <2 x float>]` and a dynamic GEP per tap in the compiled
  IR, because both loop bounds are runtime params so the compiler could neither unroll nor
  promote. Rewritten as pair functions returning a struct: `alloca` count in
  `prismshade_deband` is now **0**, verified with `metal -O2 -S -emit-llvm`.
- **`deband_hash` used `fract(fast_sin(...))`** with an argument reaching ~1.6e5 at a 4K
  drawable, where float32 resolves it to ~0.008 rad and the fast sine's argument reduction
  is looser still - the tap rotation degraded toward the bottom-right of the frame. Now an
  integer hash on `uint2`.
- **Dither spectrum.** Ordered mode carried a factor of two, so it was 2 codes p-p of
  rectangular noise on a 10-bit target - visible screen door. Scattered mode summed two
  shifted copies of the same IGN field, which produces triangular amplitude statistics but
  destroys the low-discrepancy spatial ordering that made IGN worth using; it now pairs one
  IGN sample with one independent hash. The phase is wrapped with `fmod(frame, 64)` because
  `ssrFrameIndex` runs to 4095 and the dither pattern coarsened progressively as it climbed.
- **The depth fetch is now conditional** on a depth-derived mask actually being armed.

### The ceiling that was raised

`g_sharp_target` and `g_deband_target` were both allocated at `scene.pixelFormat` =
RGB10A2Unorm, so the chain rounded the graded image to 10 bits, let sharpening amplify the
band edges that rounding created, rounded again, and only then asked deband to reconstruct
what the pipeline had just thrown away. Both are now RGBA16Float, with `prismshade_fragment`
and `prismshade_sharpen` compiled against that attachment format as well and selected per
frame by the target's actual format. The banding this pipeline creates for itself no longer
forms; deband is left doing the job it is genuinely needed for - contouring inherited from
the 10-bit source and from the 33-grid LUT. Gated on `width * height <= 2.5 Mpx`, because
the chain touches these targets about five times at full res and at a 4K drawable the extra
traffic outweighs the precision. `DEBAND target ... handoff=rgba16f` in
`/tmp/prismshade_scene.txt` reports which path a run took.

### Measured after the rework (1800x1130, default Range 24)

| strength | dither | distinct | maxrun | linerr |
|----------|--------|----------|--------|--------|
| 0        | 0      | 10       | 29     | 0.440  |
| 0        | 1      | 126      | 17     | 0.480  |
| 0.85     | 0      | 61       | 16     | 0.124  |
| 0.85     | 1      | 133      | 11     | 0.160  |

The factorial separation still holds - distinct/maxrun move only with dither, linerr only
with reconstruction - and reconstruction is now materially better at a smaller reach.

### Deliberately not done

- **Once-per-present evaluation of the pass** (~60% saving). The audit is right that the
  plan's stated reason for rejecting it was wrong - the retarget is already dynamic, so a
  skipped grade can simply point the previous link at `scene`. But it needs the grade index
  within a present, which is only known from the *previous* present's count, so a present
  whose count drops leaves a frame un-debanded. The dither gating above removes the defect
  that made this urgent. Worth measuring later, not worth shipping unmeasured.
- **Richardson extrapolation across two radii** to cancel the h^2 bias of the estimator on a
  curved gradient. Real, and correctly identified - and the audit's observation that a
  weighted least-squares plane fit buys nothing here (for symmetric taps the LS intercept
  *is* the arithmetic mean) is worth recording. But the coefficients 4/3 and -1/3 raise
  noise variance ~1.9x, so it needs its own measurement pass.
- **Moving film grain after deband.** Correct in principle - grain is a dither, and applying
  it before detection means it fights the flat test at roughly 82 codes per unit of grain.
  But it is an existing user-facing param applied pre-tonemap where the highlight mask
  shapes it, and moving it changes its look. The panel now warns when `grain > 0.02` that
  detection is compromised, with the actual code figure.
