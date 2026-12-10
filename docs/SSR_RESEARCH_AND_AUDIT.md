# Screen-Space Reflections: Research, Audit, and Optimization Plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Date: 2026-08-20

## Purpose

This document records the engineering research used to evaluate and improve PrismShade's
screen-space reflections. The target is a premium reflection image on an Apple M2 Pro without
treating low resolution, short rays, or weak filtering as the main optimization strategy.

PrismShade is not an engine integration with access to a complete G-buffer. It is a post-process
injected immediately before Roblox composites its UI. It has the scene color, reversed-Z depth,
measured near and far planes, and a present token. It does not currently have verified material
roughness, motion vectors, camera matrices, an environment probe, or off-screen scene data. Every
recommendation below is separated into what is generally optimal and what is honest and feasible
inside that boundary.

## Executive findings

High-quality SSR is a reconstruction problem, not just a ray-marching problem. Production systems
combine all of the following:

1. Conservative screen-space traversal that crosses depth cells rather than taking arbitrary
   world-space steps.
2. Work classification so expensive rays and denoising are concentrated where reflections can
   contribute.
3. Roughness-aware sampling and spatial rate, with mirror surfaces retaining detail and glossy
   surfaces borrowing samples across pixels and frames.
4. Stable temporal history with motion reprojection, disocclusion tests, neighborhood clipping,
   and a history-length or variance signal.
5. Confidence-aware composition with an environment or probe fallback for off-screen and invalid
   hits.
6. GPU-specific engineering that reduces intermediate passes, device-memory traffic, register
   pressure, and divergent long loops.

PrismShade already has several strong pieces: coherent nearest-surface color/depth preparation,
separate depth-only R16F Hi-Z, exact-aspect targets, sign-crossing refinement, metadata-aware
history rejection, YCoCg clipping, edge-aware filtering, and once-per-present caching. Its largest
remaining problems are not that its defaults are too high. They are that the hierarchical march
did not advance to actual screen-cell boundaries, the reflection chain is a large sequence of
device-memory render passes, roughness does not affect ray direction or sampling rate, and the
temporal resolve had a compiler-confirmed thread-local array allocation. The source audit also found
that odd Hi-Z levels were non-conservative and an SSR reset could overwrite the present token.

## Research synthesis

### 1. Traverse in screen space, conservatively

McGuire and Mara showed why constant steps along a 3D ray are poorly distributed after projection:
they can skip pixels near one part of the ray and repeatedly sample the same pixels elsewhere.
Their perspective-correct DDA walks a contiguous set of screen pixels while controlling stride,
jitter, thickness, maximum distance, and refinement. The important lesson for this project is that
the independent variable should be screen coverage, not a fixed amount of view-space distance.

