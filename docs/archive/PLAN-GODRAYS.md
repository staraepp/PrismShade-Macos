# God rays (radial light scattering) — implementation plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

> **SHIPPED 2026-08-19.** What landed differs from this plan in five places, each because
> the source had moved or a better choice appeared while executing:
>
> 1. **No separate 64x64 sun meter.** `prismshade_godray_prepare` is an MRT pass writing the
>    radiance pack AND the centroid meter from the same taps, so the chain is three passes,
>    not four, and the meter keys off provably the same emitter mask the march uses.
> 2. **`texture(16)`**, because lens flare shipped meanwhile and took 15.
> 3. **No aspect correction on the march direction.** A straight line in uv is a straight
>    line on screen; aspect belongs only on the circular measures (disc, edge fade).
> 4. **Debug views render in the COMPOSITE, not in resolve**, so a diagnostic image can
>    never enter the temporal history. Resolve keeps the emitter mask in alpha for view 2.
> 5. **44 params, not 40** (preset index, split position, dust amount, dust scale), and the
>    threshold default is 0.55 rather than 0.85 - the threshold is LINEAR and the scene
>    cannot exceed 1.0 before adaptation, which measured as `weight=0.00000`.
>
> Measured cost on a 1800x1130 scene, paired against the same build with the feature off:
> **+0.60ms** per present at Half / 24 taps / two pass, **+0.20ms** at Quarter / 20 taps /
> single pass.

