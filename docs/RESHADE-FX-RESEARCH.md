# ReShade FX on PrismShade: Research

> Research record. This captures what was learned before the ReShade FX runtime is built.
> It is not an authoritative source map; `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> remain the sources of truth. Claims are marked as verified from source, measured in a
> previous implementation, or unverified.

Date: 2026-09-24

## Purpose

The devs want real ReShade FX effects and presets to run inside PrismShade on macOS, with
the effects list the Windows community already uses. Priorities, in the devs' order:

1. Screen-space reflections that hold still when the camera moves.
2. Any ReShade preset `.ini` and ReShade configuration file loads and behaves as it does on
   Windows.
3. Every uniform value is accepted, including colors and values outside a slider's range.
4. MXAO and the presets built on it look like their Windows screenshots instead of harsher.

## Sources

| Source | Status | Used for |
|---|---|---|
| [crosire/reshade](https://github.com/crosire/reshade) `source/runtime.cpp`, `runtime_gui.cpp`, `ini_file.cpp`, `effect_*.cpp` | Authoritative for ReShade semantics | Preset, config, uniform, and editor behavior |
| [crosire/reshade-shaders](https://github.com/crosire/reshade-shaders) `slim` `ReShade.fxh` | Authoritative for the standard depth helper | Depth linearization |
| [prism-shader/prism-shade](https://github.com/prism-shader/prism-shade) | Deprecated | A previous FX stage, camera probe, and their measured results |
| The devs' effect list (477 effects, 42 repositories) | Informational | Test corpus and feature coverage |
| Effect sources: qUINT, iMMERSE, BaBa, ZealShaders and others | Upstream behavior | Camera and depth assumptions inside effects |

The effect repositories are cloned locally for testing only, shallow and pinned, under
`~/Library/Application Support/PrismShade/fx-library/` with a `manifest.json` recording
each repository's commit. 465 of the 477 listed effects resolve to a file. The 12 that do
not were renamed or removed upstream and are listed in the manifest. Nothing from that
library is committed or redistributed.

## Findings

### 1. SSR geometry depends on a depth curve that is wrong for Roblox

Verified from source. Almost every depth-aware effect in the list reconstructs view space
the same way. `ReShade.fxh`, `qUINT_common.fxh`, and iMMERSE `mmx_depth.fxh` all
linearize with:

    d = RESHADE_DEPTH_INPUT_IS_REVERSED ? 1 - raw : raw
    linear = d / (FAR_PLANE - d * (FAR_PLANE - 1))

This is exact only for a conventional projection with a near plane of 1 and a far plane of
`RESHADE_DEPTH_LINEARIZATION_FAR_PLANE`. The effects then scale by that far plane and a
field of view to get positions:

- `qUINT_ssr.fx`: a `SSR_FIELD_OF_VIEW` uniform, default 50, with a tooltip conceding that
  ReShade's depth linearization "is not always precise".
- `qUINT_mxao.fx`: a hard-coded vertical field of view of 75.
- iMMERSE: `_MARTYSMODS_GLOBAL_FOV`, default 60.
- BaBa SSR: a `VERTICAL_FOV` uniform.

Roblox depth is reversed-Z (PLAYBOOK, measured). Its near plane, whether its far plane is
finite, and its field of view are unverified. As an illustration only: if the projection
were infinite reversed-Z with a near plane of 0.1, the standard curve with a far plane of
1000 would reconstruct a point 2 studs away at 18.6, one 10 studs away at 90, and one 100
studs away at 500. A flat floor reconstructed that way is curved, so its normals change
as the camera turns, and reflections slide with the camera. That matches the symptom the
devs reported, and it would also make MXAO read false occlusion.

This is the strongest hypothesis for the reported SSR behavior, not a measurement. It
becomes testable once the projection is extracted (see Next measurements).

### 2. PrismShade controls the depth texture, so the curve can be made exact

ReShade defines `DepthBuffer` only as a depth texture that the `RESHADE_DEPTH_*` macros
describe. PrismShade chooses both the macros and the texture. Given the true view depth `z`
from Roblox's real projection, the value that makes the standard helper return exactly
`z / FAR_PLANE` under the active macros is:

    lin = clamp(z / FAR_PLANE, 0, 1)
    d   = lin * FAR_PLANE / (1 + lin * (FAR_PLANE - 1))
    raw = RESHADE_DEPTH_INPUT_IS_REVERSED ? 1 - d : d

Writing that into the effect-facing depth texture keeps every effect's source and every
preset's macros unchanged, and makes the reconstructed geometry linear. It depends on real
camera data, so it waits on camera extraction. Effects that call the helper with
`RESHADE_DEPTH_INPUT_IS_LOGARITHMIC` or offsets need the matching inverse; the canonical
encoding must follow the macros actually compiled into each effect.

Implemented by [ADR 0009](adr/0009-reshade-effects-read-depth-as-distance.md) with the
built-in effects' clip planes instead of extracted camera data: a near plane of 0.1
measured on macOS, and a far plane that is not measured. Offsets move where effects
sample, not the value they read, so the encoding needs no inverse for them. Since
[ADR 0010](adr/0010-depth-as-on-windows-unless-a-preset-asks.md) it applies only to presets
that turn on Real distances, because presets tuned on Windows expect Roblox's own curve, and
since [ADR 0011](adr/0011-depth-of-field-reads-distance.md) to depth-of-field effects in
every preset.

### 3. Field-of-view uniforms should be able to follow the real camera

With linear depth, an effect's field-of-view uniform is only correct at the camera's real
value. Windows presets carry hand-tuned values that compensated for the curved depth. An
opt-in per-effect binding that drives known field-of-view uniforms, such as
`SSR_FIELD_OF_VIEW` and `VERTICAL_FOV`, from the extracted camera would fix this without
changing ReShade semantics when it is off. Hard-coded values such as qUINT MXAO's `75`
and iMMERSE's `_MARTYSMODS_GLOBAL_FOV` are preprocessor or source constants. The macro
can be set per effect through `PreprocessorDefinitions`, which ReShade already supports;
the qUINT constant cannot without editing the effect, which is out of scope.

### 4. Preset and configuration semantics

Verified from `runtime.cpp` and `ini_file.cpp`:

- Lines are trimmed. Lines starting with `;`, `/`, or `#` are comments. A UTF-8 BOM is
  skipped. `[section]` starts a section; `key=value` adds to it; a repeated key appends.
