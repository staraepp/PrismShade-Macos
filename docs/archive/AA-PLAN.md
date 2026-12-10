# Anti-aliasing — implementation plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Feature 16 from the RoShade comparison (NFAA / DLAA_Plus / Temporal_AA / FXAA). This is
the plan only; nothing here is built yet.

## 0. Blocking precondition

`engine/params/PSParams.h` and `engine/shader/shade.metal` were being written by another
session while this plan was drafted (rim and godray blocks appended, shade.metal mtime
seconds old). params is APPEND-ONLY and three sessions writing it at once has already
corrupted the contract once. Do NOT start until those blocks have landed and the tree
builds clean; then append the AA block AFTER them and freeze the contract for the duration.

Implementation is ONE worker: the change spans engine + shader + params + UI, which
PLAYBOOK §7 forbids splitting.

## 1. What is actually buildable here, and what is not

- **No motion vectors, no camera matrices.** The hook sees a colour texture and a depth
  texture. Real TAA and DLSS-style DLAA both need reprojection; without it a full-frame
  temporal accumulate ghosts on every camera turn. So **Temporal_AA as RoShade ships it is
  not implementable honestly** and is not in this plan as a mode. What IS offered is an
  opt-in, default-off *shimmer guard*: a reactive, neighbourhood-clamped history applied
  only where the spatial filter already blended, modelled exactly on the matrix-free SSR
  resolve. It is labelled experimental in the UI and off in every preset but one.
- **The scene is sqrt-encoded RGB10A2Unorm.** Post-composite the image is already in a
  perceptual domain, which is the domain FXAA and DLAA were designed for. Edge detection
  runs on the encoded value directly — no decode/encode round trip, same reasoning that
  put sharpening after the composite.
- **Roblox UI is never touched.** The grade and the whole terminal chain run before the
  fmt=80 UI/FXCompositing pass, so AA sees the 3D scene only. This is a real advantage
  over ReShade, where FXAA chews the HUD.
- **Depth is available at this stage** (`depth_source`, already bound for sharpen and
  deband) and is REVERSED-Z with sky at exactly 0. That gives depth-discontinuity edge
  detection, a sky mask and a distance fade for free.

## 2. Operators (three, matching the RoShade source set)

One fragment function, `prismshade_aa`, with a mode branch. All three share the luma fetch,
the early-out and the masking tail, so the branch is cheap and there is one pass.

**Mode 0 — FXAA** (Lottes 3.11 quality path). Local contrast test against
`aaEdgeThreshold` with an absolute floor `aaEdgeThresholdMin`; horizontal-vs-vertical
edge decision from the 3x3 luma; edge-end search out to `aaSearchSteps` with the standard
increasing step table; sub-pixel aliasing term from the 3x3 luma average, scaled by
`aaSubpixel` and ceilinged by `aaSubpixelCap`. Cheapest, softest on text-like detail.