Crepuscular rays: light shafts that emanate from the visible sun through the gaps in
geometry. The `godrays` slot has existed in the contract since the first build and no
shader has ever read it (`docs/FEATURE-PRIORITY.md` #17, "DEAD SLOT"). This plan wires it,
end to end, at the depth the AO / SSR / GI / DoF / sharpening features already ship at.

Explicitly NOT in this feature: fog and any distance-haze term (project invariant — the
only density here is the radial accumulation weight along a screen-space ray, there is no
depth-driven full-screen wash), camera-matrix sun projection (this hook has no verified
view matrix), lens flare (a separate feature that already owns its param rows and
`texture(15)`), and any change to existing bloom, AO, GI, SSR, DoF or AE behaviour.

## 1. The one hard problem, and the decision that solves it

Every textbook implementation starts with `sunScreenPos = projection * view * sunWorldPos`.
This hook has no verified camera or projection matrix — the same reason SSR runs
matrix-free temporal stabilization. So the sun position is **measured off the image**, not
projected:

**A 64x64 brightness-centroid meter, reduced by the mip chain, read back on the CPU.**
Each texel of `prismshade_sun_meter` writes `(w*uv.x, w*uv.y, w, brightness)` where `w` is the
emitter weight (bright AND sky). Mip averaging divides every channel by the same factor, so
the 1x1 top mip still satisfies `sun_uv = float2(r, g) / max(b, eps)` — a luminance-weighted
centroid survives plain mip reduction exactly. The AE meter already owns this whole shape
(64x64 target, `generateMipmapsForTexture`, 1x1 blit into a 3-deep ring of shared buffers,
`addCompletedHandler` resolve, wall-clock easing on a `CACurrentMediaTime` delta) — this
reuses it verbatim rather than inventing a readback path.

Two consequences that make this better than the textbook version:

- **The emitter mask is exceptionally clean on Roblox.** The sun is painted into the skybox,
  and reversed-Z sky reads exactly `0.0`, while every occluder reads greater than 0. So
  "emitter" is `raw_depth == 0 AND bright`, and "occluder" is everything else. No matrix, no
  guesswork, no per-object tagging.
- **An off-screen or occluded sun degrades instead of breaking.** The centroid clamps to the
  frame border and total weight collapses; `godrayCurrentConf` falls out of the same readback
  and scales the effect to zero smoothly. The classic implementation inverts and produces
  garbage when the sun goes behind the camera; this one simply fades.

## 2. The other architectural decisions

**(a) The rays get their own bright pass, keyed on `godrayThreshold`.** Reusing
`g_bloom_mips[0]` is free but chains the shafts to `bloomThreshold` and kills them whenever
`bloomIntensity == 0`. Same reasoning as the flare plan (a). One half-res pass is the price.

**(b) The prepare target packs PRE-MASKED radiance, which is what lets the march use mips.**
`rgb` = emitted radiance already multiplied by the emitter mask (so it is exactly zero on
geometry); `a` = the mask itself, at lod 0, for debug and for the optional shadow-softness
term. The march therefore samples only `rgb`, at a lod that grows with distance. Averaging
pre-masked radiance across a mip is an integral of radiance and is correct; the GI trap
(mip-averaged DEPTH describing a surface that does not exist) cannot occur here because the
march never compares a mip value against an lod-0 value.

**(c) Two-pass exponential march, not one long loop.** Pass one marches `N` taps with step
`s`; pass two marches the pass-one result with step `s*N` about the same centre. Radial
decay blurs compose, so `2N` fetches buy `N*N` effective samples. `godrayQuality` selects
single-pass (cheap, honest) or two-pass (default). This is where the visual quality comes
from: 24+24 taps reads like 576.

**(d) One evaluation per PRESENT; later grades reuse the cached result.** Roblox's scene
signature grades ~2.5x per present. Without the gate the chain is paid 2.5 times for an
identical image and the temporal EMA compounds against itself — the SSR lesson, exactly.
Key on `params.ssrFrameIndex`, the process-wide present token the drawable hook already
advances (`PSHooking.mm:684`), and store it in the volatile `godrayFrameToken`.

**(e) History first, animated jitter second.** Banding along the march is fought in this
order: interleaved-gradient-noise start offset -> soft-knee threshold -> `godrayShimmerGuard`
ceiling on any single tap -> and only then the EMA in `prismshade_godray_resolve`, which is
also what makes the animated jitter phase legal at all. Jitter phase advances once per
PRESENT, never per grade.

**(f) Added in LINEAR space, after the SSR block, BEFORE `cg_grade`.** Scattered sunlight is
scene light, so the grade must see it — the "grade after the lighting block" lesson.
Insertion point is `engine/shader/shade.metal:2249`, immediately before
`float3 ungraded = linear_color;`.

**(g) Plain bilinear upsample, not depth-aware.** AO/GI/SSR upsample depth-aware because
their signal is bound to surfaces. Shafts deliberately cross silhouettes; keying their
upsample on depth affinity would carve geometry edges into the light. This also means the
composite gains exactly ONE binding, `godray_tex` at `texture(16)` — debug views render
inside resolve, so the composite never grows a debug branch (`texture(15)` stays reserved
for the lens flare plan).

**(h) NOT faded by DoF coverage, by default.** AO, GI, SSR and sharpening all fade by
`1 - coverage` because they add pin-sharp detail onto defocused geometry. A shaft is a
low-frequency volume between the camera and the geometry; fading it by the geometry's CoC is
wrong. `godrayDofFade` exposes the choice and defaults to 0.

**(i) Exact-size targets, no 64px block rounding.** AO rounds to kill resize churn; SSR does
not, because padding changes the projection. Ray geometry is polar about a uv sun position,
so padding would shear every shaft. Exact size, accept the realloc.

## 3. Params — repurpose one slot, append 40 floats (10 rows of 4)

`godrays` (slot 30, currently defaulted to 0 and read by nothing) becomes the master enable,
keeping its name so any config already carrying the key stays valid. Precedent: the LUT
feature repurposed the dead `lut` slot the same way.

The 40 new floats append to `engine/params/PSParams.h` AFTER the lens-flare rows
(`dirtSoftness` is the current tail; the table currently counts 388 floats, so the append
base is slot 388). Mirror field-for-field in the MSL `PSParams` in `shade.metal`, one
`PS_SLOT_*` per field in `PSParamIndex.h` (plus `PS_SLOT_GODRAYS_ENABLED` for slot 30), one
`PS_PARAM_ROW` per field in `PSParamTable.h`, one default in `ps_params_defaults`.

    row  1  godrayIntensity 1.0    godrayThreshold 0.85   godrayDensity 0.85    godrayDecay 0.965
    row  2  godrayWeight 0.55      godrayExposure 0.25    godraySamples 24      godrayLength 1.0
    row  3  godrayRenderScale 0.5  godrayQuality 1        godrayMipBias 1.0     godrayDebugView 0
    row  4  godraySourceMode 0     godrayAnchorX 0.5      godrayAnchorY 0.28    godrayTrackSpeed 3.0
    row  5  godrayCurrentX (V)     godrayCurrentY (V)     godrayCurrentConf (V) godrayFrameToken (V)
    row  6  godrayTintR 1.0        godrayTintG 0.87       godrayTintB 0.66      godraySaturation 1.15
    row  7  godrayBlendMode 0      godrayDispersion 0.0   godrayEdgeFade 0.25   godraySkyOnly 1
    row  8  godrayTemporal 1       godrayHistory 0.82     godrayJitter 1.0      godrayDenoise 1.0
    row  9  godrayDepthClamp 0.0   godrayDofFade 0.0      godrayMaskSoftness 0.35  godrayDiscBoost 0.35
    row 10  godrayAnamorphic 0.0   godrayShimmerGuard 0.6 godrayMinConfidence 0.05 godrayFalloff 1.0

Row 5 is the ONLY volatile row — the engine measures and eases those four, a config must
never write or reset them. Everything else is `PS_PARAM_SAVED`, including
`godrayAnchorX/Y`, which is precisely why the live position is a separate pair: a saved look
must restore the user's manual anchor, never a stale measurement.

`godraySourceMode`: 0 = Auto (measured centroid), 1 = Manual (the anchor, dragged), 2 = Auto
with the anchor applied as an offset. `godrayBlendMode`: 0 = Add, 1 = Screen, 2 = Add with
soft ceiling. `godrayQuality`: 0 = single pass, 1 = two pass. `godrayRenderScale`: 1.0 /
0.75 / 0.5 / 0.25, default Half.

Units, so a resize cannot rescale the look (the DoF lesson): `godrayLength` is a fraction of
the sun-to-pixel distance (already resolution independent), `godrayEdgeFade` a fraction of
the half-diagonal, `godrayDispersion` a fraction of the march step. Nothing is in pixels.

No text keys — a shaft is fully described by floats, unlike a LUT or a dirt texture.

## 4. Shader work — `engine/shader/shade.metal`

Four new entry points. All read the PRE-grade `intermediate`, never the scene texture, so
the chain cannot feed on its own output (the auto-exposure lesson).

### `prismshade_sun_meter` -> 64x64, kMeterFormat must widen to RGBA16Float for this target
One 4-tap box fetch of the intermediate, `*= exp2(p.aeCurrentEV)`, soft-knee threshold at
`godrayThreshold`. Weight `w = bright * sky` where `sky = 1 - step(0.0, raw_depth)` softened
by `godrayMaskSoftness` (reversed-Z sky reads exactly 0.0; `godraySkyOnly = 0` drops the
depth term and lets any bright pixel emit). Writes `float4(w * uv.x, w * uv.y, w, bright)`.
Keep `kMeterFormat` (RG16Float) for the AE and DoF meters untouched and add
`kSunMeterFormat = MTLPixelFormatRGBA16Float` — widening the shared constant would silently
double two unrelated meters.

### `prismshade_godray_prepare` -> godray res, kBloomFormat (RGBA16Float), MIPMAPPED
4-tap box downsample of the intermediate (same footprint as `prismshade_brightpass`),
`*= exp2(p.aeCurrentEV)`, soft-knee threshold, saturation pushed by `godraySaturation` about
its own luma, tinted by `godrayTint*`, `godrayDiscBoost` lifting the core so the sun disc
reads as the origin rather than a flat plateau. ONE depth fetch here and only here (the AO
lesson) resolving the emitter mask; `rgb` is written already multiplied by it, `a` carries
the mask. `generateMipmapsForTexture` runs once on this target after the pass.

### `prismshade_godray_march` -> godray res, kBloomFormat, ping-pong scratch
Marches from `in.uv` toward the resolved sun uv. Direction is aspect-corrected with
`float2(1.0 / aspect, 1.0)` on the offset — the AO lesson, and the reason to state it here is
that the inverse inflates the disc and silently biases every shaft. Per tap:

    step        = delta * godrayDensity / samples, scaled by godrayLength
    start       = interleaved_gradient_noise(position, phase) * step * godrayJitter
    illumination *= godrayDecay                      (exponential, per tap)
    weight       = godrayWeight * pow(1 - t, godrayFalloff)
    tap          = prepare.sample(uv, level(t * godrayMipBias * max_lod))
    tap          = min(tap, godrayShimmerGuard * running_max)   (single-tap ceiling)
    accum       += tap * illumination * weight

`godrayAnamorphic` scales the sampling offset horizontally so shafts stretch without a second
pass. `godrayDispersion > 0` offsets the R and B tap distances by a fraction of the step, so
the shaft edges break into warm/cool — skipped entirely at 0, one uniform compare. The pass
is dispatched once (`godrayQuality == 0`) or twice with the second dispatch reading the first
target and using `step * samples` (decision (c)); the second dispatch's noise phase is offset
so the two jitter sequences do not correlate.

### `prismshade_godray_resolve` -> godray res, kBloomFormat, + history
`godrayIntensity` applied, `godrayEdgeFade` rolling the result off toward the frame border so
a shaft cannot terminate on a hard screen edge, `godrayCurrentConf` and `godrayMinConfidence`
gating, then the EMA against history with `godrayHistory`. History is REJECTED when the sun
uv moved more than half a march step since the last present, or when the mean radiance
changed beyond `godrayDenoise` — the SSR lesson that receiver state alone cannot validate
history. History weight is FORCED to 0 until the accumulator has one resolved frame
(`g_godray_history_primed`), because private Metal textures have undefined contents.
All debug views render HERE, so the composite never branches:
0 off, 1 rays only, 2 emitter mask, 3 sun position + confidence crosshair, 4 march distance,
5 split wipe against the ungraded image.

### `prismshade_fragment` — the composite, ~12 added lines
After the SSR block, before `float3 ungraded = linear_color;`:

    if (godray_active) {
       float3 shafts = godray_tex.sample(g_linear_sampler, in.uv).rgb * exp2(p.godrayExposure);
       shafts *= mix(1.0, detail_retained, saturate(p.godrayDofFade));
       linear_color = godray_blend(linear_color, shafts, p.godrayBlendMode);
    }

`godray_blend`: 0 adds, 1 screens (`a + b - a*b`), 2 adds through a soft ceiling so a
blown-out sky cannot clip to flat white.

### `prismshade_sharpen` — one line
Add the godray debug views to the existing skip list. Running an edge operator over a
diagnostic image corrupts the reading the diagnostic exists for (existing lesson).

## 5. Engine work — `engine/renderpass/PSRenderPass.mm`

New statics, following the existing naming exactly: `g_sun_meter_pipeline`,
`g_godray_prepare_pipeline`, `g_godray_march_pipeline`, `g_godray_resolve_pipeline`;
`g_sun_meter`, `g_sun_readback[PS_AE_READBACK_RING]`, `g_sun_readback_cursor`;
`g_godray_prepared`, `g_godray_target`, `g_godray_scratch`, `g_godray_history`;
`g_godray_width/height`, `g_godray_history_primed`, `g_godray_last_processed_frame`,
`g_godray_cached_grade_count`, `g_godray_previous_scale`; atomics
`g_sun_current_x/y/conf` and `g_sun_last_time` under `g_sun_lock`.

**Encode order inside `ps_render_scene_grade`**, after the GI block and before SSR (the
result is consumed by the composite, so any slot before it works; placing it after GI keeps
the prepare fetch adjacent to the other pre-grade reads):

    1. gate: godrays > 0.5 && godrayIntensity > 0 (or a debug view) && depthValid
    2. gate: frame_token != g_godray_last_processed_frame, else reuse cached target
       and bump g_godray_cached_grade_count
    3. refresh targets at EXACT logical size; drop history when the size or render
       scale changed, and clear g_godray_history_primed with it
    4. encode sun meter -> generateMipmaps -> blit 1x1 into the ring buffer
    5. encode prepare -> generateMipmaps
    6. encode march (once or twice, ping-pong)
    7. encode resolve -> g_godray_target, copy into g_godray_history
    8. addCompletedHandler: godray_resolve_readback(readback, &snapshot)

**The lock shape is non-negotiable**: lock, refresh, copy handles to locals, unlock, then
encode. `g_resource_lock` is `os_unfair_lock`, it is not recursive, and the present hook can
re-enter the grade — the DoF block cost a SIGKILL learning this. No encode under the lock,
no nested refresh.

`godray_resolve_readback` divides `(r, g)` by `b` for the centroid, forms confidence from
`b` against the frame's total possible weight, applies `godraySourceMode` (anchor, measured,
or measured + anchor offset), and eases the stored position with `1 - exp(-dt * trackSpeed)`
on a `CACurrentMediaTime` delta — wall clock, never per-invocation, because the grade fires
~2.5x per present. It then patches `godrayCurrentX/Y/Conf` under `g_ps_params_lock`. Below
`godrayMinConfidence` the position HOLDS rather than snapping to the frame centre; only the
confidence falls, and the confidence is what fades the effect.

