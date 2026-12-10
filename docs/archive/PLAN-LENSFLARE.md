# Lens flare (streaks, ghosts, halo, dirt) — implementation plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Status: IMPLEMENTED 2026-08-19. Divergences from the plan are recorded in section 12 and
in CLAUDE.md's living log. Owner: ONE worker — the change spans engine + shader + params + config +
UI, and PLAYBOOK §7 forbids splitting an engine `.mm` or a cross-cutting feature.

Reference set this replaces: `Flair.fx` (20 params, star/cross
filters), `Bloom.fx` anamorphic + Chapman + Lenz + lens dirt blocks, `HexLensFlare`.
One PrismShade feature, one operator stack, no per-shader duplication.

## 1. What ships

Five sub-effects behind one feature gate, each independently switchable:

    Flair.fx star / cross / skew types    -> Streak generator (blades + angle + skew)
    Bloom.fx bAnamFlareEnable             -> Streak generator, 1 blade, horizontal, tinted
    Bloom.fx bChapFlareEnable / bLenzEnable -> Ghost generator (count, dispersal, CA, tint ramp)
    HexLensFlare aperture polygon         -> Ghost aperture shape (blades 0=circle, 3..9)
    Bloom.fx halo ring                    -> Halo generator (radius, thickness, distortion)
    Bloom.fx bLensdirtEnable              -> Dirt modulation (procedural, optional PNG)

Explicitly NOT in this feature: fog (project invariant), godrays (`godrays` slot is a
separate feature), camera-motion-driven flare (this hook has no verified camera matrix),
and any change to existing bloom behaviour.

## 2. The architectural decisions

**(a) Flares get their OWN bright pass, not bloom's.** Reusing `g_bloom_mips[0]` would be
free, but it chains the flare threshold to `bloomThreshold` and makes the whole feature
dead whenever `bloomIntensity == 0`. A flare keys off a much higher threshold than bloom —
that is what makes it read as a lens artifact rather than a glow. One quarter-res pass is
the price and it is the right one.

**(b) The chain resolves to ONE texture, and the composite binds ONE more.** Streak, ghost,
halo and dirt combine in a `prismshade_flare_resolve` pass at flare resolution. The composite
gains exactly one binding (`flare_tex` at texture(15)); it does not gain four. Debug views
are rendered inside resolve, so the composite never grows a debug branch either.

**(c) The flare is added in LINEAR space, before the tonemap, immediately after bloom.**
A real flare happens at the lens, ahead of the sensor, so the tonemapper must roll it off —
that is what stops it clipping to flat white. A `flareStage` param offers the post-tonemap
screen-blend look for the punchier ReShade rendition; default is pre-tonemap.

**(d) The chain evaluates ONCE PER PRESENT and later grades reuse the output.** Roblox's
scene signature grades ~2.5x per present. Without the gate the whole chain would be paid
2.5 times for an identical result, and the temporal EMA in (e) would compound against
itself — exactly the SSR lesson. Key on `params.ssrFrameIndex`, which the present hook
already advances once per drawable present (`PSHooking.mm:403`); it is the process-wide
present token, not an SSR-private counter.

**(e) Flicker is fought at the source first, temporally last.** A thresholded bright pass
over small specular hits is the classic flare-shimmer generator. Order of defence:
4-tap box downsample in prepare (anti-aliases the source) -> soft knee at the threshold ->
`flareClampMax` ceiling so one runaway pixel cannot dominate -> and only then an optional
EMA against a history texture.

**(f) Flares do NOT fade by DoF coverage.** Every other detail-adding term does (AO, GI,
SSR, sharpening) because it must not stay pin-sharp on defocused geometry. A flare is not
scene detail; it sits in front of the lens and carries its own bokeh. Fading it by
coverage would be wrong, and the ghost aperture polygon is what supplies its bokeh.

**(g) Targets allocate at their EXACT logical size — no 64px block rounding.** AO rounds to
kill resize churn; SSR does not, because padding changes the projection. Flare geometry is
polar about the frame centre, so padding would move the centre and drift every ghost.
Exact size, and accept the realloc on resize.

## 3. Params — append 64 floats (16 float4 rows, keeps the multiple-of-4 rule)