**Mode 1 — DLAA** (Andreev, directionally localized — what RoShade's DLAA_Plus is).
Short-edge pass: 5-tap cross, blend weight from the second derivative of luma along each
axis. Long-edge pass: symmetric search along the edge for up to `aaSearchSteps` texels,
blend proportional to how far the edge runs. Fused into the single pass rather than run as
two, so the cost stays one fullscreen pass; `aaLongEdgeAmount` at 0 skips the search
entirely. Best quality-per-cost, and the default.

**Mode 2 — NFAA** (normal-filter). Sobel the luma, build a pseudo-normal, blur along the
edge tangent with `aaNfaaRadius`, mix back by `aaNfaaSharpness`. Cheapest and the most
forgiving on the shimmering foliage/thin-geometry case Roblox actually produces; also the
most likely to soften real texture, which is why it is not the default.

Shared, on top of every mode:
- **Depth-assisted edges** (`aaDepthEdges`, `aaDepthThreshold`): a silhouette that has no
  luma contrast — dark geometry on dark geometry — is invisible to a luma operator but
  obvious in linearized depth. Union the depth gradient into the edge mask.
- **Early out**: below-threshold pixels return the centre before any search. This is the
  same shape as deband's narrow-to-wide early out and is what keeps the flat-frame cost
  near zero.
- **Corner rounding** (`aaCornerRounding`) and **local contrast adaptation**
  (`aaLocalContrastAdapt`) so the threshold follows the neighbourhood instead of being
  absolute — a fixed threshold either misses dark-scene edges or over-blurs bright ones.

## 3. Placement in the terminal chain

Current: `composite -> [sharp_target] -> sharpen -> [deband_target] -> deband -> scene`.

AA inserts as a retarget link, so it costs ONE fullscreen pass and ZERO copies — whichever
pass is last performs the write into the scene, exactly as `PSRenderPass.mm:2791` already
computes:

    aaStage = 0 (default):  composite -> aa -> sharpen -> deband -> scene
    aaStage = 1:            composite -> sharpen -> aa -> deband -> scene

Stage 0 is the correct film order and the default: antialias, then sharpen, then deband.
Stage 1 exists because sharpening MANUFACTURES aliasing — that is exactly the case the
RoShade table flags ("low priority unless aliasing shows after sharpening") — and putting
AA after the sharpen pass is the only way to catch it, at the cost of some of the acuity
the sharpen just added. Both orders are one line of target selection each.

Deband stays terminal in both. It must be, because AA blends codes and the deband pass is
what carries the result through 10-bit quantisation.

Gating follows the sharpen precedent exactly:
- `aa_wanted = enabled && aaEnabled && (aaStrength > 0 || aaDebugView > 0.5) && !other_debug_active`
- add `aaDebugView` to the `other_debug_active` set that sharpen and deband already test,
  so an AA diagnostic view is not itself sharpened.
- when not wanted, `release_aa_targets()` — an idle feature must allocate nothing, which is
  what the "no `AA target` line while GRADE climbs" control proves.

Targets allocate at the **exact scene size**, never rounded to a block. AA is a
neighbourhood operator in texel space; padding would shift the sampling grid. (AO rounds
to 64 to stop resize churn; flare and SSR do not, for the same class of reason.)

## 4. Param block — 28 slots, appended after rim/godray

Multiple of 4, as `_Static_assert` in `PSParams.h` requires. Field-for-field mirror added
to `shade.metal`, one `PS_PARAM_ROW` per float in `PSParamTable.h`, one `PS_SLOT_AA_*` in
`PSParamIndex.h`, defaults in `ps_params_defaults`, env probes in `ps_params_apply_env`.

    aaEnabled          0     master
    aaMode             1     0 FXAA / 1 DLAA / 2 NFAA
    aaQuality          2     0-4, drives the internal search-step table
    aaStrength         1.0   final blend scale, 0 = identity

    aaEdgeThreshold    0.125 relative local-contrast trigger
    aaEdgeThresholdMin 0.031 absolute floor, kills work in near-black
    aaSubpixel         0.75  FXAA sub-pixel aliasing term
    aaSubpixelCap      0.75  ceiling on that term

    aaSearchSteps      12    edge-end / long-edge search length
    aaLongEdgeAmount   1.0   DLAA long-edge weight, 0 skips the search
    aaCornerRounding   0.25  corner-vs-edge discrimination
    aaLocalContrastAdapt 0.5 threshold follows the neighbourhood

    aaNfaaRadius       1.0   NFAA tangent blur radius, fraction of screen height
    aaNfaaSharpness    0.5   NFAA mix back toward the centre
    aaDepthEdges       1.0   union depth discontinuities into the edge mask
    aaDepthThreshold   0.02  linearized-depth gradient trigger

    aaSkyMask          0.5   sky (depth == 0) gets reduced AA - it has no geometry edges
    aaNearFade         0.0   near-plane fade
    aaFarFade          0.0   distance fade, cheap win on far clutter
    aaDofFade          1.0   skip AA where DoF coverage already blurred

    aaTemporal         0     shimmer guard, experimental, default off
    aaTemporalHistory  0.6   history weight
    aaTemporalClamp    1.0   YCoCg neighbourhood clamp width
    aaTemporalReactivity 0.5 how hard a rejected pixel snaps back to spatial

    aaStage            0     0 before sharpen / 1 after sharpen
    aaDebugView        0     see §6
    aaSplitPos         0.5   split-wipe divider
    aaPreset           0     last preset applied, for UI state only

All are saved slots (none `PS_PARAM_VOLATILE`) so a config restores the whole look.

## 5. UI — `ps_overlay_tab_aa`, inserted between "Lens flare" and "Sharpness"

Tab order mirrors pipeline order, which is how the bar already reads. The panel follows
the shipped idiom: preset row, master toggle, `BeginDisabled` over everything when off,
collapsible advanced sections, `slot_*` helpers only, no direct `g_ps_params` access.

**Presets** (five buttons + Reset, one row, each writing the full block):
- *Off* — identity, everything zero.
- *Fast* — FXAA, quality 1, subpixel 0.5. Lowest cost, for when frames matter more.
- *Balanced* — DLAA, quality 2, long edges on, depth edges on. **The default.**
- *Quality* — DLAA, quality 4, search 24, subpixel cap raised, corner rounding up.
- *Shimmer guard* — Quality plus the temporal stabilizer on. The only preset that enables it.
- *Soft* — NFAA, radius 1.25. For foliage/thin-geometry shimmer specifically.

**Main section** (always visible when on):
- Mode combo, with a one-line description under it that changes with the selection — the
  user should never have to know what "DLAA" expands to in order to pick correctly.
- Quality slider drawn as five named stops (Low / Medium / High / Ultra / Extreme) rather
  than a bare 0-4 float; it drives `aaSearchSteps` and the internal step table together, so
  one control moves the whole cost/quality axis.
- Strength slider, with the note that this is a blend toward the un-antialiased image.
- Stage combo: "Before sharpening (recommended)" / "After sharpening (catches sharpen
  aliasing)". Greyed with an explanatory tooltip when the Sharpness feature is off, because
  the two orders are then identical.