Source: [Efficient GPU Screen-Space Ray Tracing, JCGT](https://jcgt.org/published/0003/04/04/)
and the authors' [reference implementation and discussion](https://casual-effects.blogspot.com/2014/08/screen-space-ray-tracing.html).

AMD FidelityFX SSSR extends this principle with hierarchical cell traversal. The ray advances to
the nearest x, y, or depth boundary of the current Hi-Z cell. Crossing an x/y boundary means the
cell was empty and traversal can become coarser; crossing the depth boundary means potential
geometry and traversal becomes finer. This is materially different from multiplying a fixed
view-space step by `2^mip`.

Sources: [FidelityFX SSSR technique documentation](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/stochastic-screen-space-reflections/)
and the MIT-licensed [FidelityFX SSSR source](https://github.com/GPUOpen-Effects/FidelityFX-SSSR).

Engineering consequences:

- Keep a real front/behind bracket through Hi-Z descent and refine only at the detail mip.
- Advance to a projected cell boundary with a small direction-aware epsilon.
- Clip against the near plane and screen bounds before entering the long loop.
- Treat a thickness band as hit validation, not as a substitute for conservative traversal.
- Make the iteration cap a safety bound on cell intersections, not the normal source of ray reach.

### 2. Separate hot depth from cold radiance

The ray loop reads depth many times and scene color only after a validated hit. A scalar depth
hierarchy therefore has much better cache and bandwidth behavior than a color-plus-depth hierarchy.
FidelityFX uses a dedicated depth hierarchy, and its current documented implementation builds seven
mips. PrismShade's separate R16Float depth pyramid follows the same data-oriented principle.

Source: [FidelityFX SSSR algorithm structure](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/stochastic-screen-space-reflections/).

The hierarchy must be conservative for the depth convention. PrismShade stores positive linear
view depth, where smaller values are nearer, so the parent stores the minimum child depth. Roblox's
source depth is reversed-Z, where larger raw values are nearer; conversion must stay explicit so a
future raw-depth hierarchy does not accidentally reverse the reduction.

### 3. Classify work instead of tracing every pixel equally

FidelityFX classifies reflective tiles and pixels before intersection. It can shoot one, two, or
four rays per quad, increase the rate where temporal variance is high, skip non-reflective tiles,
and drive both intersection and denoising through indirect dispatch lists. Frostbite similarly
traces at half resolution and reuses neighboring rays, paying for several samples during the
full-resolution resolve without tracing every full-resolution pixel.

Sources: [FidelityFX SSSR tile classification](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/stochastic-screen-space-reflections/),
[FidelityFX SSSR sample controls](https://gpuopen.com/manuals/fidelityfx_sdk/samples/stochastic-screen-space-reflections/),
and [Frostbite stochastic SSR](https://www.ea.com/news/stochastic-screen-space-reflections).

For PrismShade this is a direction, not an immediate drop-in. The post hook has no verified
roughness texture, and converting one isolated fragment pipeline into a compacted compute ray list
adds buffers, atomics, indirect dispatch, writable textures, and new synchronization. Classification
should be implemented only with measurements showing enough rejected coherent area to pay for its
extra pass. A cheaper first step is to eliminate provably identity passes and make the existing
trace's early exits as coherent and early as possible.

### 4. Roughness changes sampling, not only blur radius

Frostbite importance-samples the microfacet BRDF and reuses adjacent half-resolution rays. This
preserves off-specular elongation and spatially varying roughness instead of taking a perfect mirror
ray and merely blurring its final color. FidelityFX uses GGX importance sampling with blue noise and
varies traversal rate from full rate for mirrors to quarter rate for glossy reflections.

Sources: [Frostbite stochastic SSR](https://www.ea.com/news/stochastic-screen-space-reflections)
and [FidelityFX SSSR intersection stage](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/stochastic-screen-space-reflections/).

PrismShade exposes one artistic roughness value, not a material roughness buffer. It can eventually
use that value for a GGX or VNDF direction distribution, but animated stochastic directions need
strong temporal reprojection to avoid shimmer. Until camera motion or motion vectors are verified,
adding stochastic roughness must be treated as a quality experiment rather than an unconditional
performance fix.

### 5. Denoise with variance, edges, and history age

The FidelityFX reflection denoiser uses reprojection and disocclusion detection, a variance-guided
edge-aware spatial filter, local average radiance for outlier control, neighborhood clipping, and a
history sample count. Its spatial stage uses 15 samples distributed over a 7x7 region rather than a
dense square. The temporal stage uses 9x9 statistics to clip history and blends according to sample
count.

Source: [FidelityFX Denoiser reflection documentation](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/denoiser/).

PrismShade's receiver depth, receiver normal, hit depth, radiance, confidence, YCoCg box, and age
tests are aligned with these principles. Its unavoidable weakness is same-UV history: without motion
vectors, it rejects motion reactively rather than reprojecting history to its true previous location.
That is an honest fallback, but high history weights cannot be made equivalent to a renderer-native
denoiser.

### 6. Always validate confidence and provide a fallback when possible

SSR cannot see off-screen, occluded, or back-facing source data. McGuire and Mara explicitly call
out environment maps as the normal miss fallback. FidelityFX validates screen bounds, minimum ray
movement, sky/background, hit-facing direction, thickness, and borders, then blends by confidence
with an environment probe.

Sources: [screen-space ray tracing limitations](https://casual-effects.blogspot.com/2014/08/screen-space-ray-tracing.html)
and [FidelityFX SSSR source](https://github.com/GPUOpen-Effects/FidelityFX-SSSR).

PrismShade has no verified Roblox environment texture. Its safe fallback is therefore the original
scene color through a zero confidence, not an invented reflection. A future environment fallback
should use a real bound Roblox resource or an explicit user-provided probe, never stale screen color.

### 7. Apple GPU optimization priorities

Apple silicon uses tile-based deferred rendering. Tile memory is much faster and cheaper than device
memory, but each separate fullscreen render pass that stores an intermediate and a later pass that
reloads it gives up much of that locality. PrismShade cannot merge into Roblox's original geometry
pass, so it should minimize the number and size of its own stored intermediates.

Source: [Apple: Tailor apps for tile-based deferred rendering](https://developer.apple.com/documentation/Metal/tailor-your-apps-for-apple-gpus-and-tile-based-deferred-rendering).

Apple also recommends:

- Specialize uber shaders with function constants so unreachable branches and buffer reads are
  removed when the pipeline variant is created.
- Use the correct address space; fixed read-mostly tables belong in constant memory.
- Use 16-bit types when precision permits to reduce register and memory footprints and improve
  occupancy.
- Diagnose performance with occupancy, limiter, bandwidth, divergence, and per-line shader profiler
  data instead of inferring cost from command-buffer residence time.
- Use private textures with accurate usage flags so Metal can optimize GPU layout and compression.

Sources: [Apple Metal shader performance best practices](https://developer.apple.com/videos/play/tech-talks/111373/),
[Apple GPU occupancy](https://developer.apple.com/documentation/xcode/finding-your-metal-apps-gpu-occupancy),
and [Apple GPU profiling](https://developer.apple.com/documentation/xcode/optimizing-gpu-performance/).

Half precision is not automatically safe for view depth, hit distance, traversal state, or temporal
rejection thresholds. Those values must remain float unless an A/B proves that their error stays
below the hit band across the supported near/far range. Radiance weights and packed metadata are
better candidates, but image comparisons and compiler statistics must decide.

### 8. Roblox-specific constraints

Roblox's documented general-purpose reflections are environment-derived specular lighting, not
renderer-wide SSR. Roblox recommends `EnvironmentSpecularScale` and PBR metalness/roughness maps for
material response. A Roblox staff announcement about indoor reflections states that the engine chose
dynamic environment maps for broad device support and did not ship SSR because smooth performance
was limited to high-end devices. Roblox's public post-processing surface exposes bloom, blur, color
correction/grading, depth of field, and sun rays, but not a general SSR effect.

Sources: [Roblox global lighting](https://create.roblox.com/docs/environment/lighting),
[Roblox PBR textures](https://create.roblox.com/docs/art/modeling/surface-appearance),
[Roblox post-processing effects](https://create.roblox.com/docs/environment/post-processing-effects),
and the Roblox staff announcement [Better Indoor Reflections](https://devforum.roblox.com/t/better-indoor-reflections-live-for-future-lighting/1365721).

The project-specific measurements are more useful than generic Roblox assumptions:

- The scene is RGB10A2Unorm with gamma-2.0-like sqrt encoding.
- Depth is private Depth32Float, reversed-Z, and can be full-resolution single-sample or half-
  resolution 4x MSAA depending on FastFlags.
- The scene signature appears about 2.5 times per present, so SSR must cache per present.
- The UI composite comes after the grade, so reflection work must finish before that boundary.
- A normal launch is vanilla; the injected path is explicitly launched and locally signed.

The lack of material roughness is especially important. Color-luma and horizontal-normal masks are
artistic selectors, not replacements for Roblox's metalness/roughness G-buffer. They can avoid ugly
over-application, but they cannot reproduce material-correct BRDF behavior.

## Current PrismShade SSR pipeline

At each new present token, the current implementation performs:

1. `prismshade_ssr_prepare`: scans the full-resolution footprint of every SSR texel, selects the nearest
   depth, carries color from the same source texel, and MRT-writes RGBA16F color/depth plus R16F
   linear depth.
2. Six `prismshade_ssr_hiz_downsample` render passes for a seven-level R16F hierarchy.
3. `prismshade_ssr_trace`: reconstructs a receiver normal, applies floor/gloss masks, traverses the
   hierarchy, refines a sign crossing, and MRT-writes RGBA16F radiance/confidence and RGBA16F
   normal/hit-depth/age metadata.
4. `prismshade_ssr_blur_h` and `prismshade_ssr_blur_v`: separable, confidence/depth/normal/firefly-aware
   roughness filtering.
5. `prismshade_ssr_resolve`: YCoCg neighborhood clipping and reactive same-UV temporal accumulation,
   MRT-writing radiance and metadata history.
6. The main composite depth-aware-upsamples radiance and applies full-resolution Fresnel, floor,
   gloss, distance, confidence, and DoF-coverage masks.

Repeated scene grades carrying the same present token reuse the result and do not advance the depth
pyramids or temporal history.

## Source audit

### What is already engineered well

- Exact-aspect SSR targets prevent projection drift.
- The prepare pass keeps selected color and depth coherent at silhouettes.
- The depth hierarchy is scalar R16F, while color is fetched only for the receiver and hit.
- The trace rejects sky and non-reflective receivers before its long loop.
- Origin bias, base thickness, slope, maximum thickness, and near-miss behavior are separately
  bounded.
- The trace retains its previous front-of-surface bracket through coarse descent and refines a real
  crossing.
- Private targets and pre-created mip views avoid hot-path allocation and enable Metal GPU layouts.
- Spatial filtering uses continuous support and bilateral normal/depth weights.
- Temporal resolve rejects receiver, normal, hit-depth, radiance, and confidence changes and clips
  history in YCoCg.
- Unprimed private history is never sampled as valid history.
- Once-per-present caching prevents the approximately 2.5 scene matches from multiplying SSR cost.

### P0: hierarchical traversal is not cell-boundary traversal

In `prismshade_ssr_trace`, a coarse empty sample advances by:

```text
travel += step_length * exp2(current_mip)
```

That amount is in view-space distance and is unrelated to the projected x/y boundary of the current
Hi-Z cell. It can skip several cells for a near ray, remain inside one cell for a distant grazing ray,
and distribute the fixed step budget poorly under perspective. The hierarchy therefore behaves like
a variable-stride ray march, not conservative Hi-Z traversal.

Impact: missed thin geometry, inconsistent reach, wasted resampling, and a false tradeoff between
adding steps and losing performance. Fix: solve the view-ray parameter at the next projected x and y
cell boundaries, compare those candidates with the current cell's depth boundary, and ascend or
descend according to which boundary is crossed.

### P0: the spatial chain has high bandwidth and pass count

The normal temporal path is eleven stored render passes per present: prepare, six hierarchy levels,
trace, horizontal blur, vertical blur, and temporal resolve. On an Apple TBDR GPU, each pass boundary
stores and later reloads device-memory textures.

At the common 1512x920 scene and 0.5 scale, the 756x460 SSR target contains 347,760 pixels. The seven
RGBA16F targets plus two seven-level R16F pyramids retain about 21.3 MB. At full scale the same set is
about 85 MB. This is allocation footprint, not per-frame traffic. The filters then read radiance,
depth, metadata, and history for every supported tap, making their read traffic much larger than the
stored output size.

The mirror preset has a particularly clear identity case. Its roughness is 0.04, producing a base
radius of 0.32. The filter's first support evaluates to zero, so both blur passes read and rewrite the
center texel without using a neighbor. Those two fullscreen passes can be skipped bit-for-bit.

Two other zero-contribution cases are currently encoded. The renderpass evaluates SSR when
`ssrIntensity` is zero even though the composite cannot use the result unless a debug view is active.
It also builds all six downsampled Hi-Z levels when linear traversal is selected, although that mode
reads only mip zero. Gating these paths removes work without changing a pixel.

### P0: temporal resolve allocates a thread-local array

Offline compilation with:

```text
xcrun -sdk macosx metal -std=metal3.2 -O2 -S -emit-llvm shade.metal
```

shows `alloca [8 x <2 x float>]` inside `prismshade_ssr_resolve`. The local `ring_offsets[8]` array is
runtime-indexed in a loop, so it is not promoted to registers. This increases thread-local storage
and can reduce occupancy, but physical spill traffic is not proven without an Xcode capture. The
offsets should be generated arithmetically or placed in program-scope constant address space, then
the IR should be checked again for zero SSR-local allocas.

### P0: odd Hi-Z levels drop their trailing source edge

The original `prismshade_ssr_hiz_downsample` assumed every child represented an exact 2x2 parent block.
Metal floors mip dimensions. A 189-wide parent therefore creates 94 children, and fixed `child * 2`
mapping reaches only column 187; column 188 disappears. A near surface confined to the dropped last
row or column can become far depth at coarser mips, invalidating the hierarchy's conservative claim.

Every reduction footprint must be derived from actual parent and child dimensions. The final child
then consumes the odd tail, and the minimum reduction remains conservative.

### P0: SSR reset crosses a volatile present-token slot

The UI's second contiguous reset loop originally ran from `PS_SLOT_SSR_TEMPORAL` through
`PS_SLOT_SSR_GLOSS_SOFTNESS`. That range contains volatile `ssrFrameIndex` and its pad. Applying an
SSR preset could reset the token that `PSHooking.mm` advances once per present, making SSR and other
token-cached feature chains evaluate again inside the same present. Reset ranges must stop before the
volatile fields and resume at `PS_SLOT_SSR_TRAVERSAL_MODE`.

### P0: normal reconstruction linearly filters discontinuous depth

The SSR trace describes its normal reconstruction as silhouette-preserving, but
`ssr_depth_position_at` reads the R16Float depth pyramid through `ssr_depth_linear`. The
full-resolution `scene_normal_from_depth` likewise samples Roblox's raw depth with the linear
sampler. At an object edge, interpolation creates a view depth that belongs to no surface. The
closer-neighbour choice then compares real center depth against phantom neighbours, producing
unstable normals exactly where reflection direction, Fresnel, floor selection, and temporal normal
rejection are most sensitive.

The center and four neighbours of each edge detector should be point sampled. This is both a
correctness fix and a stability optimization: preventing a false normal avoids tracing, filtering,
and accumulating a reflection that later frames must reject.

### P1: roughness is only a blur control

`ssrRoughness` controls `base_radius` in `ssr_roughness_blur`; `prismshade_ssr_trace` always reflects the
single geometric view ray. This produces a blurred mirror, not a microfacet-distributed glossy
reflection, and it cannot reproduce off-specular elongation. It also spends two fullscreen filters
to manufacture all roughness after tracing.

A future premium path should evaluate GGX/VNDF ray directions or a roughness cone and vary sampling
rate with roughness. Because this hook lacks motion vectors, stochastic directions must not ship
until their camera-motion stability is demonstrated in-game.

### P1: footprint mapping trusts the parameter instead of real dimensions

`prismshade_ssr_prepare` derives source bounds by dividing the output pixel by `ssrRenderScale`. The
render target dimensions were separately truncated on the CPU. Odd scene sizes and non-integral
scales can therefore leave a final footprint overlap or gap. The shader has both texture dimensions
only when the host passes the destination size explicitly; it cannot query attachment dimensions.
A small pass-local constant should carry the real output size so bounds derive from
`source_size / output_size`, which is exact for every window size.

### P1: rejected radiance survives at zero confidence

The original trace zeroed confidence below `ssrHitConfidenceFloor` but retained the sampled RGB.
Spatial filtering assigns even a zero-confidence tap a small nonzero weight, so invalid edge, sky,
or over-distance radiance could bleed into a valid neighbour. A rejected hit must return zero
radiance as well as zero confidence, or the entire filter must use confidence-premultiplied color.

### P1: zero history weight still advances history

With temporal enabled and `ssrHistoryWeight=0`, the original host still ran resolve, swapped history,
marked it primed, and later allowed variance blur to read it. Zero must be a true negative control:
skip resolve, disable variance guidance, and invalidate history on zero/nonzero transitions.

### P1: no work compaction

Every SSR-target pixel invokes the trace, both spatial passes, and temporal resolve. Trace rejection
is early, but rejected lanes still reconstruct a normal and write two attachments; filtering still
runs over empty or non-reflective regions so neighboring results can spread into holes. A compute
classifier and indirect ray/tile lists could remove substantial work in scenes with sparse reflective
coverage, but its additional pass and synchronization need a measured break-even on M2 Pro.

### P1: hierarchy construction uses six render passes

The seven-level pyramid is built with six progressively smaller fullscreen passes. Their pixel count
is only about one third of mip zero, but they still create six encoders and six tile store/load
boundaries. A Metal compute downsampler that generates multiple mips per dispatch could reduce
encoder and device-memory overhead. This change should follow the traversal correction so it does
not optimize a hierarchy whose cells are not crossed conservatively.

### P1: temporal history cannot reproject

History is sampled at the current UV. The resolve's reactive depth/normal/hit/radiance/confidence
tests are strong for a matrix-free fallback, but they discard rather than reproject history during
camera or object motion. Raising history weight can therefore trade shimmer for lag or ghosting.
Verified Roblox camera matrices or motion vectors would be a larger quality improvement than a more
aggressive same-UV blend.

### P2: missing renderer-native material and fallback inputs

The trace has no per-pixel roughness, metalness, prefiltered environment map, BRDF LUT, or hit normal.
It uses reconstructed receiver normals, color-luma gloss selection, and a horizontal-surface mask.
Those are useful artistic controls, but the result cannot be fully material-correct and misses cannot
reflect off-screen content. These are integration limits, not defects that extra ray steps can solve.

### P2: current performance telemetry cannot attribute SSR cost

`GPUEndTime - GPUStartTime` on the grade command buffer includes queue residence and other work. It
does not isolate the SSR passes. `prismshade_fps.txt` is the valid user-visible throughput signal,
but matched in-game runs are required and the feature's debug view must be off. A proper engineering
A/B should also use an Xcode Metal capture with pass profiler time, occupancy, bandwidth, limiter,
and divergence counters.

## Initial implementation priorities

The first implementation set should preserve or improve image quality:

1. Replace view-distance-scaled Hi-Z jumps with exact projected cell-boundary traversal while
   retaining sign-crossing refinement and all confidence tests.
2. Derive coherent prepare footprints from actual source and destination dimensions.
3. Remove the temporal resolve's private-memory array spill and verify the generated LLVM IR.
4. Point sample the center and neighbours used by SSR and full-resolution normal reconstruction.
5. Skip both spatial passes only when the shader's support is provably empty, making mirror-quality
   filtering a bit-exact zero-pass case.
6. Extend SSR diagnostics with hierarchy and spatial-pass counts so structural improvements remain
   observable without screenshots.

Higher-risk work should remain measured follow-up:

- One-pass sparse isotropic denoising versus the current separable filter.
- Multi-mip generation in one compute dispatch.
- Tile/ray classification and indirect dispatch.
- Roughness-driven GGX/VNDF rays or cone-filtered hit radiance.
- Function-constant specialization and selective half precision after an Xcode capture identifies
  the actual register or control-flow limiter.

## Independent Sol audit

A fresh `gpt-5.6-sol` agent independently inspected the shader, renderpass, parameters, presets, and
research document without editing files. It confirmed the cell-traversal, empty spatial-pass,
dimension-mapping, local-array, roughness, reprojection, allocation, and telemetry findings. Its new
highest-confidence findings were the odd-mip coverage defect, volatile present-token reset, invalid
zero-confidence radiance, missing maximum-travel termination, intensity-zero work, linear-mode mip
work, zero-history control failure, and CPU/shader scale disagreement.

The review also identified premium follow-ups that require image and profiler A/Bs rather than blind
shipping: compatible-neighbour temporal statistics, accepted-hit facing validation, normal-aware
upsampling, R16F versus R32F depth, temporal-off allocation specialization, compute mip generation,
tile compaction, and stochastic GGX/VNDF rays.

## Implemented optimization set

The first implementation applies quality-preserving or quality-correcting changes only:

1. Hi-Z footprints now derive from actual parent/child dimensions and include odd trailing edges.
2. SSR prepare receives the exact destination dimensions in a pass-local constant and maps every
   source footprint from the real size ratio.
3. Hierarchical traversal advances analytically to projected x/y cell boundaries, checks depth
   crossings inside the cell, retains the front/behind bracket, and stops at `ssrDistance`.
4. SSR and full-resolution edge-normal reconstruction point sample center and neighbours.
5. Confidence-rejected hits return zero radiance, and temporal reactive comparison uses raw history
   while clamped history remains the blend input.
6. Resolve offsets live in program-scope constant address space; optimized LLVM contains no local
   eight-element offset allocation.
7. Intensity zero/debug off disables the composite SSR block and releases resources; Linear mode
   skips six Hi-Z passes; empty spatial support skips both blur passes; zero history weight skips
   resolve and variance history.
8. Host scale clamps once to 0.25-1.0, and the normalized value is passed consistently.
9. SSR reset excludes the volatile present token and pad.
10. Diagnostics now report monotonic processed/cached totals and per-frame
    `prepare/hiz/trace/spatial/resolve` pass counts.

## Verification matrix

Structural checks:

- Clean `build/obj` rebuild succeeds and offline Metal compilation reports no validation errors.
- Generated shader IR contains no `alloca [8 x <2 x float>]` in `prismshade_ssr_resolve`.
- `PSParams` table coverage remains `duplicates=0 uncovered=0`; no contract fields are reordered.
- `/tmp/prismshade_ssr.txt` reports one processed result per present, nonzero cached-grade reuse,
  seven hierarchy levels, and the expected spatial-pass count.
- `PS_SSR_ENABLED=1 PS_SSR_DEBUG=1 PS_CONFIG=__probe_none__` remains the HOME positive control for
  a changed composite even though real reflection convergence needs in-game geometry.

In-game quality and performance checks:

- Use identical camera, window size, Roblox quality, config, and scheduler state.
- Keep SSR debug views off for timing.
- Compare SSR off, current/default quality, and mirror at matched present windows from
  `/tmp/prismshade_fps.txt`.
- Inspect thin characters, floor contacts, long grazing rays, screen edges, camera pans, and moving
  reflected objects for missed cells, self-hits, leaks, shimmer, lag, and ghost trails.
- Capture the frame in Xcode and compare the SSR passes by shader profiler time, bandwidth, occupancy,
  limiter, and divergence counters.

## Verification results

Completed on the documented M2 Pro environment:

- `build/build.sh` completed with offline Metal validation and a warning-free Objective-C++ build.
- Optimized Metal LLVM places `g_ssr_resolve_offsets` in address space 2 constant storage and contains
  no local `alloca [8 x <2 x float>]` in `prismshade_ssr_resolve`.
- Exhaustive CPU checks over dimensions 1-2048 proved complete source coverage for every Hi-Z
  parent/child reduction and SSR prepare at 0.25, 0.5, 0.75, and 1.0 scale.
- Injected Roblox pid 34612 loaded the rebuilt dylib and produced live in-game scene grades at
  1800x1101 with no Metal validation or pipeline-build errors in the checked logs.
- Default hierarchical telemetry reported `passes=1/6/1/2/1`, monotonic processed/cached totals,
  and one cached repeat per processed present.
- The live Mirror configuration reported `passes=1/6/1/0/1` at 1800x1101, proving both identity
  spatial passes were eliminated at full reflection resolution.
- The SSR convergence probe produced nonzero confidence and the composite positive control produced
  `changed=1` on in-game geometry.

These checks validate build integrity, structural work elimination, execution, and a positive visual
change. They do not replace a matched fixed-camera SSR-off/on throughput test or an Xcode Metal
capture. Those remain required before claiming an exact frame-time improvement or selecting the
higher-risk compute, precision, compaction, or stochastic-sampling follow-ups.

## Sources

- Morgan McGuire and Michael Mara, [Efficient GPU Screen-Space Ray Tracing](https://jcgt.org/published/0003/04/04/).
- Tomasz Stachowiak and Yasin Uludag, [Stochastic Screen-Space Reflections](https://www.ea.com/news/stochastic-screen-space-reflections).
- AMD GPUOpen, [FidelityFX Stochastic Screen-Space Reflections](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/stochastic-screen-space-reflections/).
- AMD GPUOpen, [FidelityFX SSSR source](https://github.com/GPUOpen-Effects/FidelityFX-SSSR).
- AMD GPUOpen, [FidelityFX Denoiser](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/denoiser/).
- Apple, [Tailor apps for Apple GPUs and tile-based deferred rendering](https://developer.apple.com/documentation/Metal/tailor-your-apps-for-apple-gpus-and-tile-based-deferred-rendering).
- Apple, [Learn performance best practices for Metal shaders](https://developer.apple.com/videos/play/tech-talks/111373/).
- Apple, [Finding your Metal app's GPU occupancy](https://developer.apple.com/documentation/xcode/finding-your-metal-apps-gpu-occupancy).
- Roblox, [Global lighting](https://create.roblox.com/docs/environment/lighting).
- Roblox, [PBR textures](https://create.roblox.com/docs/art/modeling/surface-appearance).
- Roblox, [Post-processing effects](https://create.roblox.com/docs/environment/post-processing-effects).
- Roblox staff, [Better Indoor Reflections](https://devforum.roblox.com/t/better-indoor-reflections-live-for-future-lighting/1365721).