Append to `engine/params/PSParams.h`, mirror field-for-field in the MSL `PSParams` in
`engine/shader/shade.metal`, add one `PS_SLOT_*` per field in `PSParamIndex.h`, one
`PS_PARAM_ROW` per field in `PSParamTable.h` (the static assert there fails the build if
one is missed), and one default in `ps_params_defaults`.

    row  1  flareEnabled 0      flareIntensity 1.0    flareThreshold 1.1   flareClampMax 8.0
    row  2  flareSaturation 1.4 flareRenderScale 0.25 flareStage 0         flareDebugView 0
    row  3  flareTemporal 0.0   flareFrameToken (V)   flareEdgeFade 0.35   flareSplitPos 0.5
    row  4  flareDepthMask 0    flareSkyMask 0.0      flareDepthFade 0.0   flareLocalization 0.0
    row  5  streakEnabled 1     streakAmount 1.0      streakLength 0.35    streakBlades 1
    row  6  streakAngle 0.0     streakSkew 0.0        streakAttenuation 0.92 streakQuality 3
    row  7  streakColorR 0.012  streakColorG 0.313    streakColorB 0.588   streakDispersion 0.15
    row  8  streakSymmetry 0    streakSoftness 0.35   streakCurve 1.2      streakPad 0
    row  9  ghostEnabled 1      ghostAmount 0.6       ghostCount 6         ghostDispersal 0.32
    row 10  ghostSize 0.45      ghostSizeFalloff 0.5  ghostSoftness 0.5    ghostDistortion 0.15
    row 11  ghostCA 0.012       ghostTintInR 1.0      ghostTintInG 0.85    ghostTintInB 0.65
    row 12  ghostTintOutR 0.35  ghostTintOutG 0.55    ghostTintOutB 1.0    ghostBlades 6
    row 13  haloEnabled 0       haloAmount 0.4        haloRadius 0.42      haloThickness 0.16
    row 14  haloCA 0.02         haloDistortion 0.25   haloSoftness 0.5     haloPad 0
    row 15  dirtEnabled 0       dirtAmount 0.5        dirtScale 3.0        dirtContrast 1.4
    row 16  dirtBlendMode 0     dirtSource 0          dirtRotation 0.0     dirtSoftness 0.4

`flareFrameToken` is the ONLY `PS_PARAM_ROW_VOLATILE` here — the engine owns it, a config
must never write or reset it. Every other row is `PS_PARAM_SAVED`.

Units, so a resize cannot rescale the look (the DoF lesson): `streakLength` and
`haloRadius`/`haloThickness` are fractions of screen HEIGHT; `ghostDispersal`/`ghostSize`
are fractions of the half-diagonal; `ghostCA`/`haloCA` are fractions of screen width.
Nothing here is in pixels.

Config also gains ONE text key, `flareDirtFile`, in the `PSConfig` text registry beside
`lutFileA`/`lutFileB` — a dirt look cannot be described by floats alone, exactly as a LUT
cannot. `dirtSource = 1` without a resolvable file falls back to procedural and logs it.

## 4. Shader work — `engine/shader/shade.metal`

Five new entry points. All read the PRE-grade `intermediate`, never the scene texture, so
the chain cannot feed on its own graded output (the auto-exposure lesson).

### `prismshade_flare_prepare` -> flare res, kBloomFormat (RGBA16Float), MIPMAPPED
4-tap box downsample of the intermediate (same footprint as `prismshade_brightpass`), then
`*= exp2(p.aeCurrentEV)` so the flare keys off the adapted image the composite will show.
Soft-knee threshold at `flareThreshold`, ceiling at `flareClampMax`, saturation pushed by
`flareSaturation` about its own luma. Alpha carries the source mask: one depth fetch here
and only here — never in a tap loop (the AO lesson) — resolving `flareDepthMask`,
`flareSkyMask` (reversed-Z sky reads exactly 0.0) and `flareDepthFade`, multiplied by the
`flareLocalization` weight (centre-biased at +1, edge-biased at -1, uniform at 0).
`generateMipmapsForTexture` runs once on this target after the pass; ghosts pick their lod
from their own size, which is what makes a big ghost soft for free.