**Edge detection** (collapsed): threshold, absolute floor, local contrast adaptation,
corner rounding, depth edges toggle + depth threshold.

**Filter shape** (collapsed): sub-pixel and its cap (FXAA only, greyed otherwise), long
edge amount and search steps (DLAA only), NFAA radius and sharpness (NFAA only). Showing
all of them always would be honest but unusable; greying by mode keeps one panel while
making the irrelevant controls visibly inert rather than hidden — hiding them makes the
panel jump height on every mode change.

**Masking** (collapsed): sky mask, near fade, far fade, DoF fade. Each with a tooltip
saying what it buys — the DoF one buys cost back, the sky one buys texture preservation.

**Stabilizer** (collapsed, header carries an "experimental" marker): temporal toggle,
history, clamp, reactivity. The section's first line states plainly that this hook has no
motion vectors, so the guard is reactive rather than reprojected and can ghost on fast
motion. Understating that would be the dishonest option.

**Diagnostics** (collapsed): debug view combo, split-wipe position slider (only live for
the split view, and draggable directly in-frame like the sharpen and flare wipes), and a
measured readout line fed by `ps_render_aa_state()` showing target size and the last
synthetic-pattern edge metric — the same shape as the deband panel's readout, so the user
can see the feature working without owning the /tmp files.

Every control gets a tooltip. Panel sizes itself through the existing
`slot_label_right` measurement so it cannot clip under `g_overlay_ui_scale`.

## 6. Debug views

    0  off
    1  edge mask            - white where the operator engaged
    2  blend weight         - how hard it blended, greyscale
    3  AA only              - (after - before) x 8, mid-grey biased
    4  split wipe           - draggable divider, right side untouched
    5  synthetic pattern    - a generated hard-edge fan (see §7)
    6  edge direction       - horizontal/vertical decision as colour
    7  temporal rejection   - where the guard threw history away

## 7. Verification — the part that decides whether this is real

The scene is not redrawn every frame on HOME, so the graded output persists in the scene
texture and re-enters as the next before-pixel. `changed` in prismshade_pixels.txt is
therefore NOT a usable AA control there. This is the deband situation exactly, and it takes
the same answer: **a synthetic pattern that the pass generates itself.**

Debug view 5 renders a fan of hard diagonal edges at several angles, at known contrast, in
the encoded domain, and the probe measures it with a blit readback + completed handler:

- **staircase step count** along a shallow diagonal — falls when AA works, unmoved by
  anything else. This is the reconstruction metric.
- **mean gradient magnitude across the edge** — rises with softening. This is the blur
  metric, and it is the one that goes the WRONG way if the operator is merely blurring the
  whole frame rather than antialiasing it.
- **flat-region variance** away from every edge — must stay at zero. This is what proves
  the early-out is not touching non-edge pixels, and it is the control that catches "AA
  works" being indistinguishable from "AA blurs everything".

Two metrics because one is blind: a full-frame box blur would improve the staircase count
and the gradient together while destroying flat-region variance. Exactly the lesson deband
paid for with distinct-codes vs line-error.

Logged to `/tmp/prismshade_aa.txt` with the params that produced them beside them, so a
live user editing the panel mid-run cannot make a reading lie about its own inputs.

**Env probes** (in `ps_params_apply_env`, i.e. AFTER the startup config):

    PS_AA_ENABLED=1  PS_AA_MODE=0|1|2  PS_AA_QUALITY=0..4  PS_AA_DEBUG=0..7
    PS_AA_STAGE=0|1  PS_AA_STRENGTH=<f>  PS_AA_TEMPORAL=0|1