- Values split on single commas; `,,` is an escaped literal comma.
- Global keys: `Techniques` (entries `Name@File.fx` or bare `Name`),
  `TechniqueSorting`, `PreprocessorDefinitions`, and `Key<technique>` toggle keys.
- Each effect's section is named by its file name, for example `[qUINT_ssr.fx]`, and holds
  one key per uniform plus optional `PreprocessorDefinitions` and `Key<uniform>`.
- On load every non-special uniform without `nosave` is reset to its default, then the
  preset value is read by base type (int, uint and bool, or float) for all components.
  Values are not clamped to `ui_min` or `ui_max`.
- A technique with the `enabled` annotation is always on. Otherwise it is on when the
  preset names it as `Name@File.fx` or as `Name`.
- Sorting falls back to the configuration's `TechniqueSorting`, then to `Techniques`.
- `ReShade.ini` `[GENERAL]` carries `EffectSearchPaths`, `TextureSearchPaths`,
  `PresetPath`, and global `PreprocessorDefinitions`. On Windows the `RESHADE_DEPTH_*`
  macros usually live here rather than in a preset, so importing a configuration file
  matters as much as importing a preset.
- A change to preprocessor definitions triggers recompilation.

### 5. Every value accepted

Verified from `runtime_gui.cpp`. ReShade's editor never applies
`ImGuiSliderFlags_AlwaysClamp` to effect variables, so a Ctrl+click typed value is kept.
Sliders fall back to 0 to 1 only when `ui_min` and `ui_max` are absent and the type is
`slider`; drag and input types are unbounded. Colors use `ColorEdit3` and `ColorEdit4`
without `ImGuiColorEditFlags_HDR`, which the vendored Dear ImGui clamps to 0 to 1
(`imgui_widgets.cpp`, `DragFloat(..., 0.0f, hdr ? 0.0f : 1.0f)`), so even ReShade cannot
edit a color above 1 in its UI, although a preset can set one.