### `prismshade_flare_streak` -> flare res, kBloomFormat, ping-pong scratch
Power-of-two Kawase streak, one blade per chain. Pass `i` of `streakQuality`:
`stride = pow(4.0, i) * texel_along_dir * streakLength_scaled`, 4 taps forward and (unless
`streakSymmetry` selects one-sided) 4 back, weight `pow(streakAttenuation, stride*j)`,
per-channel uv shift by `streakDispersion * offset` so the streak drifts hue along its
length — that colour drift is the anamorphic tell, not the tint alone. Cross-axis
`streakSoftness` widens the tap by one texel perpendicular. `streakCurve` is a power on the
accumulated magnitude.

Blade `b` direction: `streakAngle + b * (180.0 / streakBlades) + streakSkew * b`.
The LAST chain pass of each blade targets the streak accumulator through an ADDITIVE
pipeline (`MTLBlendFactorOne`/`One`) with `MTLLoadActionLoad` for `b > 0` and
`MTLLoadActionDontCare` for `b == 0`. That folds the accumulate into work already being
done — a separate add pass per blade would be pure waste.

### `prismshade_flare_ghosts` -> flare res, kBloomFormat
One pass. For `i` in `1..ghostCount`: `uv_i = (uv - 0.5) * -(ghostDispersal * i) + 0.5`,
sampled at `level(log2(1 + ghostSize * i * ghostSizeFalloff * mip_span))` — this REQUIRES a
sampler declaring `mip_filter::linear`; a constexpr sampler defaults to `mip_filter::none`
and silently pins every fetch to lod 0 while still paying for the mip chain (the GI
lesson). Per-ghost weight = radial falloff x aperture polygon of `ghostBlades` sides
(0 = circle) x border fade from `flareEdgeFade`. Colour = `mix(ghostTintIn, ghostTintOut, t)`
where `t` is normalized radius, with `ghostCA` splitting the three channel fetches along
the centre vector and `ghostDistortion` applying a barrel term to the sample position.
Halo folds into the same pass and the same taps' neighbourhood: a ring at `haloRadius`,
width `haloThickness`, its own CA and distortion, so it costs three fetches, not a pass.

### `prismshade_flare_resolve` -> flare res, kBloomFormat
`streak * streakAmount * streakColor + ghosts * ghostAmount + halo * haloAmount`, then dirt
modulation (procedural 3-octave value noise at `dirtScale`, rotated by `dirtRotation`,
shaped by `dirtContrast`/`dirtSoftness`, or the PNG when `dirtSource = 1`), then
`* flareIntensity`. Optional EMA against the history texture at `flareTemporal`, forced to
0 until history has one resolved frame — private Metal textures have undefined contents and
an unprimed blend is a one-frame garbage flash (the SSR history lesson).
Debug views terminate here: `0 Off · 1 Flare only · 2 Bright source · 3 Streak only ·
4 Ghosts only · 5 Halo only · 6 Dirt mask · 7 Split screen`.

### `prismshade_fragment` — the composite, ~15 added lines
Bind `flare_tex` at texture(15) and extend `composite_sources` to 16. Immediately after the
existing `bloomIntensity` block (`shade.metal:2337`):

    if (p.flareEnabled > 0.5 && p.flareIntensity > 0.0) {
       float3 flare = flare_tex.sample(g_linear_sampler, in.uv).rgb;   // bilinear upsample
       linear_color = (p.flareStage < 0.5) ? linear_color + flare
                                           : linear_color;             // stage 1 blends post-tonemap
    }

Stage 1 (`screen`) applies after `apply_tonemap` in the same function, against the encoded
value. Debug views 1..7 return the flare texture directly (view 7 wipes at `flareSplitPos`).

### `prismshade_sharpen` — one line
Add the flare debug views to the set of debug images sharpening refuses to operate on.
Running an edge operator over a diagnostic image corrupts the reading it exists for.

## 5. Engine work — `engine/renderpass/PSRenderPass.mm`

New statics, mirroring the SSR/GI blocks: five pipelines (`g_flare_prepare_pipeline`,
`g_flare_streak_pipeline`, `g_flare_streak_add_pipeline`, `g_flare_ghost_pipeline`,
`g_flare_resolve_pipeline`), targets (`g_flare_prepared`, `g_flare_streak`,
`g_flare_scratch_a`, `g_flare_scratch_b`, `g_flare_ghosts`, `g_flare_output`,
`g_flare_history`), `g_flare_width/height`, `g_flare_last_processed_frame`,
`g_flare_cached_grade_count`, `g_flare_history_primed`.

`build_pipeline_if_needed` gains a `build_additive_pipeline` sibling —
`build_fragment_pipeline` does not configure blending, and the streak accumulator needs
`One`/`One` on the colour attachment.