## 6. UI work — `ui/PSOverlay.mm`

One new tab, `{"Light rays", ps_overlay_tab_godray}`, inserted after "Global illum" in
`g_overlay_tabs[]`, plus an advanced window `ps_overlay_window_godray`. Every control reads
and writes through `ps_engine_get_param` / `ps_engine_set_param` by `PS_SLOT_*`, never
`g_ps_params`. The panel sizes itself from `slot_label_right`, as the others do.

    Master        [x] God rays          Intensity        Exposure
                  presets: Subtle | Cinematic | Shafts | Dramatic
    Light source  (o) Auto  ( ) Manual  ( ) Auto + offset
                  [ drag reticle, 16:9 ]   green = measured, amber = anchor,
                                           faint ring radius = confidence
                  Confidence bar (live)     [Lock to current]  [Recentre]
                  Tracking speed
    Look          Tint (ColorEdit3)   Saturation   Blend mode   Disc boost
                  Dispersion   Anamorphic stretch
    Shape         Density   Decay   Weight   Length   Falloff   Edge fade
    Quality       Render scale (Full/0.75/Half/Quarter)   Samples   Quality (1 pass/2 pass)
                  Mip bias
    Stability     [x] Temporal   History   Jitter   Shimmer guard   Denoise
    Masking       [x] Sky only   Mask softness   Depth clamp   DoF fade   Min confidence
    Debug         Off | Rays only | Emitter mask | Sun position | March distance | Split wipe