PrismShade can accept every value by keeping ReShade's unclamped storage and adding the HDR
flag to color editors. That is a UI extension only; stored values and effect behavior are
unchanged.

### 6. What the previous PrismShade FX stage got wrong

Verified from the deprecated repository's source:

- It edited only the first component of every uniform and drew every uniform as a float
  slider. A `float3` color such as ZealShaders `AdaptiveRim.fx` `Color` could only have
  its red channel changed, and combos, radios, checkboxes, and matrices had no widget.
- A uniform without a declared range was confined to 0 to 1.
- It drove only `timer`, `frametime`, and `framecount`. The effect list also uses
  `mousepoint`, `mousebutton`, `key`, `random`, `pingpong`, `overlay_open`,
  `mousedelta`, `bufready_depth`, and the depth-size sources, which then read as zero.
- It forced `RESHADE_DEPTH_LINEARIZATION_FAR_PLANE` to the engine's guessed far plane
  (3000) and ignored preset and configuration macros, which changes every depth-aware
  effect's curve relative to the Windows presets.
- It set `BUFFER_COLOR_BIT_DEPTH` to 8 while the scene is RGB10A2.
- "X is still compiling." appeared forever when: compilation only ran inside the frame
  encode, which returns early when effects are off, the chain toggle is off, or no scene
  is detected; texture-pool failures and zero-pass results set no error; and
  `rgb10a2`, `r32u`, `r32i`, `rgba32u`, and `rgba32i` had no Metal format, so effects
  declaring them failed silently.
- Compilation, including Metal library compilation, ran synchronously on the render
  thread while holding the chain lock.
- It ran effects at the full Retina backing resolution. A previous measurement recorded
  qUINT SSR at about 20 FPS at 2880x1800. Pixel-sized kernels in Windows presets tuned
  near 1080p also cover half the screen area at twice the resolution.

### 7. Color encoding differs from Windows

Measured previously (PLAYBOOK): the scene PrismShade intercepts is RGB10A2, sqrt-encoded
gamma 2.0 HDR, before Roblox's composite. ReShade on Windows runs on the final 8-bit
backbuffer after Roblox's composite and with the UI already drawn. Running effects on the
pre-composite scene is what keeps the UI out of reflections, but it means effects see a
different transfer curve and range than they were tuned on. What the composite does to
the scene is not yet measured. Until it is, looks that differ from Windows may be color
encoding rather than effect behavior.

## Design implications

- Compile off the render thread, independent of whether effects are enabled, and give
  every failure a visible error. An effect is ready, failed with a reason, or compiling
  with a timeout.
- Map every `reshadefx::texture_format`; an unmappable one is an error, not silence.
- Implement every special uniform source ReShade defines. Sources that cannot be supplied
  on macOS read zero and are listed in diagnostics.
- Load presets and `ReShade.ini` with ReShade's parser rules, honor global and per-effect
  `PreprocessorDefinitions`, and never clamp stored values.
- Draw each uniform with ReShade's widget for its `ui_type` and type, across all
  components, with HDR color editing.
- Feed effects a canonical depth texture derived from the real projection, and offer an
  opt-in field-of-view binding, both only after camera extraction is verified.
- Run effects in the display encoding they were tuned for once the composite transfer is
  measured, and at a configurable internal resolution.

## Next measurements

1. Projection: extend the camera probe to dump the uniform block bound with the
   camera-to-world transform at buffer index 1, and find the view-projection or projection
   matrix. Derive near plane, far plane or infinite far, and vertical field of view.
   Positive control: a known in-game field-of-view change must move the derived value.
2. Composite transfer: sample the same non-UI pixels before and after Roblox's composite
   and fit the scene-to-display curve. Positive control: a solid-color test scene.
3. Depth curve: with the projection known, reconstruct a flat floor and confirm its
   normal stays constant while the camera yaws and pitches, with and without canonical
   depth.

## Open questions for the devs

- "Remlight" was read as ZealShaders `AdaptiveRim.fx`, whose `Color` is a `float3`
  color. If it was another effect, such as RoShade's `RimLight.fx`, that effect is not in
  the list.
- Which reference presets, with their `ReShade.ini`, define the target look for SSR and
  MXAO.