`refresh_flare_if_needed(device, width, height)` allocates at exact size (§2g),
`make_mipmapped_pack`-style for the prepared target only. `release_flare_targets()` frees
everything when the feature is off, matching `release_clarity_targets`.

Placement in `ps_render_scene_grade`: after the bloom block and before the AO block, so the
flare sees the same `params.aeCurrentEV` the brightpass used and its output is ready long
before the composite. Every block follows the one lawful shape — **lock, refresh, copy
handles to locals, unlock, then encode** — because `g_resource_lock` is `os_unfair_lock`,
is not recursive, and a nested refresh inside an encode block is an instant
`_os_unfair_lock_recursive_abort`.

The once-per-present gate:

    unsigned int token = (unsigned int)fmaxf(params.ssrFrameIndex, 0.0f);
    BOOL process = flare_active && token != g_flare_last_processed_frame;
    if (process) { ...encode prepare/streak/ghosts/resolve...; g_flare_last_processed_frame = token; }
    else if (flare_active) { g_flare_cached_grade_count += 1; }

Later grades in the same present bind the cached `g_flare_output` unchanged. Every pass
carries a single colour attachment and no depth attachment, so none of them can re-match
the scene signature and re-enter the hook.

Diagnostics: a new `/tmp/prismshade_flare.txt` carrying `FLARE target WxH`, blade/quality/
pass counts, `processed=N cached=M` per 300 ticks, and the dirt file resolution. `perf.txt`
gains `flare=%d blades=%.0f quality=%.0f fscale=%.2f fintensity=%.2f` so a reading proves
which params produced it (a live user at the panel otherwise invalidates it).

## 6. UI work — `ui/PSOverlay.mm`

New tab `{"Lens flare", ps_overlay_tab_flare}` in `g_overlay_tabs`, placed after
`"Exposure"` and before `"Sharpness"` — it is a light-transport artifact, so it belongs
beside the exposure controls that drive its threshold, not beside detail work.

**Main panel**, top to bottom:

1. `feature_header_row("Lens flare", PS_SLOT_FLARE_ENABLED, ..., flare_reset_defaults)`.
2. **Presets** via `preset_row`: `Anamorphic · Cinematic star · Vintage · Blockbuster ·
   Dirty lens`. Each writes the full sub-effect set, so a preset is a complete look, never
   a partial one.
3. **Live flare diagram** — the standout control. An ImGui `DrawList` widget, ~200pt tall,
   drawing a bright source point, the ghost chain along the centre line at their real
   dispersal/size/tint, the blade spokes at their real angle and length, and the halo ring.
   It is CPU-drawn from current param values, costs nothing, needs no GPU readback, and it
   answers "where will the ghosts land" before the user drags anything. Dragging the source
   point moves nothing in the engine — it previews the arrangement for an off-centre source.
4. **Source** — Intensity, Threshold, Max brightness, Saturation. A one-line hint reports
   the adapted EV so the user can see why the threshold is or is not catching.
5. **Streak** — a Shape combo writing blades/angle/skew/symmetry to match the eight
   familiar `Flair.fx` types (Anamorphic · Cross + · Cross x · Star 6 · Skew + · Skew - ·
   Vertical · Horizontal) while leaving every underlying slider live; then Amount, Length,
   a **blade dial** (a circular DrawList control showing the spokes, dragged to set
   `streakAngle`), Colour swatch, Dispersion.
6. **Ghosts** — Count, Dispersal, Size, Aperture blades, CA, Distortion, and an inline
   gradient strip previewing inner->outer tint.
7. **Halo**, **Dirt** — collapsed sections, off by default.
8. **Compare** — the split-screen wipe, reusing the sharpen split pattern.

**Advanced window** (`begin_advanced_window("Lens flare advanced", ...)`), four tabs:
`Quality` (render scale combo, streak quality, softness, curve, attenuation) ·
`Masking` (depth mask, sky mask, depth fade, edge fade, localization — disabled with an
explanatory line when `PS_SLOT_DEPTH_VALID` reads 0) · `Blending` (stage, dirt blend mode,
temporal smoothing with its "raise only if the source shimmers" hint) · `Debug` (view combo,
split position).

Home's **Effect workload** section gains a flare row (blades x quality -> encoded passes)
so the cost of a setting is visible where every other cost already is.