UX decisions that earn their place:

- **The reticle is the whole interaction.** Two abstract uv sliders make placing a sun a
  guessing game — the DoF focus reticle already established this, and this one adds the live
  measured position drawn beside the anchor so Auto is legible rather than magic.
- **"Lock to current" copies the measured position into the anchor and flips to Manual.**
  One click turns a good automatic result into a stable authored one. That is the single
  most useful control on the panel and it costs three lines.
- **The confidence bar is the honest failure indicator.** When the sun is behind a wall or
  off-screen the effect fades; without the readout the user reads that as a bug.
- **Everything below the master toggle sits inside `BeginDisabled`** when the feature is
  off, matching every other panel.
- **The split wipe** (as sharpening has) is what makes a subtle setting judgeable at all.

## 7. Cost (estimate, to be replaced by measurement)

At 1440p, Half render scale, two-pass 24+24:

    sun meter 64x64 + mips     ~0.02 ms
    prepare (half res) + mips  ~0.12 ms
    march x2 (48 taps total)   ~0.45 ms
    resolve + history copy     ~0.10 ms
    composite added lines      ~0.02 ms
                               ~0.71 ms per PRESENT, not per grade

Quarter scale roughly quarters the march. Single-pass halves it again at a visible cost in
banding. These are estimates; `/tmp/prismshade_perf.txt` replaces them after stage 5.