Every probe run uses `PS_CONFIG=__probe_none__` or a startup config silently resets the
slots.

**Control matrix** (run the matrix, not one cell):

| run | expectation |
|---|---|
| `PS_AA_ENABLED=1 PS_AA_DEBUG=5` | `AA target WxH` line; staircase count N0 recorded |
| same + `PS_AA_STRENGTH=0` | identical target line, staircase UNCHANGED - the negative control, proves the metric tracks the operator and not the pattern |
| same, mode 0 / 1 / 2 | three distinct staircase counts, all below N0 |
| `PS_AA_ENABLED=1` no debug, strength 0 | **no `AA target` line at all**, GRADE still climbing - proves the gate never allocates |
| `PS_AA_ENABLED=1 PS_AA_STAGE=1` with sharpening on | `SHARP target` and `AA target` both present, AA reading taken after the sharpen pass |
| temporal on vs off | rejection-view coverage differs; flat-region variance stays 0 in both |

**Prove it can fail**: before the plan's tests count, break the blend (force the final mix
to 0 inside the shader) and watch the staircase metric go back to N0, then restore. Report
both states. A metric that has only ever moved in the right direction proves the harness
ran, not that the operator works.

`/tmp/rbx_launch.log` must show zero Metal validation errors, and `prismshade_rce.txt`
signatures are the positive control that the measurement pointed at the real scene pass.

## 8. Performance

- One fullscreen pass, always. DLAA's long-edge search is fused, not a second pass.
- Full-res only. AA at reduced resolution is a contradiction — the aliasing lives in the
  full-res sampling grid.
- Early-out before any search on sub-threshold pixels; the masks (sky, far fade, DoF) are
  evaluated before the search too, so a masked pixel costs one depth fetch.
- Budget at 1512x920 on M2 Pro: FXAA ~0.10-0.15 ms, DLAA ~0.15-0.25 ms, NFAA ~0.08-0.12 ms,
  temporal guard +~0.08 ms and one extra full-res history target. Measured against
  `/tmp/prismshade_perf.txt` at 300-frame intervals, not asserted.
- Idle cost is exactly zero: no targets, no pipeline binding, no pass.
- The temporal guard advances **once per PRESENT**, not once per grade — the scene
  signature matches ~2.5x per present, and history that compounds per grade burns itself
  out. Reuse the SSR/flare per-present caching, and step the dither/jitter phase from
  `ssrFrameIndex` for the same reason.

## 9. Ordered deliverables

1. Wait for the rim/godray params to land; confirm a clean `./build.sh`.
2. Append the 28-slot block: `PSParams.h`, MSL mirror in `shade.metal`, `PSParamTable.h`
   rows, `PSParamIndex.h` slots, defaults, env probes. Build - the table's static assert is
   the gate.
3. `prismshade_aa` in `shade.metal`: shared edge/mask/early-out, three mode branches, seven
   debug views, synthetic pattern generator.
4. `PSRenderPass.mm`: `refresh_aa_if_needed` / `release_aa_targets`, pipeline creation,
   the retarget insertion at both stages, `aaDebugView` added to `other_debug_active`,
   `probe_aa` readback, `ps_render_aa_state` accessor in the header.
5. Temporal guard: history target, per-present advance, YCoCg clamp, reactive rejection.
6. `ui/PSOverlay.mm`: `ps_overlay_tab_aa`, the six presets, the sections above, tab table
   entry between Lens flare and Sharpness.
7. Run the §7 control matrix, including the deliberate break-and-restore.
8. Sync `CLAUDE.md` (how-it-works, state, lessons), `docs/PLAYBOOK.md` §3/§5/§8/§9,
   `docs/ARCHITECTURE.md`, `engine/README.md` in the same turn as the code.

## 10. Risks called out up front

- **Softening read as a bug.** Any AA trades acuity for edge quality, and this project also
  ships sharpening. Stage 0 default plus the split wipe is the mitigation: the user can see
  the trade rather than infer it.
- **Temporal ghosting.** Without motion vectors this is inherent, not a tuning problem. Off
  by default, in one preset only, labelled.
- **Roblox already MSAAs some configurations.** With 4x MSAA + half-res selected by
  FastFlags the scene arrives resolved and already partly antialiased, and post-AA on top
  of it is mostly softening. Detect `sampleCount != 1` upstream and surface a one-line note
  in the panel rather than silently doing redundant work.