Sizing follows the existing discipline: labels through `slot_label_right`, window minimum
from last frame's measured label width, `SetNextWindowSizeConstraints` so a resize cannot
re-clip the widest row.

## 7. Cost

Quarter res on a 3840x2160 drawable = 960x540 per pass.

    prepare + mipgen                       1 pass  + mip chain
    streak   blades x quality              1x3 default, 6x4 worst = 24 passes
    ghosts + halo                          1 pass, ghostCount x 3 + 3 taps
    resolve                                1 pass
    composite                              1 extra bilinear fetch

Default (1 blade, quality 3, 6 ghosts): 6 quarter-res passes, budget < 0.35 ms.
Worst (6 blades, quality 4, 12 ghosts): 27 quarter-res passes, budget < 1.2 ms.
Both to be MEASURED from `perf.txt`, not asserted. The Quality control and the blade count
are the two cost dials, and the workload row names them as such.

## 8. Staged sequencing — each stage independently verifiable

    S1  params + table rows + slot indices + defaults + MSL mirror; build must stay green
        on the PSParamTable static assert alone.
    S2  prepare pass + target allocation + FLARE target line; debug view 2 (bright source).
    S3  streak chain single blade; debug view 3.
    S4  blades/skew/symmetry/dispersion; the Shape combo's eight types.
    S5  ghosts + halo + aperture polygon; debug views 4 and 5.
    S6  resolve + composite add + stage 1 screen blend; debug views 1 and 7.
    S7  dirt (procedural, then the PNG path and the flareDirtFile config key).
    S8  UI panel, diagram widget, blade dial, presets, workload row; temporal EMA last.

## 9. Verification (headless, PLAYBOOK §5 — no screenshots)

Env probes to add in `ps_params_set_defaults`: `PS_FLARE_ENABLED=1`, `PS_FLARE_DEBUG=<n>`,
`PS_FLARE_SCALE`, `PS_FLARE_BLADES`, `PS_FLARE_INTENSITY`.

    positive control   PS_FLARE_ENABLED=1 -> `FLARE target 960x540` in
                       /tmp/prismshade_flare.txt, and processed=N with cached>0 in the same
                       file. cached>0 IS the once-per-present proof: the scene signature
                       grades ~2.5x per present, so a correct gate must show cached ~1.5x
                       processed. cached=0 means the gate is not holding.
    negative control   flareEnabled=0 (or intensity 0) -> NO `FLARE target` line at all.
                       That is what proves the gate never allocates and never encodes when
                       idle, which a "looks unchanged" check cannot prove.
    pixel control      PS_FLARE_DEBUG=1 forces the flare-only composite view; read the
                       VALUE in /tmp/prismshade_pixels.txt, not the changed flag. On HOME
                       the 3D scene is not redrawn every frame, so the previous debug
                       output re-enters as the next before-pixel and changed=0 is expected
                       and correct (the sharpening lesson). Debug 2 vs 6 must give two
                       distinct values.
    prove-it-can-fail  Break the per-present gate (process unconditionally) and confirm
                       cached=0 in flare.txt, then restore and confirm cached>0. Break the
                       ghost sampler to the default constexpr sampler and confirm every
                       ghost hardens (lod pinned to 0), then restore. Report both states.
    perf               /tmp/prismshade_perf.txt A/B: blades=1 quality=3 against blades=6
                       quality=4, with /tmp/prismshade_fps.txt FRAME cadence either side.
                       fps is read from FRAME intervals only — GRADE #N is not a frame
                       counter.
    validation         zero Metal validation errors in /tmp/rbx_launch.log, and the
                       PrismShade load banner present as the control that the run injected.

## 10. Traps this plan pre-empts

- Exact-size targets, no 64px rounding — flare geometry is polar about the centre and
  padding would drift every ghost, the SSR-projection failure in a different costume.
- One depth fetch, in prepare only. Scattered depth taps in a loop are what cost AO 16-23ms.
- `mip_filter::linear` on the ghost sampler, or `level()` is silently ignored.
- The streak accumulator needs a real additive pipeline; `build_fragment_pipeline` has no
  blend state.
- Lock, refresh, copy, unlock, THEN encode. Never a refresh inside an encode block.
- Advance the EMA once per present, and force it to 0 until history is primed.
- Prepare reads the pre-grade intermediate. Reading the scene closes a feedback loop on
  HOME where the scene is not redrawn.