## 8. Staged sequencing — each stage independently verifiable

1. **Contract.** Params append + MSL mirror + index + table + defaults + env probes. Build
   must pass, which is the `PSParamTable.h` static assert doing its job. Nothing renders yet.
2. **Measurement.** Sun meter + readback + easing + `/tmp/prismshade_godray.txt`. Verifiable
   with no visual change at all: the log must show a plausible sun uv and confidence.
3. **Rays.** Prepare + single-pass march + resolve + composite add. First visible output.
4. **Quality.** Two-pass march, mip bias, dispersion, anamorphic, blend modes, temporal EMA
   and history rejection. Jitter animation turns on ONLY here, after history exists.
5. **UI + docs.** Panel, presets, reticle, debug views; then CLAUDE.md, PLAYBOOK §8/§9,
   ARCHITECTURE.md and FEATURE-PRIORITY.md in the same turn.

## 9. Verification (headless, PLAYBOOK §5 — no screenshots)

Env probes in `ps_params_set_defaults`, matching the existing family:
`PS_GODRAY_ENABLED=1`, `PS_GODRAY_DEBUG=<n>`, `PS_GODRAY_SCALE=<f>`,
`PS_GODRAY_SAMPLES=<n>`, `PS_GODRAY_QUALITY=0|1`, `PS_GODRAY_SUN=<x>,<y>` (forces Manual),
`PS_GODRAY_TEMPORAL=0|1` (0 is the temporal negative control).