- No flare pass gets a depth attachment or `loadAction == Load` at scene size, or the
  render-encoder hook re-enters.
- Sharpening must skip the flare debug views.
- Fractions of height/width, never pixels — a resize must not rescale the look.
- Freeze the params append in ONE session before any parallel work; three sessions writing
  `PSParams.{h,mm}` at once corrupted the contract once already.

## 11. Docs to update in the same turn as the code

`CLAUDE.md` (design-intent wired list, §5 shader description, Layout if files move, State,
and any new lesson), `docs/PLAYBOOK.md` §3 module map / §8 wired list / §9 env probes and
diagnostics files, `docs/ARCHITECTURE.md`, `engine/README.md`, and
`docs/FEATURE-PRIORITY.md` row 9 marked shipped. A code change that outdates a doc is
incomplete work.

## 12. Divergences taken during implementation

1. **`dirtSource` became a pattern selector, not a file switch.** The plan reserved it for
   an optional PNG dirt texture. A stub file browser with nothing behind it is worse UX
   than three genuinely different procedural patterns (smudge / wipe streaks / dust
   specks), and it avoids a second asset library and a second text config key for a look
   the user has no files for. The `flareDirtFile` text key was therefore NOT added.
2. **`streakPad` and `haloPad` became real parameters.** Dead pad floats still cost a name
   row and a config line, so they shipped as `streakAspect` (anamorphic horizontal squeeze,
   which is the actual 2x lens characteristic) and `haloTintShift`.
3. **The aperture polygon shapes the ghost falloff, it does not gather a polygon kernel.**
   A true polygonal bokeh needs the source position per pixel, which a gather does not
   have; a 5-tap polygon kernel per ghost per channel would have cost 12 fetches per ghost.
   `ghostBlades` therefore modulates the ghost's angular falloff into facets. Honest
   labelling, one fetch, and the visible result is a faceted chain rather than round blobs.
4. **Streak cross-axis softness is a mip level, not extra taps.** The prepared pack is
   already mipmapped for the ghosts, so `streakSoftness` selects the lod each chain pass
   reads. Free, and wider passes soften naturally.
5. **Debug view 5 became "Dirt mask" and 6 "Source mask"** instead of a separate halo view:
   halo shares the ghost pass and separating it would have cost a target.
6. **The bright pass carries its FULL mip chain, not six levels.** The 1x1 top mip is
   copied back once per processed frame and logged as `sourceMean`, which turns "I see
   nothing" into a measurement. The ghosts still read only the first six levels
   (`PS_FLARE_GHOST_MIPS`), so their look is unchanged by the deeper chain.
7. **`flareThreshold` default dropped from 1.1 to 0.78.** The dial is linear and the
   sqrt-encoded RGB10A2 scene cannot exceed 1.0 linear, so the planned default sat above
   anything the buffer can hold. The dial stayed linear; only the default moved.
8. **Verification needed `PS_CONFIG=__probe_none__`.** The startup config load resets every
   saved slot to its default and so silently defeated `PS_FLARE_ENABLED=1`. A deliberately
   unresolvable config name leaves the env-probed params standing, and its `STARTUP failed`
   line is the control that the bypass was in effect.

## 13. Measured results

    FLARE target 378x230 mips=6                 scene 1512x920 at 0.25, exact size
    processed=1805 cached=1796 passes=10830     once-per-present gate holding, 6 passes each
    blades=6: passes/processed = 21.0           6*3 + 1 ghosts + 2 resolve, as designed
    quality=4: passes/processed = 7.0           4 + 1 + 2
    PS_FLARE_DEBUG=6 -> centre 0xffffffff       source mask, white
    PS_FLARE_DEBUG=1 -> centre 0xc0000000       flare only, black at frame centre
    disabled       -> no FLARE line, no flare.txt created at all
    gate broken    -> processed=3301 cached=0   the test goes red, then green on restore
    FRAME ui=off mean=16.667ms fps=60.0         pinned at the refresh rate, flare on and off
    /tmp/rbx_launch.log validation errors: 0

Grade-buffer GPU times are NOT quoted as a flare cost: that interval measures command
buffer residency rather than work, and the flare-on and flare-off samples overlap inside
their own run-to-run spread. The pass counts above are the workload figure.