New diagnostic `/tmp/prismshade_godray.txt`, one line per 300 presents, carrying the
measured centroid, confidence, resolved position, source mode, render scale, sample count
and target size — the params that produced the reading printed beside it, because a live
user at the panel otherwise invalidates the number.

    positive control  PS_GODRAY_ENABLED=1 PS_GODRAY_DEBUG=1 -> `GODRAY target WxH` in
                      /tmp/prismshade_scene.txt AND changed=1 in
                      /tmp/prismshade_pixels.txt (debug 3 gives the crosshair image)
    negative control  PS_GODRAY_ENABLED=1 with godrayIntensity 0 and no debug view ->
                      NO target line at all, proving the gate never allocates or encodes
    once-per-present  /tmp/prismshade_godray.txt must show processed == presents and
                      cached ~= 1.5x that, exactly as /tmp/prismshade_ssr.txt does
    temporal control  PS_GODRAY_TEMPORAL=0 vs 1 with everything else fixed; the logged
                      mean frame-to-frame delta must fall with history on

**HOME caveat, stated before it is mistaken for a bug**: on HOME every depth reads 0, so the
whole frame classifies as sky, the emitter mask covers everything and the march produces a
uniform wash rather than shafts. Occlusion cannot be judged there at all. HOME proves the
pipeline runs (target allocated, meter converging, debug view painting); shafts need the
user in a game, which the user confirms visually.

## 10. Traps this plan pre-empts

- `g_resource_lock` is not recursive and the present hook re-enters the grade — lock,
  refresh, copy handles, unlock, encode. Never encode under it.
- Advance and evaluate once per PRESENT; later grades reuse the cached target.
- Jitter animation only after the temporal accumulator exists, and its phase steps in the
  drawable hook, not the grade.
- History weight forced to 0 until primed; private textures have undefined contents.
- Never mip-average a value that will be compared against an lod-0 value; the march reads
  only pre-masked radiance, which is why it may.
- Aspect-correct the radial offset with `float2(1/aspect, 1)`, not the inverse.
- Exact-size targets; padding shears polar geometry.
- Meter the PRE-grade intermediate, never the presented scene, or the measurement chases
  its own output on frames Roblox does not redraw.
- Engine defaults must equal the UI reset values and honour each param's unit contract;
  DoF shipped radii ~500x out of range by ignoring this.
- The MSL mirror is field-for-field, APPEND-ONLY. One session owns the contract edit; do
  not fan out across `PSParams.{h,mm}` while this lands.
- Sharpening must skip the new debug views.
- No fog term, no distance haze, no global density. Density here is a per-tap radial weight.

## 11. Docs to update in the same turn as the code

    CLAUDE.md              §How it works (shader + params), §State, §Lessons, env probes,
                           /tmp/prismshade_godray.txt in the verify list
    docs/PLAYBOOK.md       §8 wired-features list, §9 probe list, §5 diagnostics list
    docs/ARCHITECTURE.md   param block + pass order
    docs/FEATURE-PRIORITY.md  #17 is no longer a dead slot
