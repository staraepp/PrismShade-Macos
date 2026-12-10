# PrismShade architecture

PrismShade is a private macOS Metal post-processing framework injected into Roblox only by
the explicit project launcher. A normal Roblox launch remains vanilla unless the devs turned
on persistent mode (ADR 0058). The engine detects
the 3D scene target, grades it immediately before Roblox composites its UI, and draws its own
Dear ImGui overlay after that composite.

This document describes the current implementation. Behavioral constraints and measured
runtime facts live in `docs/PLAYBOOK.md`; build, signing, launch, and verification commands
live in `docs/OPERATIONS.md`.

## Frame lifecycle

### Current macOS lifecycle

```text
loader entry
   -> ps_runtime_start
   -> install layer and private AGX hooks
   -> observe render-pass descriptors
   -> classify the scene and resolved depth targets
   -> wait for the fmt=80 UI/FX composite boundary
   -> encode PrismShade render coordinator
      -> source preparation and meters
      -> bloom and screen-space effects
      -> composite lighting and creative grade
      -> optional sharpen/clarity handoff
      -> optional deband terminal write
      -> ReShade FX techniques, on every grade
   -> Roblox composites its UI
   -> ReShade FX techniques instead, when effects apply after the UI
   -> frame generation, when its switch is on: the generated image and a copy of the frame go
      to frame generation's own window over the game's
   -> PrismShade overlay encodes onto the drawable, and again onto those two images
   -> frame generation's presenter queue presents those two; the game's drawable presents
      underneath
```

The ordering is a contract. Scene grading at the scene encoder's own `endEncoding` is too
early because later Roblox passes overwrite it. The stable boundary is immediately before
the UI/FX composite reads the scene. MSAA color grades the single-sample resolve and
reversed-Z depth resolves with Max, once a GPU probe has shown the device honours Max
([ADR 0025](adr/0025-the-depth-resolve-is-checked-on-the-gpu-before-it-is-forced.md),
`PSDepthResolveProbe.{h,mm}`); a device that fails it keeps Roblox's pass as issued.

## Dependency direction

```text
loader entry
   -> runtime start
   -> hooking
      -> scene detection
      -> render facade
      -> overlay facade

render coordinator
   -> parameter snapshot
   -> render infrastructure
   -> effect lifecycles
   -> LUT service
   -> diagnostics

overlay host
   -> input snapshot
   -> panel registry
      -> generic indexed engine API
      -> read-only service/state facades
```

Parameters do not depend on Metal, hooks, config, LUT, or UI. Panels never access the live
parameter store directly. Optional features are statically known modules; the project does
not use a dynamic plugin abstraction for its render graph.

## Source map

### Engine API and parameters

- `engine/api/PSEngine.h` is the seven-symbol generic public capability surface.
- `engine/params/PSParams.h` is the append-only 504-float, 2,016-byte CPU ABI.
- `engine/params/PSParamIndex.h` derives indexed slots with `offsetof`.
- `engine/params/PSParamTable.h` maps stable config names to every float slot and marks
  volatile runtime values.
- `PSParamDefaults.mm`, `PSParamEnvironment.mm`, and `PSParamStore.mm` separate default
  construction, launch overrides, synchronized storage, and validated batch transactions.

The render thread takes one locked value snapshot and works on its local copy. Config loads
and presets publish batches atomically. Non-finite writes are rejected before publication.

The parameter ABI has four enforced controls:

1. Host tests freeze its slot count and byte size.
2. Every slot must have one unique named table row.
3. The complete default image has a frozen byte-level hash and every default must be finite.
4. `tools/verify_shader_contract.py` compares the CPU and expanded Metal layouts
   field-for-field.

The contract remains append-only even though drift is detected automatically. Existing
fields may not be reordered, inserted between, removed, or retyped.

### Configuration and LUT services

- `engine/config/PSConfig.mm` owns named snapshot storage and file operations. A config
  made from the defaults (`ps_config_create_from_defaults`) is written before the values
  and LUTs reset, so one that can't be saved leaves the look as it was.
- `engine/config/PSConfigValue.cpp` owns strict finite float parsing and name sanitation.
- `engine/lut/PSLut.mm` owns the async catalog, device-scoped GPU publication, hot reload,
  selection state, and preview generation. Nothing it hands out points into its own state:
  a texture is returned retained (`__bridge_transfer` on the caller's side), and the last
  error and a preview strip are copied into the caller's buffer under the lock.
- `engine/lut/PSLutCube.cpp` owns strict `.cube` parsing.
- `engine/lut/PSLutGrid.cpp` owns allocation and trilinear grid sampling.
- `engine/lut/PSLutImage.cpp` owns PNG strip and square-atlas layout detection and texel
  mapping; `PSLut.mm` only decodes the image to 8-bit sRGB.

Config files key on names, never slots. A load starts from defaults, applies known saved
keys, drops unknown keys, and leaves volatile slots untouched. The complete transaction is
published once, so malformed input cannot leave a half-applied live state.

LUT selection and Metal-device publication are synchronized. Async jobs carry generations,
so an older completion cannot replace a newer user selection. A selected LUT whose file is
missing empties its slot, as a failed load does, and the slot reports the error under that
name (`prismshade_lut`). Hot reload compares the file's modification time to the
nanosecond and its size with those of the version loaded, so a failed load is tried again
whenever the file changes, even within the same second. Imports use a sibling
temporary and rename. 1D and 3D tables both honour each channel's `DOMAIN_MIN` and
`DOMAIN_MAX`. Parser fixtures cover valid 1D/3D tables, each with a domain, and malformed,
truncated, non-finite, extra-sample, and trailing-garbage inputs.

### Render infrastructure

- `engine/render/PSPipelineBuilder.mm` loads functions and creates pipeline variants.
- `engine/render/PSRenderPipelineSet.mm` owns the complete named pipeline set and reset.
- `engine/render/PSFullscreenPass.mm` centralizes fullscreen render encoding and ordered
  texture publication.
- `engine/render/PSRenderTarget.mm` centralizes target allocation.
- `engine/shader/PSCompositeBindings.h` is shared by CPU and Metal and names all 18
  composite textures.

The active `MTLDevice` is explicit. A device transition resets pipelines, targets, histories,
meters, readback rings, counters, and dummy resources before rebuilding against the new
device. The base grade remains behind the stable `PSRenderPass.h` facade while extraction
continues.

### Effect lifecycles

Feature-owned CPU modules currently include:

- `engine/effects/ao/PSAOEffect.mm`: prepared color/depth pack, AO target, bilateral
  scratch, allocation, token gating, and output snapshot.
- `engine/effects/gi/PSGIEffect.mm`: GI color/depth pack, target, bilateral scratch,
  allocation, token gating, and output snapshot.
- `engine/effects/dof/PSDoFEffect.mm`: CoC pack, near/far fields, fill scratch, allocation,
  token gating, and output snapshot.
- `engine/effects/dof/PSDoFFocusEffect.mm`: autofocus meter, mip reduction, three-buffer
  readback ring, wall-clock adaptation, and synchronized live state.
- `engine/effects/exposure/PSAutoExposureEffect.mm`: exposure meter, mip reduction,
  three-buffer readback ring, wall-clock adaptation/release, and synchronized live state.
- `engine/effects/color/PSGradeResolver.cpp` and `PSColorMath.cpp`: pure CPU color matrix and
  stage-flag resolution.

`engine/neural/PSNeuralEffect.mm` owns the separate optional trained-lighting lifecycle: checkpoint
validation, compute pipelines, feature/history targets, temporal reprojection, GPU timing and the
adaptive policy. `engine/shader/PSNeural.metal` reconstructs the checkpoint inputs and runs the
mixed-precision MLP. The composite consumes its bounded signed correction through binding 17.

An effect module's `active` output means the output was drawn this frame; one that cannot
draw because a pipeline or target is missing reports itself inactive, and the coordinator
then switches the effect off in the composite's parameters rather than binding a stand-in
texture for it to sample.

`engine/renderpass/PSRenderPass.mm` remains the explicit static coordinator and still owns
the not-yet-extracted SSR, flare, god-ray, sharpening/clarity, deband, bloom, composite, and
diagnostic-probe lifecycles. This is the primary remaining modularity debt, tracked in
`docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md`.

The coordinator deliberately stays explicit. An opaque automatic render graph would make
the measured ordering and terminal handoffs harder to inspect. Effect extraction replaces
ownership, not the established sequence.

### ReShade FX

ReShade FX effects run through a compiler and a runtime in `engine/reshade/`:

```text
.fx source
   -> reshadefx preprocessor and parser (third_party/reshadefx)
   -> SPIR-V, per entry point
      -> recursion check, index clamping, sampler LOD bias
   -> SPIRV-Cross MSL
      -> bounds-checked texel reads and writes, Metal fix-ups
   -> Metal libraries and pipelines, per frame size
   -> techniques encoded in preset order after the deband write
```

- `PSFXCompiler.cpp`: the front end and SPIR-V to MSL translation. Pure CPU; the host
  corpus checker and unit tests use it directly. In ReShade's Performance Mode, uniforms
  with an initializer become specialization constants filled from the preset; they lose
  their SpecId before SPIRV-Cross, so Metal sees plain constants it can fold. Sampler state
  is baked into the Metal source as constexpr samplers, which take no LOD bias before MSL 4,
  so a sampler's `MipLODBias` is applied at each sample in the SPIR-V instead.
- `PSFXBuild.mm`: Metal libraries, pipelines and textures for a compiled effect, textures
  shared by name as in ReShade, and `ps_fx_encode_technique`, translated from ReShade's
  `render_technique`. A texture's `source` is found in the texture search paths with
  backslashes read as folder separators, as ReShade on Windows reads it; includes get the
  same treatment in the preprocessor (`third_party/reshadefx/PATCHES.md`). A texture's
  sRGB view (`SRGBTexture`, `SRGBWriteEnable`) is made without
  `MTLTextureUsagePixelFormatView`, which a linear/sRGB view does not need and which
  turns off Apple GPUs' lossless compression of the texture. A sampler whose texture the
  same pass renders to (ReShade's error X3020, which ReShade still runs) is bound to the
  1x1 texture reading zero, as Direct3D 11 reads it, rather than to the attachment, which
  Metal leaves undefined (ADR 0021); `ps_fx_pass_renders_to` in `PSFXCompiler.cpp`
  decides, and the compiler adds a warning naming the texture.
- `PSFXImage.cpp`: decodes a texture's `source` with ReShade's stb decoders. DDS files go
  through `third_party/stb/stb_image_dds.h`, which reads uncompressed texels in the layout
  their DXGI format or legacy bit masks declare and refuses a file that ends before its
  texels (`third_party/stb/PATCHES.md`); legacy files with one color channel read grey,
  as ReShade reads them.
- `PSFXIni.cpp`, `PSFXPreset.cpp`, `PSFXUniforms.cpp`: ReShade's INI dialect, preset
  technique lists, and uniform storage with special sources. Values are never clamped.
  `bufready_depth`, which ReShade's bundled Generic Depth add-on sets, is true on frames
  whose effects get depth; other add-on sources read zero. A uniform's toggle key
  (`Key<Name>` in the preset) flips a bool or steps a list to its next item, as ReShade
  does, while its effect renders, and the preset saves the value; in Performance Mode
  a uniform compiled in as a constant takes no key, as in ReShade. A recompile that
  keeps every uniform's name, type and place refreshes labels, ranges and defaults and
  keeps the values (`PSFXUniformStore::refresh`); a reset then goes to the new default.
  One that changes the layout or a uniform's source starts the uniforms again, carrying
  edited values over by name through the preset. An effect has one set of uniform values
  for every frame size it is built at, and each built effect records the layout it was
  compiled with: a compile for a size other than the one on screen takes the values over
  only while the layout is kept, and a frame whose built layout differs from the values'
  takes them over itself when it is drawn, so sizes whose layouts differ and that
  alternate every frame restart the values each time.
- `PSFXRuntime.mm`: effect discovery from `ReShade.ini`, three compiler threads with
  64 MiB stacks, one Metal build per frame size, preset load and save, and `ps_fx_render`.
  A new `ReShade.ini` searches `~/Library/Application Support/PrismShade/Shaders/**`
  (`ps_fx_shaders_directory`, ADR 0006), with the official pack's
  `Shaders/reshade-shaders` listed first; any search path the file lists is read as
  ReShade reads it. Save As writes the new preset before it becomes the active one in
  `ReShade.ini`, and a save that can't be written leaves its edits unsaved for the next
  save or preset switch. Each frame size an effect compiles for is marked with the
  generation the compile is for, so a compile made stale by a newer change clears only its
  own mark.
- `PSFXBlocklist.cpp`: techniques the runtime never runs, and the reason the overlay shows
  ([ADR 0014](adr/0014-techniques-named-os-are-blocked.md)). Every technique named OS_ is
  blocked; it stays off whatever turns it on, and presets keep listing it.
- `PSFXTechniqueOrder.cpp`: the technique list's order. Techniques the preset lists come
  in its order; the rest follow, each effect's together in declaration order, effects
  sorted by their first technique's label and then by load order.
- `PSFXFrameSizes.cpp`: which frame sizes keep their Metal builds. Two are kept; a new size
  drops the least recently used other one, never the size the frame renders at.
- Hosts other than the game: `ps_fx_set_host_paths`, called before the runtime starts,
  gives a host its own support folder (ReShade.ini, presets, startup guard) and log, so it
  never writes the game's. `ps_fx_set_frame_clock` replaces the wall clock with a
  recording's frame number, frame time, timer and date; a frame's `random` values then
  depend only on the recording's seed and the frame number (`ps_fx_apply_frame_clock`),
  so a frame renders the same wherever a render starts. `pingpong` still accumulates
  from frame to frame. `ps_fx_reset_history` returns what effects carry between frames to
  how a build leaves it: the textures they draw into or write at the current size are
  cleared and their source images loaded again, and runtime-driven uniforms start over.
  `ps_fx_depth_ready` starts and reports the pipelines that give effects depth.
- `tools/render/` builds `prismshade-render`, the first such host, one file per command.
  `PSRenderHost.mm` holds `main` and what the commands share: its own folder under
  `~/Library/Application Support/PrismShade/Render`, a `ReShade.ini` that takes the game's
  search paths and depth definitions, and effects at the after-UI stage. The `frame`
  command (`PSRenderFrame.mm`) renders one captured frame and writes it once
  `techniques_last_frame` in the summary shows every enabled technique that built was
  drawn. The `export` command (`PSRenderExport.mm`) renders a recording into a video ([ADR
  0018](adr/0018-exports-render-a-recording-the-same-way-every-time.md)):
  `PSExportPlan.cpp` works out the frames rendered and shown at a constant rate, the
  warm-up, the encoded size and each frame's clock; `PSClipReader.mm` reads the two movies
  in step with `frames.bin`, color as 16 bits a channel that `ps_clip_upload` rounds to the
  8-bit frame (the decoder's own 8-bit output truncates); each frame's depth codes are unpacked on the GPU and effects
  run on it with its clip planes, primed first on the first frame with time held still and
  then reset; `PSExportWriter.mm` encodes H.264 or HEVC with the sound as AAC through
  AVAssetWriter, feeding the sound whenever the writer takes it while the video waits and
  marking it finished once it is all in. The `poster` command (`PSRenderPoster.mm`) writes
  one recorded frame as it was recorded, by default the one a third of the way through, as
  a JPEG for the launcher's Clips page. The `probe` command (`PSRenderProbe.mm`) writes
  one recorded frame, its unpacked depth and, with a preset, the effects' output as raw
  files beside a JSON description, so each stage of a recording can be compared with what
  the game drew (`tools/recording-check/`). The `serve` command (`PSRenderServe.mm`) answers
  the launcher's preview, one JSON line each way: it opens a recording, listing each
  frame's time, and sends any recorded frame, scaled down, as a JPEG, as recorded through
  AVAssetImageGenerator or through a look. Look frames take the export's path,
  `PSClipFrames.mm`, shared by both commands: the recorded frame and its depth codes go to
  the GPU, depth is unpacked, and `ps_fx_render` draws with the frame's clip planes and
  clock. The preview keeps effect history only across the next recorded frame asked for; a
  jump, a step back and the same frame again all reset it, so a paused frame looks the
  same however often a setting change draws it again. It calls a look ready only when the
  frame drew every technique that built, reading
  `PSFXRuntimeSummary::techniques_awaiting_guard` for techniques still waiting for the
  startup guard. It runs the runtime with its own folder, `Render/Preview`, and log,
  `/tmp/prismshade_preview.txt` (`ps_render_start_runtime`'s support and log arguments),
  on copies of the presets it is given. SIGTERM and SIGINT end it through
  `ps_fx_exit_cleanly_from_signal`, which removes its startup guard and exits, so a stop
  the launcher asks for never counts as a crash; the launcher's `render_helper.rs` ends
  it that way and kills it only after two seconds without an exit. `PSLookSettings.mm` lists the look's techniques
  and their effects' settings as the overlay's simple view does, reusing its
  `PSSimpleEffectList` from `ui/pages` for which techniques are listed and deriving each
  setting's control from its `ui_type` as the simple view draws it; it changes them
  through the runtime's generic technique and uniform calls. Its catalog lists every
  installed effect for the editor's "Add an effect" picker, and an add turns on an effect's
  first switchable technique that is off, asking the runtime to load the effect first when
  the preview skipped it (`ps_fx_request_effect`, which needs a rendered frame) and finishing the add
  on the next look request once it has loaded. It saves the look with
  `ps_fx_save_preset` into the runtime's working copy, which it then copies to the path
  asked for through a hidden partial file, so the runtime never adopts that path. The
  launcher's clip editor runs `export` for its Export panel; see
  `docs/RECORDING-AND-EDITOR-PLAN.md`.
- Technique times: while the Statistics page or the simple Home is drawn it calls
  `ps_fx_request_technique_times` each frame, and for a second after the last call each
  technique's encoding is timed on the CPU and the encoder attaches a timestamp sample buffer
  at the start of its first encoder and the end of its last one. GPUs without stage-boundary
  counter sampling report CPU times only. Otherwise the encoders are created exactly as
  before.

The runtime is the composition point: `ps_runtime_start` requests it, the overlay's
present path starts it at Roblox's first presented frame, and the render coordinator calls
`ps_fx_render` with the scene, its resolved depth, the clip planes the built-in effects use
(`depthNear` and `depthFar`) and a scene epoch from the hook. By default effects read
Roblox's depth unchanged, as ReShade does on Windows, copied out of its depth format once a
frame. A preset with Real distances on (`PrismShadeRealDepth=1`, switched in the overlay's
Settings page under a Depth header that starts closed;
[ADR 0010](adr/0010-depth-as-on-windows-unless-a-preset-asks.md)) instead gets a
full-screen pass that turns depth into distance through those planes and encodes it so that
each effect's own `RESHADE_DEPTH_*` linearization returns the distance over its far plane,
once per frame for each distinct set of definitions
([ADR 0009](adr/0009-reshade-effects-read-depth-as-distance.md)). Depth-of-field effects,
named by file, read that distance in every preset
([ADR 0011](adr/0011-depth-of-field-reads-distance.md)); the runtime picks each technique's
depth, so one frame can need both. The compiler folds each
definition the effect consulted with the effect's own preprocessor and parser, so
`(250*2)` or another macro's name reads as the effect reads it; an effect whose definition
doesn't fold to a number gets no depth there, and `bufready_depth` says so. Effects
compile at the frame size remembered in `ReShade.ini` from the start, so they are ready
when the first scene appears; background compiles use every compiler thread until then
and one afterwards. The grade reaches the same scene about 2.5 times per present, each time
after a new render of it. The grade is written back into the scene, so the coordinator copies the
scene into the intermediate texture before grading and records which scene texture and render
(`PSCleanScene`, `engine/renderpass/PSCleanScene.h`) the copy holds. A scene that reaches the
composite again with no new render, as on Home, is graded again from that copy instead of from
the grade it already holds, and the effects see it as a new image (epoch 0); a render the copy
doesn't hold, or that has no epoch, is copied first. The epoch keeps effects from running on a
scene they already processed only when nothing regrades it.

Effects run at one stage. By default that is the scene grade above, beneath Roblox's UI and
before its tonemapping. With `ApplyEffectsAfterUI` set they run on the presented image
instead, as ReShade does: the drawable present hook calls `ps_render_present_effects`
before the frame capture and the overlay. When they commit work, or the overlay does, the
present itself runs from the scheduled handler of an empty command buffer committed after
them, because Roblox presents from Metal's completion queue and the display does not wait
for work scheduled after `-present`. Their depth is an unchanged copy the composite's command
buffer takes through `ps_render_snapshot_present_depth`, handled like the scene's depth
when the effects run, since a present can come before,
between or after the next frame's scene passes; it is dropped only after three presents in
a row without a new scene pass. `ps_fx_render` returns early for the stage not chosen. See
[ADR 0003](adr/0003-reshade-fx-after-ui-option.md). The after-UI stage passed its first
in-game controls on 2026-09-25 on a 4x MSAA scene (see `docs/PLAYBOOK.md`); a menu without
scene depth and a scene without MSAA are still unverified.

Effects get the keyboard and mouse as ReShade gives them: `ui/PSInput.mm` tracks keys as
Windows virtual-key codes (`PSFXKeys.cpp` maps the Mac's key codes) and the cursor in
window units, whether or not the overlay is open, and the overlay hands that state to the
runtime once per present. Technique toggle keys and the `key`, `mousepoint`, `mousedelta`,
`mousebutton` and `mousewheel` sources read it, with the cursor scaled to the effect
frame's pixels. Presses PrismShade's own bindings consume, and typing or clicking into the
overlay, stay away from the effects. Not yet verified in game.

Effects compile with relaxed math (infinities and NaN kept) everywhere, and with precise
transcendentals on Intel and AMD GPUs only
([ADR 0027](adr/0027-intel-and-amd-gpus-compile-effects-with-precise-transcendentals.md)),
so Apple silicon keeps the verified looks.

Failure stays local. A failed compile or build turns off that effect only. A GPU fault turns
off the effect whose settings changed last; a fault with no such effect stops all effects
until they reload. A command buffer macOS discarded because another process faulted the GPU,
or because the process lost the GPU, is not a fault of the effects and only gets logged
([ADR 0026](adr/0026-effects-survive-gpu-resets-they-did-not-cause-and-read-only-what-non-apple-drivers-answer.md)). Hard limits
([ADR 0019](adr/0019-effects-have-hard-gpu-limits.md), `PSFXSafety.{h,cpp}`) pause effects
when frames carrying them average over 100 ms on the GPU for 2 seconds, until what runs
changes; allow 8 new frame sizes a minute; and keep each size's effect textures under a
quarter of the GPU's recommended working set, at most 2 GiB. Those limits act when a frame
completes, so the compiler also ends every effect loop after 16384 iterations in one pixel or
thread ([ADR 0066](adr/0066-effect-loops-end-after-16384-iterations.md)); a loop whose count
comes from data then makes a slow frame the 500 ms rule can see, not a game that never
presents again. Effects also leave the game its
memory ([ADR 0024](adr/0024-effects-leave-the-game-its-gpu-memory.md)): a new frame size or an
effect texture is refused when the device's total allocation plus the request would pass 90% of
its recommended working set. A guard file names effects
that have not yet rendered 120 clean frames, so a session that dies starts the next one
with them off. Preset loads and recompiles ask `ps_fx_technique_runs`
(`PSFXBlocklist.{h,cpp}`), so those effects stay off, techniques with `enabled = true`
included, until the menu or a toggle key turns one on. New code renders only once the file naming it is on disk: it is written
through a renamed sibling and synced, and while writing fails the code waits and the
write is retried each second.
Disk access, compilation and Metal library builds never run under the lock the render call
takes.

### Geometry recorder

`engine/geometry/PSGeometryCapture.mm` records which meshes the game draws, as the first
stage of ray traced reflections ([ADR 0028](adr/0028-ray-traced-reflections-start-as-a-hybrid-and-begin-by-recording-draws.md)).
It is inert unless `PS_GEOMETRY_CAPTURE=1`, which the launcher sets from Game settings. With
it set, `ps_geometry_capture_install_device_hooks` runs from `ps_runtime_start`, ahead of the
game's pipeline creation, and the render encoder hook announces each encoder with its
descriptor through `ps_geometry_capture_begin_encoder`. The nextDrawable hook counts frames.
Encoders PrismShade makes itself are told apart by `PSGeometryOwnWork`, a bracket held across
its present and end-encoding hooks and around the depth resolve probe, and for good on the
effect workers. Nothing it records feeds the renderer.

### Ray traced reflections

[ADR 0029](adr/0029-ray-traced-reflections-trace-a-view-space-scene-and-distrust-it-until-the-depth-agrees.md)
builds on the recorder above in two halves that meet in a generic `PSRayFrame`.

The bridge half is `engine/geometry/PSGeometryScene.mm` and `PSGeometryCamera.cpp`. The
encoder hooks pass every scene-shaped pass's draws to the collector, which classifies the
pipeline from its vertex descriptor, reads the position and index buffers the draw binds, and
decodes the camera and per-object transform from the game's constant slots. Instanced parts are
read from the game's instance table and remembered after the camera leaves them. The renderer
asks for a frame once a present (`ps_geometry_scene_take`), and the collector hands back the
pass whose size matches the depth buffer. Everything that names Roblox lives here.

The same collector can be asked for the camera alone (`ps_geometry_scene_set_camera_wanted`,
[ADR 0055](adr/0055-a-preset-can-make-effects-follow-the-measured-camera.md)): the first mesh or
parts draw of each scene encoder is checked and published as the latest camera, with the time it
was read, and no geometry is kept. `ps_geometry_scene_latest_camera` offers it while it is fresh,
and the render coordinator (`prepare_measured_camera` in `PSRenderPass.mm`) passes the vertical
field of view, near plane and aspect, as numbers, to `ps_fx_set_measured_camera`. It asks for the
camera while the loaded preset follows it and while the overlay's Depth page is drawn
(`ps_fx_request_camera_readout`, which lapses a second after the last call), so the page can show
the camera whether or not a preset follows it. Unless the loaded preset turns it off
(`PrismShadeMeasuredFov=0`), the runtime writes that number over the float uniforms named
`SSR_FIELD_OF_VIEW` and `VERTICAL_FOV` in the bytes it uploads, after the uniform block is
copied, so the uniform store and the saved preset are untouched, and the effects declaring them
read depth as distance for that frame, the depth the true angle needs. With no camera, or no
distance to give, they keep the preset's number and depth as on Windows
([ADR 0068](adr/0068-effects-follow-the-measured-camera-with-real-distances-by-default.md)). On
Roblox the runtime requests the encoder hooks at startup for this; `PS_GEOMETRY_CAPTURE=0` keeps
them off.

The render core half is `engine/render/PSRayScene.mm` and `PSRayReflections.mm` with the kernels
in `engine/shader/PSRayTrace.metal`. `PSRayScene` caches one bottom-level structure per mesh and
builds a view-space top-level structure each frame in a ring of three slots. `PSRayReflections`
runs two compute passes after the SSR march, a validation pass that compares a camera ray through
a grid of cells with the game's depth and counts agreement per part, then the reflection pass for
the pixels the march left unresolved (and in full mode the resolved ones). `prismshade_rt_fill`
merges the result into the SSR trace before the blur and the temporal resolve, so everything
after reads one pair of targets. The completion handler feeds back which parts to set aside, when
to drop remembered parts, the light factor, the GPU time the pixel budget follows, and the circuit
breaker. A device that cannot trace rays, a failed kernel build, or three GPU errors leaves the
SSR chain untouched.

`prepare_ray_frame` in `engine/renderpass/PSRenderPass.mm` asks for the frame, replaces the assumed
field of view with the measured one while the camera is valid, and releases everything when the
mode is off.

### Recording

`engine/recording/` records gameplay for the launcher's clip editor; the plan is
`docs/RECORDING-AND-EDITOR-PLAN.md`.

- `PSClipFormat.mm`, the `prismshade_clip` library: the recording folder,
  `<name>.prismclip`, shared by the game, `prismshade-render` and the tests (ADR 0015).
  `color.mov` is the presented frame in ProRes 4444, opaque; `depth.mov` holds the frame's
  depth as 16-bit codes in the alpha of a second ProRes 4444 movie, at the depth's own size
  when that fits in the color frame, and its frame covers `color.mov`'s. `clip.json`
  describes the clip and is always replaced through a renamed sibling. `frames.bin` is a
  16-byte header and one 32-byte little-endian record per frame of both movies: host time,
  clip planes, whether depth was valid, and frames dropped before it. Readers take the
  fields they know from longer records of a later version. A clip still marked `recording`
  was interrupted and reads to its last whole record; a clip whose frame times go back
  does not open. Depth is stored as a 16-bit code of log2 of Roblox's reversed-Z depth, 20
  octaves in 65535 steps, so a depth reads back within about 0.011% whatever the clip
  planes. The Metal functions that pack a frame into both
  movies and unpack depth again (`kPSClipShaderSource`) use the same code; a stored pixel
  takes the one depth texel under its centre, and a centre on a texel edge takes the texel
  after it. `ps_clip_parse_audio` reads the state and problem the launcher writes to
  `audio.json` (ADR 0017); anything unreadable leaves the state unknown, and
  `ps_clip_parse_sound_info` reads all of it, anchors included.
- `PSClipSound.cpp`, also in `prismshade_clip`: a clip's sound back on the host clock for
  exports. It finds `audio.caf`'s samples, counting the whole frames of a file cut off
  while it was written, and places them by the anchors: between two anchors whose times
  agree with the sample rate the sound plays at the rate they measure, which follows drift
  between the sound's clock and the host's, and where they disagree the sample time
  skipped, so silence fills the gap. It reads the sound at an export's positions through a
  Kaiser-windowed sinc, so a whole-frame position reads that sample.
- `PSRecorder.mm`, in the dylib (ADR 0016): the hooking layer hands it the image about to
  be presented, before the frame capture and the overlay draw, with the depth copied at the
  composite and the clip planes effects are given. The first frame after a start sets the
  clip's sizes and opens it on a serial writer queue, off the present path; before the
  clip takes a frame, one small frame through a ProRes session of its own wakes the
  hardware encoder, so an idle encoder's slow start delays the clip instead of holding
  its buffers. Each frame is
  packed on the GPU into buffers from two pools of IOSurfaces, six in flight each; a frame
  that finds no free buffer is dropped and counted, never waited for. When the command
  buffer completes, the writer queue appends both buffers to AVAssetWriter and the frame's
  record to `frames.bin`, or drops the frame from both movies. Movie fragments every two
  seconds leave a crashed recording playable to its last fragment. An encoder error, a
  full disk or Roblox quitting ends the clip and says why. A `.current` file in the
  recordings folder and the notification `io.github.prism-shader.prismshade.recording`
  tell the launcher when a clip starts and stops. For a clip that asks for game sound, the
  writer queue reads the launcher's `audio.json` about once a second and once more as the
  clip closes, and the status carries its state to the overlay. While a recording starts
  or runs, `ps_recorder_capturing` is true and the hooking layer skips live effects: the scene
  grade, the standalone post-process and the effects after the UI. Every present is then
  held until its work is scheduled, so a present made at once never overtakes a held one.
  Logs go to `/tmp/prismshade_record.txt`.
- `ui/pages/PSRecordingControls.mm` puts Record at the end of the overlay's tab strip in
  both views, and Stop with the time so far while recording. Record starts a clip with the
  size, frame rate and game sound chosen in Settings and closes the overlay; an optional
  Record key starts and stops without it. While the overlay is closed, a small window
  shows a red dot and the time while recording, and how the recording ended for six
  seconds after. Home in both views says effects are paused. For a clip with game sound,
  Home and the Stop tooltip say how the launcher's recording of it stands, in the danger
  colour when none is being recorded; the indicator adds "No game sound" then, or "Game
  sound: starting" while macOS may be asking for permission; and a clip saved without its
  sound says so. A launcher that has not answered after five seconds counts as no sound.
  All of it is drawn after the recorder takes its frame, so none of it is recorded.
  `ui/core/PSRecordingOptions.cpp` holds the size and frame-rate choices and the text of
  the notices, the sound's included, with no ImGui.

### Neural lighting

`engine/neural/` implements the optional, default-off effect from
[ADR 0069](adr/0069-neural-lighting-is-an-optional-range-gated-metal-effect.md). CMake validates the
embedded NRT1 checkpoint and its provenance manifest, then generates an FP16 weight header. The
runtime hashes the packed weights before creating Metal pipelines. The authoritative FP32
checkpoint SHA-256 is
`3cdb2030d6c9b7f09484a8e01f79dac43e2130f743cd0ec66068c006093f407b`; the packed FP16 weights hash
to `f85e47d3a66f847d48c9f7e3d95d3fe4863d80ab8a78988de21e50a8b1230ed9`.

The prepare kernel reconstructs absolute world position, a depth-derived normal and the
surface-to-camera direction from resolved color, reversed-Z depth and the measured camera. It
estimates albedo and N dot L using the training scene's fixed light, uses AO visibility only when
the Occlusion effect produced it, and accepts assumed roughness/metallic values. These are not
Roblox material or shadow measurements. Strict mode rejects values outside the trained numeric
ranges; it does not establish semantic correctness. Metric positions depend on `depthFar`, whose
Roblox far plane is unmeasured, so a consistent scale error can pass the gate.

Inference and optional temporal stabilization run in one compute encoder. History stores the last
inference camera and positive linear view depth, reprojects through the previous view-projection,
and compares previous view-space Z. Camera cuts, resize, invalid depth, reset requests and stale GPU
completions discard history. Completed grade command-buffer GPU time adapts resolution first and
stationary cadence second; neural compute time is logged separately. The coordinator caches one
result per present token, and the composite applies the bounded
correction after GI and before SSR/rim. Missing model, pipelines, camera or depth binds a zero
correction and leaves the image unchanged.

### Frame generation

Behind one switch, off by default ([ADR 0062](adr/0062-frame-generation-is-one-switch-and-fails-open.md)).
`engine/render/PSFrameGen.{h,mm}` makes the frame halfway between two finished frames with
MetalFX frame interpolation, from both colors, the newer frame's depth and motion vectors
worked out from that depth and the two frames' cameras; it knows nothing of the game.
`engine/render/PSFrameGenPacing.h` keeps the game's pace and says how long each of a pair
stays on screen. `engine/renderpass/PSFrameGenPresent.{h,mm}` owns the generator at present
time: the switch, the camera request, why nothing was generated, the menu's status line
(`PSFrameGenStatus.h`) and the `FRAMEGEN` diagnostics. The composite copies depth for it as it
does for the recorder (`ps_render_snapshot_present_depth`) and keeps the scene's camera with
that copy. The present hooks (`engine/hooking/PSHooking.mm`) run it before the overlay and copy
the generated image and the frame into a slot of a few textures; the overlay draws its frame
again onto both (`ps_overlay_encode_again`). `engine/hooking/PSFrameGenLayer.{h,mm}` owns a
borderless child window over the game's layer, which ignores the mouse and never takes the
keyboard, and a presenter queue that waits for that window's drawables, copies a slot in and
presents the pair with `presentAfterMinimumDuration:`, so the game's present thread never waits
for a drawable. The game's own drawable still presents underneath; hiding the window shows it.
The camera comes from the geometry capture's camera-only mode, which a saved switch turns on at
load time.

### Steady effects

Behind one switch, off by default ([ADR 0064](adr/0064-steady-effects-smooths-what-depth-effects-add.md)).
`engine/render/PSSteady.{h,mm}` keeps the image before a run of techniques and, after it,
replaces what they added with that contribution smoothed in the image, weighted by distance and
by colour before the effects, and, with the scene's camera, over time through reprojection with
distance and neighbourhood checks; it knows nothing of the game or of any effect. The effects
runtime (`engine/reshade/PSFXRuntime.mm`) decides which techniques form runs, wraps them with
`ps_steady_begin` and `ps_steady_finish`, and keeps the menu's status line. The camera reaches it
through `ps_fx_render`, from the composite for effects before the UI and kept with the depth copy
for effects after it (`engine/hooking/PSHooking.mm`), which reads the camera for frame
generation and Steady effects alike.

### Shader library

`engine/shader/shade.metal` is a 17-line composition root. It includes:

- `PSShaderContract.metal`
- `PSShaderCore.metal`
- `PSLutAndBloom.metal`
- `PSLegacyGrade.metal`
- `PSScreenPrepare.metal`
- `PSAO.metal`
- `PSNeural.metal`
- `PSSSR.metal`
- `PSGI.metal`
- `PSCompositeCommon.metal`
- `PSDoF.metal`
- `PSFlare.metal`
- `PSGodRays.metal`
- `PSComposite.metal`
- `PSSharpen.metal`
- `PSDeband.metal`

CMake compiles the root and tracks every module/header as an input, links a metallib, and
embeds its binary bytes under `out/<profile>/generated/`. No Metal source compilation occurs
on the first graded frame.

The shader contract test recursively expands includes and verifies all 35 render entry
points against `PSRenderPipelineSet`. The neural module adds three compute kernels built by
`PSNeuralEffect.mm`. The contract also verifies that every named composite texture binding exists
exactly once on both the Metal signature and CPU source array.

### Hooking and scene detection

- `engine/runtime/PSRuntime.mm` is the composition root. `ps_runtime_start` is the stable,
  idempotent entry every loader calls; it never depends on how the dylib entered the process.
- `engine/loaders/` holds the in-process loader entries. `PSConstructorEntry.mm` starts the
  runtime from the dylib constructor for loaders that map the dylib at client startup.
  CMake selects the entry from `PS_LOADER`; delivery scripts live in `build/loaders/` and
  follow the contract in [build/loaders/README.md](../build/loaders/README.md).
- `engine/hooking/PSHooking.mm` discovers the concrete AGX command-buffer class at runtime
  and owns runtime swizzling, presentation interception, scene
  boundary coordination, pacing controls, and frame telemetry. A multisampled scene whose
  resolve target lacks RenderTarget usage is resolved into a swap texture the grade can
  render into; the swap is copied into Roblox's target when the scene pass ends, for the
  passes between, and again after the grade at the composite boundary.
- `engine/diagnostics/PSFrameCapture.mm` is an opt-in verification aid (`PS_FRAME_CAPTURE=1`)
  that saves a presented frame to a PNG on request; the present hooks call it before the
  overlay encodes.
- `engine/diagnostics/PSFXInputDump.mm` is an opt-in verification aid (`PS_FX_INPUT_DUMP=1`) that
  saves the color and depth the present-stage effects are about to read, on request, as the files
  the ReShade reference tools take as a scene. `PSFXInputDumpFiles.{h,cpp}` is its CPU-only file
  writer, covered by `prismshade_fx_input_dump_tests`. `encode_present_effects` calls it before
  it encodes the effects.
- `engine/hooks/scheduler/PSSchedulerSignature.cpp` is a pure decoder/matcher for the two
  validated ARM64 scheduler clamps.
- `engine/renderpass/PSProbeTexel.mm` gives the diagnostic probes each scene format's texel
  size and red channel, so their readbacks match the format.
- `engine/gameprofile/PSDepthConvention.{h,cpp}` is the pure tally of a game's depth clears. The
  render-pass hook feeds it and the heartbeat reports the verdict; nothing reads it yet
  ([ADR 0047](adr/0047-the-runtime-observes-depth-clears-and-the-app-reads-the-journal.md)).
- `engine/hooking/PSGpuWatchdog.mm` pings the GPU once a second in games other than Roblox and
  ends the game when it stays silent for 8 seconds; `engine/gameprofile/PSGpuWatchdogLogic.cpp`
  is the pure decision ([ADR 0049](adr/0049-non-roblox-games-end-themselves-when-the-gpu-stops-answering.md)).
- `engine/scenedetect/PSSceneSignature.cpp` is the pure scene-signature predicate.
- `engine/scenedetect/PSSceneDetect.mm` adapts Metal descriptors and resolved targets to that
  predicate.

Unknown scheduler signatures fail closed. Default frame pacing is hands-off: display sync,
the target FPS value, and both clamps remain untouched unless an explicit environment or UI
control requests a change.

`PSHooking.mm` remains the second main extraction target. Runtime swizzling and instruction
patch application should stay separate from pure signature decoding and telemetry when that
work continues.

### Diagnostics

`engine/diagnostics/PSDiagnostics.mm` is a serialized asynchronous sink. Rendering submits
small messages without opening a file on the render thread. Call sites own their sampling or
deduplication policy; the sink preserves order and does not suppress repeated lines.

The same sink keeps the two logs of [ADR 0059](adr/0059-diagnostics-are-two-logs-and-neither-names-a-person.md).
`ps_diag_begin_session` (called from `start_runtime`, not for Roblox's crash handler) opens
one file per Roblox session in `~/Library/Logs/PrismShade/Sessions`, the session log, and from
then on every `ps_diag_write` line goes there with the seconds since the session began and a
tag taken from the channel name, the file stem of the path the call site passes. A line that
opens or ends the session or names a failure is also appended to `global.log` beside the
Sessions folder, within a per-process budget, one open and close per line so a rotation by the
launcher is followed. The per-channel `/tmp` files are written only when
`PS_DIAG_CHANNEL_FILES=1` or the process has no session log, so the host checks and
`tools/psdev run` read what they always read. Every line passes `ps_diag_scrub`
(`engine/diagnostics/PSLogScrub.h`) before it is written, so the account name, the host names
and the home folder never reach a file. Modules that own state the journal should show register a heartbeat source
(`ps_diag_add_heartbeat_source`): `PSHooking.mm` adds the present count and the GPU's
allocated and recommended memory, and `PSFXRuntime.mm` the effect, compile, failure and frame
counts. A source runs on the diagnostics queue and reads shared state without waiting for a
lock. The journal is for evidence that has to survive a restart or a panic, so it is the
only place the diagnostics sink asks the disk to keep lines.

Diagnostics are structural evidence. A valid runtime conclusion requires an advancing
positive control such as a scene signature, grade count, resolved-depth reading, or
feature-specific pass count. An empty validation-error log alone is not evidence.

### UI

`ui/PSOverlay.mm` owns ImGui lifetime, Metal frame encoding, the overlay window, page
navigation, the Statistics page, Ctrl+scroll font scaling, and the OSD. The overlay has two
views (ADR 0013). The advanced view is a translation of ReShade's (see
[REFERENCES.md](REFERENCES.md)): the same style, font, tabs, and Home layout. The simple view,
the default, is a sidebar shell (ADR 0034): a rail instead of the tab strip, a shorter Home and
fewer pages. The Material 3 style (ADR 0060, the default style) draws both views in that shell and
replaces ReShade's colours, shapes, font, icons and controls.

```text
window        docked to the left edge at full height, 35% of the width by default
              (at least 38 font heights in the simple view), resizable from its right edge
rail          simple view: logo and name, Home | Settings | About, Record or Stop, the
              engine status chip, the Advanced view button; icons only below 30 font heights
tab strip     advanced view: window-menu button, then Home | Legacy | Settings | Statistics
              | Log | About, then Record and the button that switches views
simple Home   title -> previous, next, preset picker, Reload -> status -> search, Add effect
              -> a card with the preset's effects, each with a switch and folded settings,
              or one line saying why the list is empty (no scene seen yet, no effect files,
              all failed, or an empty preset with how many effects are loaded or still
              loading) -> a card of switches: Effects on, Effects over UI, Performance mode
simple Settings the Look card (accent swatches, tone, window opacity), then Settings
walkthrough   first run of the simple view (ADR 0051): dimmed window with one part lit, and a
              card beside the window in the game's view; replayed from Settings
advanced Home preset row -> search, Active to top, Collapse all -> effect list ->
              splitter -> variable editor -> Reload, Effects enabled
OSD           clock, FPS, frame time, preset name; each off, always, or only while
              the overlay is open
```

Dear ImGui 1.91.5 has no docking branch, so the window draws ReShade's dock-node tab strip
itself.

- `ui/core/PSOverlayShell.cpp` holds the simple view's building blocks: the rail's logo, rows
  and status chip, the page header, cards, pill switches and the Look card, drawn with the
  ImGui draw list over the ImGui style and the theme palette. `PSShellStyleScope` recolours
  the window, frames and popups for the simple view only, from the tone preference under the
  Default and Dark styles, and from the style's own window colour otherwise. The engine
  status mapping and the tone rules need no renderer and are covered by
  `prismshade_ui_layout`. `PSOverlay.mm` composes them: the rail, the page under its header,
  and the advanced view's tab strip when the view is advanced.
- `ui/core/PSMaterialColor.cpp` is Material 3's colour maths with no ImGui: HCT, tonal palettes
  and the scheme made from a seed. `ui/core/PSMaterialTheme.cpp` turns a scheme into ImGui
  colours, shapes and spacing in dp (a sixteenth of the font height), keeps the roles and the
  extra fonts (Medium, headline, icons) for the widgets, and is applied by `ps_theme_apply`
  when the style is `PS_STYLE_MATERIAL`; the accent is its seed.
  `ui/widgets/PSMaterialWidgets.cpp` has the Material controls. They take the arguments of the
  ImGui widget they stand for, pass straight to it when the style is not Material, and
  otherwise let ImGui lay out and edit the widget with no frame of its own and paint the
  Material one over it. `PSOverlayShell.cpp` branches on the style for the rail, status chip,
  header, cards, switch rows and Look card.
- `ui/core/PSWalkthrough.cpp` is the first-run walkthrough's logic and needs no ImGui: the
  ten steps and their text, the once-only rule, the strips that dim the window around the lit
  box, and where the card goes (beside the window, else beside the lit box, else the middle of
  the display). It is covered by `prismshade_ui_units`. `ui/core/PSOverlayWalkthrough.cpp`
  draws it: pages and the rail mark the widgets a step may light, and input-blocking windows
  hold the dimmed part. `PSOverlay.mm` opens it on the first visible frame when
  `interface.ini` did not exist (`walkthrough_seen` in `PSOverlayPrefs`) and the product's
  `walkthrough-seen` mark in the PrismShade support folder was missing, forces the Home page
  while it runs, and draws it after the overlay window. Its input handling, the mouse and the
  keys, is covered by `prismshade_ui_layout`; the mark by `prismshade_ui_units`.
- `ui/pages/PSSimplePage.mm` is the simple Home. It reads and edits the runtime through
  `PSFXRuntime.h` as the advanced Home does, and draws an effect's settings through
  `ps_home_page_draw_effect_settings`, so both views use the same widgets. Which techniques it
  lists is decided by `ui/pages/PSSimpleEffectList.cpp`, which needs no ImGui and is covered
  by `prismshade_ui_units`: the techniques on when the preset loaded and any turned on since,
  in render order, never hidden or self-enabling ones; a preset change starts over. Each
  row shows its technique's measured GPU time at its end, unless the label reaches it, and
  the status line gives the listed total; the texts come from `ps_simple_cost_text` and
  `ps_simple_total_cost_text` there. Without GPU times (Intel and AMD, ADR 0026) none are
  shown.

- `ui/pages/` holds one module per page. `PSHomePage.mm` is the advanced view's Home,
  ReShade's Home for the ReShade FX runtime: the preset row for ReShade presets, the
  technique list in render order, and the variable editor, translated from
  `draw_gui_home`, `draw_technique_editor` and `draw_variable_editor`. It reads and edits
  the runtime only through `PSFXRuntime.h`; uniform widgets draw inside `ps_fx_edit_uniforms`, so they must
  not call back into the runtime. `PSPresetsPage.mm` owns the named-config manager for the
  built-in engine, shown under Settings, and `PSSettingsPage.cpp`, `PSLogPage.cpp`, and
  `PSAboutPage.cpp` own their pages. The Log page reads the `/tmp/prismshade_*.txt`
  diagnostic files. The "Performance Mode" checkbox beside Reload hides the variable editor
  while it is on, as ReShade does, because the values are compiled in.
- The technique list is the render order, as in ReShade: dragging a row, "Move to top",
  "Move to bottom" and "Active to top" reorder rendering and are saved to the preset's
  `TechniqueSorting`. Effects that failed to compile are listed first in red with their
  errors as a tooltip. A technique's right-click menu sets its toggle key as ReShade does:
  click the field and press the key, or Backspace to remove it; it is saved to the preset
  as a Windows virtual-key code, so Windows presets' keys work unchanged.
- The variable editor shows every effect with an enabled technique, as ReShade shows every
  rendering effect, with ReShade's widgets for each `ui_type`. Colours are edited without
  the 0 to 1 limit so HDR values survive; everything else follows ReShade, including Ctrl
  to step or type past `ui_min` and `ui_max`. A step stops at what the value's type holds
  (`ui/widgets/PSStepValue.h`), so an unsigned value stepped below zero stops at zero
  rather than wrapping. Clicking a row focuses that effect's section.
  One deliberate difference: a `ui_type = "drag"` uniform with both `ui_min` and `ui_max`,
  as qUINT marks its values, draws as ReShade's slider with step buttons, because the devs
  found ReShade's bare drag box reads as a missing slider. Settings' "Show drag values as
  sliders" (on by default) turns it off, giving ReShade's drag box.
- The preset keys and the OSD preset name follow the ReShade preset. The built-in effect
  panels in `ui/panels/` are on the Legacy page (`PSLegacyPage.mm`), labelled as the
  effects of earlier PrismShade versions: the named-config bar, the effect list, and each
  enabled effect's panel, laid out as the old Home was. Its "Legacy effects enabled"
  switch is the built-in engine's; ReShade effects are unaffected by it.
- `ui/core/PSOverlayTheme.cpp` applies ReShade's styles (Dark, Light, Default, Custom
  Simple, Custom Advanced, Solarized Dark and Light), its global alpha and frame rounding
  settings, and scales sizes with the font as ReShade's do with its 13 px default. On top
  of any style it applies PrismShade's quick style controls: an accent colour that
  recolours every colour ReShade's Custom Simple style derives from its active item
  colour (keeping each one's opacity), the window background's opacity, a spacing scale
  from 0.5x to 2x of ReShade's, and borders on the window and frames. All are neutral by
  default, so the advanced view looks like ReShade until they are changed. The simple view's
  tone (`shell_tone`) is a separate choice that only the shell reads.
- `ui/core/PSOverlayThemeFiles.cpp` saves and applies themes. A theme is stored as
  ReShade stores its style: ReShade.ini's `[STYLE]` keys (`StyleIndex`, the custom colours
  by ImGui colour name, `Alpha`, `FrameRounding` and the other roundings, `ColFPSText`),
  read with `PSFXIni` under ReShade's own INI rules, plus a `[PRISMSHADE_STYLE]` section
  for the quick style controls and the background image. A ReShade.ini copied from
  Windows is therefore a theme as it is; as in ReShade, colours are read only for the
  custom styles, and the colour names of older ReShade builds (`TabActive`,
  `TabUnfocused`, `TabUnfocusedActive`, `NavHighlight`) are understood. The picker lists
  built-in themes (ReShade, the default look, and six Custom Simple palettes), ReShade.ini
  from the ReShade folder when it has a `[STYLE]` section, and every such `.ini` in the
  `themes` folder inside the base folder. "Save theme as..." writes the current look
  there. Fonts are not part of a theme.
- `ui/core/PSOverlayFonts.mm` lists the fonts: Jua (the default, a larger Jua for titles; the
  launcher pulls `Jua.ttf` into the shared `fonts` folder, `src-tauri/src/overlay_fonts.rs`, and
  Roboto Regular is merged behind it for the glyphs it lacks; its glyphs are baked at 88 percent
  of the layout size, which `ps_fonts_build` restores as the font's size after the atlas builds),
  Roboto (compiled in, with Roboto
  Medium for labels, and what the overlay draws in until Jua is there), San Francisco (read from
  the system), Pixel Operator and Pixel Operator Mono, compiled in from `third_party/` by
  `cmake/EmbedFile.cmake`, ProggyClean, and any `.ttf`, `.otf`, or `.ttc` file in a game's own
  `fonts` folder or the shared one beside the base folder. The text fonts have the Material Icons glyphs merged in (`third_party/materialicons/`),
  so buttons show folder, save, add, reset, reload, search and confirm icons; the shell draws
  its own icons from a separate icon font at 24 dp. `ui/core/PSOverlayIcons.h` names the
  icons and lists the code points baked into the atlas. Every font
  renders at any whole number of device pixels. Pixel fonts never go below their native
  size, and their glyph coverage is thresholded after rasterisation. They keep hard pixel
  edges between whole multiples, as if their pixel grid were scaled by nearest neighbour.
  The atlas holds the main font and a separate OSD font. It is rebuilt only when the drawn
  size of either, the font, or the display density changes, so size sliders apply live.
- `ui/core/PSFontCheck.cpp` stands between font files and ImGui's rasterizer,
  stb_truetype, which trusts every offset in a font. Every font read from a file,
  San Francisco included, must pass it first: the table directory, the character map
  stb_truetype picks, the metrics, every TrueType glyph and compound glyph nesting are
  checked against the file, stb_truetype's own setup has to succeed, and the font has to
  map a character from U+0020 to U+007E (with none, ImGui reads a glyph before the start
  of its empty glyph list). A font that
  fails is refused, `/tmp/prismshade_ui.txt` says why, and the overlay falls back to
  ProggyClean. CFF outlines cannot be checked ahead of their charstring interpreter, so
  `third_party/imgui/PATCHES.md` bounds it inside stb_truetype. Of the 1,144 fonts on a
  devs' Mac (macOS 27), 1,136 pass. The rest are fonts stb_truetype cannot read correctly:
  four with only a symbol character map, one without a `head` table, one with CFF2
  outlines, one whose character map search header reaches past its segments, and one
  whose last character map segment points past the end of the file.
  `prismshade_font_check_tests` covers each refusal and patch; `prismshade_font_fuzz`
  feeds corrupted fonts through the check, stb_truetype and an ImGui atlas under ASan.
- `ui/core/PSOverlayBackground.mm` draws an optional image from the `backgrounds` folder
  inside the base folder behind the overlay window's contents, with an opacity and a fit
  (fill, fit, stretch, tile, center). Settings picks it beside the other styling controls;
  it is a PrismShade addition with no ReShade counterpart and is off by default. The file
  is decoded with stb_image on a utility queue, scaled down past 4096 pixels, and uploaded
  once; the overlay only draws the finished texture, so choosing an image never stalls a
  frame. A file that fails to load shows why under the picker and in
  `/tmp/prismshade_ui.txt`.
- `ui/core/PSAttribution.cpp` draws the muted "Created and maintained by the people at
  discord.gg/prismshade." line under the overlay page in both layouts and reserves its height, so
  it never covers a control. The launcher and the games app show it too (see Attribution line in
  docs/OPERATIONS.md).
- `ui/core/PSFinder.mm` knows the base, presets, LUT, and log folders and opens them in
  Finder on the main thread. Settings has buttons for each, the preset row has ReShade's
  folder button, the window menu lists them, and the Log page reveals the current log.
- `ui/core/PSOverlayPrefs.mm` persists interface-only preferences (font and size, style
  and custom colours keyed by ImGui colour name, alpha, rounding, dock side, tab or tree
  grouping, drag boxes as sliders, simple or advanced view, quick style controls, theme
  name, background image,
  window width, variable editor height, key bindings, OSD items, position,
  size, and colour, and the recording size, frame rate and game sound) to `interface.ini` beside the configs directory. Config loads never
  touch them. A revision counter tells the overlay when to rebuild style, fonts, and
  bindings.
- `ui/PSInput.mm` owns ReShade's shortcut keys (overlay, effect toggle, effect reload,
  previous and next preset, FPS, frame time) and PrismShade's Record key, matched on the
  main thread against atomics the render thread publishes, through `ui/core/PSShortcuts`:
  a key given to two shortcuts drives the first in that order, which Settings points out,
  and no shortcut fires while an overlay text field is taking what is typed, as in
  ReShade. Presses other than the overlay
  key are counted and acted on at the next present: as in ReShade, the effect toggle key
  turns the ReShade effects on or off (the Legacy page keeps its own switch), the reload
  key reloads them, and the FPS and frame time keys switch their OSD item between off and
  always. The Record key, unbound until set in Settings, starts or stops a recording. A
  key-binding field in Settings switches it into capture mode, where the next key press is
  recorded instead of reaching ImGui, the game, or a binding. Cmd reports as Ctrl, so both
  ReShade's Ctrl conventions and Mac shortcuts work; ImGui's macOS Cmd/Ctrl swap is off.
  The clipboard is read on the main thread when a paste shortcut is pressed.
- `ui/widgets/PSReShadeWidgets.cpp` translates ReShade's widgets: search box, popup,
  toggle, and confirm buttons, tri-state checkbox, slider and combo with step buttons,
  path list, and centred category headers. A confirm button's Yes and No are sized from
  `ItemSpacing`, the gap `SameLine` leaves between them, so the popup that holds them
  settles at every font and spacing scale (`prismshade_ui_layout_tests` runs it through
  ImGui with no renderer). `ui/widgets/PSParamWidgets.cpp` binds them to indexed
  parameters and adds ReShade's right-click "Reset to default" menu.

With the window hidden, no OSD item set to always show and no recording notice to show,
`ps_overlay_encode` returns before any ImGui work.

Every surfaced feature has an independent module under `ui/panels/`:

- auto exposure
- color grading
- deband
- depth of field
- lens flare
- global illumination
- god rays
- LUT library
- ambient occlusion
- rim light
- sharpening/clarity
- screen-space reflections

The panel registry is static and explicit. Panel controls read and write only through
`ps_engine_get_param`, `ps_engine_set_param`, and the validated slot indices. Live renderer
readouts use the small C++-safe `PSRenderState.h` facade.

`PSInput.mm` queues AppKit events on the main thread and drains them on the render thread.
`PSInputCapture.cpp` publishes mouse/keyboard capture snapshots atomically, so AppKit does
not read ImGui state cross-thread. `PSHeldInput.cpp` tracks the keys and mouse buttons
queued down and not up; hiding the overlay and the game going to the background queue
their releases, since the real ones then go elsewhere.

### PrismShade Games app

`games/` is a second Tauri 2 app (ADR 0037) for games other than Roblox. Its Rust crate
(`games/src-tauri/`) depends on the launcher crate as a library and reuses `game_inspect.rs`,
`game_launch.rs`, `runtime.rs`, `macho.rs`, `launch_log.rs` and `controls.rs`, so the two apps
cannot disagree about how a game is inspected or how the runtime is staged. Its own modules are
`bundle.rs` (Info.plist), `icons.rs` (icns to cached PNG through `sips`), `library.rs` (the
saved list), `discovery.rs` (the scan) and `running.rs` (which games are open). The React
interface (`games/src/`) is a sidebar plus a Library home or a game page, with the tint of
tiles and banners taken from each icon's dominant colour. A game starts through
`build/loaders/game/loader.sh`, and the page asks before any re-sign.

ADR 0038 adds `settings.rs` (the `Settings.json` preferences), `installer.rs` (where the bundle
runs from, the version check and the atomic copy into Applications) and the commands
`get_settings`, `save_settings`, `app_info`, `open_place`, `install_status`, `install_app` and
`open_installed`. The interface adds a Settings page, a six-step onboarding and an installer
that replaces the library when the app runs from a disk image. Preferences reach the styles
through `data-accent`, `data-tiles`, `data-dots` and `data-motion` on the root element.

The watchdog (`watchdog.rs`, [ADR 0048](adr/0048-the-games-app-quits-a-game-that-is-stuck-on-the-gpu.md))
runs on its own thread while the app is open: it reads the frame count in each live journal,
samples a silent game's stacks and quits one that is stuck waiting on the GPU.

The `game_session` command reads the newest runtime journal of a game (`game_session.rs`) and the
game page shows it as a Last session card ([ADR 0047](adr/0047-the-runtime-observes-depth-clears-and-the-app-reads-the-journal.md)).

ADR 0039 rebuilds the interface on Motion, Paper Shaders, Radix and Geist. `App.tsx` mounts the
shader `Backdrop`, an `AppearanceProvider` (accent, animation and backdrop settings), a Motion
`MotionConfig` that follows the Animations setting, and page transitions. Each game banner uses
an `Aurora` shader in the icon's colour. Onboarding and the installer share `WizardShell`.

### Launcher

`launcher/` is the PrismShade app: a Tauri 2 shell in Rust (`launcher/src-tauri/`) around a
React and TypeScript interface (`launcher/src/`). ADR 0004 records the choice. It knows
nothing about rendering and reaches Roblox only through the loader contract in
`build/loaders/`, which it bundles and runs through `select.sh` exactly as `tools/psdev`
does. Only one launcher runs: it holds an advisory lock on
`~/Library/Application Support/PrismShade/launcher.lock` (`src-tauri/src/instance_lock.rs`)
from startup, and a second copy finds it taken and closes before it moves any file, since
the staged runtime, the shaders folder and the backups a rollback or an import moves are
guarded only by locks inside a process. The system drops the lock when its launcher ends,
however it ends. Play runs:

```text
Play
   -> find Roblox (/Applications, then ~/Applications); stop if Roblox is already open
   -> stop if RobloxPlayer has no architecture the runtime is built for (src-tauri/src/macho.rs)
   -> copy the bundled runtime to ~/Library/Application Support/PrismShade/Runtime
   -> loader status; loader prepare only when status fails, then status again
   -> move a ReShade.ini on the old default search paths to the Shaders folder (ADR 0006)
   -> apply the Roblox pages' choices for this session (ADR 0005, ADR 0008)
   -> loader launch <runtime> [join link], in its own process group
   -> with "Show on Discord" on, follow this Roblox's player log for Discord presence
      until it exits (src-tauri/src/discord_presence.rs, ADR 0007)
   -> with any game look chosen, follow the same log and ask the runtime for each game's
      preset through look-request beside ReShade.ini (src-tauri/src/game_looks.rs, ADR 0065)
   -> wait 30 s for this PID's load banner in /tmp/prismshade_scene.txt
   -> wait 15 s for the layer-hook control after that banner
   -> hide the window and the Dock icon (unless Settings turns that off); the menu bar
      item stays
   -> if this Roblox quits cleanly within 30 s and Roblox's installer started (it is running,
      or it wrote ~/Library/Logs/Roblox/RobloxPlayerInstaller_*.log since the launch), the
      session is "updatingRoblox": wait for the installer to end, close the Roblox it opens,
      and run Play again once, with the same join link (ADR 0057,
      src-tauri/src/update_handoff.rs)
```

- Success means the runtime's own positive controls, the ones `tools/psdev run` checks.
  The launcher never reports a launch it did not observe.
- Every failure is a typed `Failure` (`src-tauri/src/session.rs`) carrying what was
  observed: the loader's output, the exit status, the tail of Roblox's output. The
  interface turns each into a title, the exact steps that fix it, and the matching actions
  (`src/failures.ts`), never a generic "injection failed".
- The loader's status and prepare output and everything Roblox writes go to the global log,
  `~/Library/Logs/PrismShade/global.log` (`src-tauri/src/global_log.rs`, ADR 0059), a line at
  a time as `<UTC time>Z <source> <text>`. Roblox's output goes through a private temporary
  file and a relay thread (`OutputRelay`) that scrubs it, and every line goes through
  `src-tauri/src/log_scrub.rs`. The launcher confirms the runtime loaded from the session log
  of the pid it started.
- Only the Play page's buttons start Roblox; opening the launcher never does. Roblox opened
  any other way stays vanilla, unless persistent mode is on (ADR 0058): then RobloxPlayer
  carries a weak load command for the staged runtime and loads it on every launch.
- Persistent mode (ADR 0058) is the one way Roblox opened any other way loads PrismShade. Settings'
  "Keep PrismShade in Roblox" calls `set_persistent_mode` (`src-tauri/src/persistence.rs`), which stages
  the runtime and runs the loader's `persist` or `unpersist` as one session with Roblox closed, and
  keeps a marker file, `~/Library/Application Support/PrismShade/persistent-mode`, while the devs want
  it. Every overview reads `persistent-status`: a marker with no load command in RobloxPlayer means an
  update removed it, and Home says so and offers Set up again. A Play sets it up again on the way when
  the marker exists, and the launcher stages the runtime when it opens with the marker present, since a
  normal launch loads whatever is at the staged path. The launcher never edits Roblox itself (ADR 0004):
  the loader does, through `build/loaders/dyld-insert/loadcmd.pl`.
- Every Play launches Roblox the same way, so it opens its home page. Join last game,
  Rejoin last server and a Jump back in game then hand that Roblox the deep link Roblox's
  own Play buttons use, `roblox://experiences/start?placeId=<place>` with
  `&gameInstanceId=<server>` for a server (`src-tauri/src/join.rs`). The link goes through
  Launch Services with `open -a <Roblox.app>`, as a browser's link does, after the hook
  control and once macOS lists that process as a launched app; sent earlier, it would
  start a second Roblox without the runtime (`roblox::open_link`). RobloxPlayer ignores a
  deep link among its arguments. A server ID must be a UUID, and the launch log names
  only the place. A game joins its start place, since a teleport can end a visit in a
  place that can't be joined directly; a server joins the place it was in.
- The staged runtime is replaced through a temporary file and a rename, so a Roblox still
  running an older copy keeps its mapped file. The copy's path does not depend on where the
  app was opened from.
- `tools/psdev launcher stage` verifies the runtime with the strict profile, builds the
  `universal` preset, and writes that build with a `manifest.json` identity, read from its
  `PSBuildInfo.h`, to `out/launcher/runtime/`, with `prismshade-render` from the same build
  beside it, refusing either binary that lacks an arm64 or x86_64 slice, both
  signed ad hoc. The bundle takes the runtime and the renderer from there and the loaders
  from `build/loaders/`; only the runtime is copied out for Roblox. It refuses a runtime whose minimum macOS is newer than the launcher's
  `minimumSystemVersion`; both are 14.0.
- The runtime, `prismshade-render` and the launcher ship universal, arm64 and x86_64
  ([ADR 0022](adr/0022-the-runtime-ships-for-apple-silicon-and-intel.md)); host checks build
  for the host's architecture. The launcher reads the Mach-O headers of
  `RobloxPlayer` and of the bundled runtime, thin or universal, and refuses Play with
  `ArchitectureMismatch` before anything is prepared when they share no architecture, so a
  Roblox is never re-signed for a runtime it cannot load.
  `tools/psdev launcher release` signs, notarizes and staples the app and its disk image
  (docs/OPERATIONS.md); `launcher build` stays ad hoc. arm64 and arm64e count
  as one family, and a file whose header cannot be read never blocks Play. Home shows the
  same failure, with Play disabled, as soon as the overview sees the mismatch.
- `src/devPreview.ts` mocks the backend so every state renders in a browser. It exists only
  on the development server.
- A first-run tour (`src/components/Tour.tsx`, rules in `src/tour.ts`) walks a new person
  through the sidebar sections and Play, one highlighted step at a time. Escape leaves it. It
  records that it started and that it finished in `localStorage`, so a first run that quit
  partway is offered again. A launcher that already has saved settings but no tour record came
  from an earlier version and is not shown it unasked. Help replays it. The tour never starts
  Roblox.
- Game sound for recordings (ADR 0017): from start to quit,
  `src-tauri/src/recording_audio.rs` watches the recordings folder,
  `~/Movies/PrismShade/Recordings` or `PS_RECORD_DIR` as the game reads it, woken by the
  recorder's notification and reading the `.current` marker again every second. For a clip
  whose `clip.json` asks for audio and whose process is running and older than the clip's
  folder, it waits until that process has opened its sound, then taps it
  (`src-tauri/src/audio_tap.rs`): a private stereo mixdown of the one process,
  read through a private aggregate device holding the tap alone, with the tap functions
  looked up at run time since they exist from macOS 14.2. Buffers arrive on a dispatch queue
  and go to the clip's `audio.caf` (`src-tauri/src/caf.rs`, 32-bit float, the data size set
  when the tap stops), with anchors from sample frames to host time. `audio.json` gives the
  state, any problem, the format and the anchors, replaced through a renamed sibling when
  the state changes and every two seconds while recording. The tap stops when the marker no
  longer names the clip, when Roblox exits, or as the launcher quits. A launcher started
  while a clip it had tapped is still recording leaves that clip's `audio.caf` as it is
  and taps no more of it: `audio.json` keeps the anchors and turns `complete`, saying the
  sound stops at the restart, or `failed` when there were no anchors yet. `caf.rs` never
  opens a file that exists. Its log lines go to the launch log, and `Info.plist` holds the
  permission text macOS shows the first time.
- Clips (`src/pages/ClipsPage.tsx`, `src-tauri/src/clips.rs`) lists the `.prismclip`
  folders in that recordings folder, newest first, from each one's `clip.json`: its length
  from the first and last host times in `frames.bin`, its size, how it ended, and its
  sound, from `audio.json`. Sound that `failed` counts as partial, with its problem, when
  `audio.caf` holds whole float frames as the renderer reads them (`caf::playable_frames`)
  and an anchor falls before their end; the export panel offers it then. A clip counts as
  recording only while the `.current` marker names it and its process runs. The game it
  was recorded in is the latest session in Roblox's player logs that covers its start
  (`roblox_history::sessions`: from a join to the disconnect, or, when a log ends inside
  one, to five minutes after the log was last written). It is kept in the clip as
  `game.json`, since Roblox deletes old logs, and named through Roblox's web API as the
  game history is. Posters come from `prismshade-render poster`, one process at a time,
  and are cached in `~/Library/Caches/PrismShade/Posters` under the clip's name with the
  color movie's modification time and size, removed once their clip leaves the list. The
  watcher sends `clips-changed` when the marker changes, and the page lists again then and
  on focus. Move to Trash asks first, is refused while the clip records, and goes through
  `NSFileManager`, so the Finder's Put Back returns the clip. Show in Finder selects the
  clip's folder.
- The Presets page's Previews view (`src/components/LookBrowser.tsx`, ADR 0061) draws the
  recording as recorded and every preset on one moment of one of the devs' recordings. It
  opens the recording through its own `PreviewOwner`, which closes the preview when the view
  goes, and asks for pictures through `RenderLane` (`src/lookRenderLane.ts`): one request at
  a time, each a look set and its frame asked for until the renderer says the look is
  `ready`, since the renderer keeps one look and two callers would swap pictures. The large
  view goes ahead of tiles still waiting, a request nobody wants any more ends without a
  renderer call, and a look still preparing after 45 s is given up on. `runBatch`
  (`src/lookPreviews.ts`) draws the tiles through the lane and stops the rest when three
  looks in a row give up or when the recording itself cannot be drawn. Finished tiles are
  kept for the session in `PreviewCache`, keyed by recording, moment, size and the preset's
  path and modified time (`Preset.modified`, read in `src-tauri/src/presets.rs`). No preview
  is drawn while Roblox is open. The split divider is `SplitCompare`
  (`src/components/SplitCompare.tsx`), shared with the clip editor.
- The clip editor (`src/components/ClipEditor.tsx`, `src-tauri/src/render_helper.rs`)
  opens from a clip's poster. `RenderHelper` keeps one `prismshade-render serve` running
  while a clip is open, asks it for one frame at a time, and starts it again with the clip
  if it stopped; each opening has a session number, and a close names the one it closes.
  The running renderer's session and process ID are kept outside the lock a request holds
  while it waits, so a close stops a renderer that never answers, and the waiting request
  then fails. The Clips page opens and closes it on the devs' clicks, through
  `src/previewOwner.ts`, which also holds the look's waiting save (`src/pendingSave.ts`):
  leaving the editor by Back or by another page saves a waiting look before the preview
  closes, and an opening that finishes after a newer one, or after the page has gone, is
  closed by its own session. Playback follows the recorded clock and shows the newest
  frame the renderer has sent, with one request in flight. A look chosen from the presets
  goes to the renderer, and `RenderHelper` sets it again when the renderer starts over.
  Recording, Look and Split ask for frames as recorded, through the look, or both; a frame
  whose look is still preparing is asked for again. The kept part
  (`src/components/ClipTimeline.tsx`) is the editor's state, as first and last recorded
  frame, which is what `export --first --last` takes. The Adjust panel
  (`src/components/LookPanel.tsx`) draws the renderer's settings list and sends each
  change in order, a newer change to the same setting replacing one still waiting, so a
  drag sends its latest value. Its list is asked for through `src/lookListing.ts`, which
  drops an answer that returns after the look changed, since the numbers in it belong to
  the old look. The clip's look, changes included, is saved as `look.ini`
  in the clip folder (`CLIP_LOOK`); `RenderHelper` then treats it as the look, so a
  renderer that starts over takes the changes too, and the clip reports it when opened.
  Save as preset asks `presets::new_preset_path` for a free name in the presets folder
  before the renderer writes it. The Export panel (`src/components/ExportPanel.tsx`) saves
  the look into the clip, then `ClipExports` (`src-tauri/src/clip_export.rs`) runs
  `prismshade-render export` with the preview's clip and look, the kept frames and the
  choices made, reads its `progress`, warning and `exported` lines, and sends each step to
  the window as a `clip-export` event. The renderer warns of an effect the preset turns on
  that did not build, with its first error line, and, separately, of one that is not
  installed (`preset_missing_effects`; an effect that failed to compile is installed). It
  holds one export at a time. After the output closes, the export waits for the renderer
  to exit without reaping it (`waitid` with `WNOWAIT`), so its process ID stays its own
  and Cancel still reaches it; the ID is then dropped, the renderer reaped and the end
  published under one lock, so Cancel's SIGTERM never reaches another process.
  `clip_export_status` gives a newly opened panel the running export or how the last
  ended. The panel takes an update only from a newer export or a later step of the same
  one (`laterExportUpdate` in `src/clips.ts`), since the answer to the start can arrive
  after the steps the export has already sent.

The sidebar groups the pages. Play: Home, Presets and Clips. Home greets the account that played
last, then shows the last game played over its art with Open Roblox, Join last game and
Rejoin last server, or, while Roblox is open, Open Roblox (which brings it to the front),
Restart and Quit Roblox. The launch steps replace the card's status line during a Play.
Below it, Jump back in lists the next most recent games, and Your loadout the preset and
Roblox choices every Play applies; while something needs fixing, its steps take their
place. Roblox: Cursor,
Font, Game settings, and Mods. Launcher: Appearance and Settings. Settings holds General
and Effects, where qUINT is got from its author in one click (`src/components/EffectCatalog.tsx`),
effect packs are imported from a GitHub link or from the Mac and imported packs are listed and
removed (`src/components/EffectImport.tsx`). Home and Presets show a card offering qUINT when
the preset needs effects it brings (`src/components/MissingEffectsCard.tsx`, fed by
`src/useEffectCatalog.ts`); on Home it stands where the recent games are until the pack is in,
so Home still fits at 1060x700. Help holds
Questions, Diagnostics, and About.

- Presets lists the preset files next to the runtime's active preset, as the overlay's
  preset list does, and switches presets by rewriting only the `PresetPath` line of
  `~/Library/Application Support/PrismShade/reshade/ReShade.ini`
  (`src-tauri/src/presets.rs`). The runtime holds that file in memory and writes it back
  while Roblox runs, so switching is refused while Roblox is open; the overlay switches
  presets then. Each preset also lists the effect files it turns on that no
  `EffectSearchPaths` folder holds, searched as the runtime's `find_effect_files` searches;
  Diagnostics repeats them for the active preset. Add preset copies a chosen `.ini` or
  `.txt` into that folder under its own name, refusing files without a `Techniques` line
  and names a different file already has; it works while Roblox is open, since the overlay
  rereads the folder.
- `src-tauri/src/shaders.rs` moves a `ReShade.ini` still on the runtime's old default search
  paths to the Shaders folder at launcher start and before each Play, while Roblox is
  closed, keeping the old folder listed after it while it holds any file (ADR 0006).
  `src-tauri/src/reshade_ini.rs` holds the line-level INI edits it shares with the preset
  switch. Settings opens the Shaders folder.
- `src-tauri/src/overlay_fonts.rs` pulls the overlay's typeface when the launcher starts: `Jua.ttf`
  and `Jua-OFL.txt` from `google/fonts`, pinned to one commit, downloaded with `curl` into
  `Application Support/PrismShade/fonts` and checked against a SHA-256 with `shasum` before they are
  moved into place. A file already there is never replaced, a failure is one line in the global log,
  and the overlay draws in Roboto until the font arrives. `cargo test overlay_fonts -- --ignored`
  also downloads the real files.
- `src-tauri/src/effect_packs.rs` imports effect packs into the Shaders folder (ADR 0012):
  a GitHub repo, folder or `.fx` file, downloaded with `curl` and unpacked with `unzip` in
  `PrismShade/Importing`, or `.fx` and `.fxh` files, a `.zip` or a folder from the Mac. Each
  import is one folder with a `.prismshade-import.json` naming its source; importing the
  same source again replaces it, and only folders with that file are listed or removed.
  An archive is unpacked only if it lists at most 50,000 files and its data, unpacked once
  through `unzip -p` and counted without writing anything, comes to at most 1 GB; the sizes
  an archive declares are not trusted.
  The old copy waits in the import's `previous` folder until the new one takes its place,
  and goes back to the Shaders folder whenever an import ends without that, failed or cut
  off by a quit, before `Importing` is cleared; one that cannot go back keeps `Importing`.
  Imports from a link are also recorded in `PrismShade/Imported packs.json`, and `repair`
  pulls again any recorded pack whose folder or `.fx` files are gone (ADR 0063), when the
  launcher starts with Roblox closed and at Play; a pack removed in Settings leaves the record.
- `src-tauri/src/effect_catalog.rs` is the one-click path for packs whose authors publish on
  GitHub (ADR 0052): qUINT, pinned to one commit with the SHA-256 of every file. It installs
  through `effect_packs::import_link_checked`, which lets it refuse a download whose file set
  or hashes differ before anything is installed, reports each pack as `missing`, `partial`,
  `changed` or `ready` by looking for its files by name anywhere in the Shaders folder, and keeps
  an edited copy in `Backups/Shaders` before a repair puts the release back.
- Diagnostics reads the macOS version, chip, memory and model, the runtime's most recent
  load banner, the end of the launch log, and the newest Roblox session in the effects log
  (`src-tauri/src/effects_log.rs`: from its `START ... process=RobloxPlayer` line to the
  next `START`, the frame, the techniques on screen, effects whose newest compile or build
  failed, and GPU faults). The `START` line is found by walking back from the end of the
  log in 64 KB chunks, at most 64 MB; a session longer than 1 MB is summed up from its
  `START` line and its newest 1 MB, with `wholeSession` false. It reads the newest three
  session journals the runtime keeps (`src-tauri/src/session_journal.rs`, ADR 0023): when
  each began, whether it wrote its end line, its last heartbeat and last lines, and the load
  banner and GPU line when `/tmp` no longer has them. Everything it reads passes
  `log_scrub.rs`, so its report holds no account name, host name or home folder, and Save logs
  for the devs (`src-tauri/src/diagnostic_bundle.rs`) zips two files, `session.log` (the newest
  recent session that did not end cleanly, else the newest) and `global.log` (its end, a
  snapshot of this Mac and the report), with the newest two Roblox logs and recent crash and
  panic reports as attachments, into a file chosen in the Save panel. Login tickets, tokens
  and cookies become `REDACTED`.
- The Roblox pages save choices under `~/Library/Application Support/PrismShade/Roblox`
  (`src-tauri/src/roblox_settings.rs`): one of the cursor packs in
  `src-tauri/resources/cursors/`, a TrueType or OpenType font that replaces Builder Sans
  and Source Sans Pro, allowlisted client flags (graphics quality level, texture quality,
  MSAA, full resolution on scaled displays, gray sky, simpler unions, frozen lighting),
  values for Roblox's own menu settings (frame-rate cap, mouse sensitivity, volume,
  performance stats, reduced motion), and imported mod folders laid out like Roblox's
  `content` folder. Nothing reaches Roblox until Play. Each change reads, edits and saves
  `settings.json` under a lock on `.settings.lock`, so changes saved at the same moment,
  even by a second launcher, all stay. A new font is written into `Font` beside the one in
  use and named in `settings.json` before fonts it no longer names are removed. The Game
  settings page saves its changes one at a time through `src/latestChanges.ts`: each
  builds on the last one asked for, and the saved settings are read back only once no save
  waits.
- `src-tauri/src/roblox_overlay.rs` applies those choices after the loader's status check
  and before launch, and puts Roblox back when Roblox exits (ADR 0005). It copies each
  chosen file into the session's `staged` folder and takes its fingerprint from that copy,
  before the password prompt that making `ClientSettings` writable can need, so a font or
  mod chosen while the prompt is open waits for the next Play. It writes a record and
  backups first, then copies the staged files into `Contents/Resources/content`, removes
  them, and merges the flags into `Contents/MacOS/ClientSettings/ClientAppSettings.json`,
  keeping Roblox's own keys. A failure part-way puts back what already changed and reports `RobloxModsFailed`.
  Restoring skips any file whose contents no longer match what PrismShade wrote, so a
  Roblox update is never overwritten with an older file. Writes and restores refuse a path
  that leaves the content folder or passes through a symbolic link, which Roblox's content
  folder never has, and each write opens a new hidden file. The launcher also restores at
  start and when the overview refreshes while no Play is active and Roblox is closed.
  The session folder, with its backups of Roblox's originals, is only removed once every
  change is put back or known to be replaced. A record that can't be read or understood,
  or a changed file that can't be read, keeps it, and Play reports `RobloxRestoreFailed`
  instead of applying anything. Its Start fresh action, meant for after reinstalling
  Roblox, renames the folder to `Session set aside <seconds>` beside it; nothing is deleted.
- The menu settings go into the newest `~/Library/Roblox/GlobalBasicSettings_<version>.xml`
  (ADR 0008, `src-tauri/src/roblox_user_settings.rs`), one element at a time inside its
  `UserGameSettings` item. The record keeps each value's original, and restoring puts back
  only values that still hold what PrismShade wrote, so a change made in Roblox's menu during
  the session is kept. The gamepad and first and third person sensitivities Roblox copies
  from the mouse sensitivity go back with it. Nothing is written before Roblox has saved that
  file once.
- Game history (`src-tauri/src/roblox_history.rs`): the joins Roblox confirmed in its
  player logs in `~/Library/Logs/Roblox`, with each join's place, server and UTC time, and
  the account ID of the newest one. Roblox deletes older logs, so the newest visit to each
  game, up to 50, is kept in `~/Library/Application Support/PrismShade/Game history.json`
  and merged with every read; a file that can't be read starts over from the logs. Visits
  whose log names no game, after a teleport, are merged into their game once Roblox's web
  API names it: four places are looked up at once with the history file free, a place
  whose lookup failed waits five minutes for the next try, and what was found is merged
  into the file as it is then. The 12 newest are looked up on Roblox's public web APIs in
  three batched requests (name, start place, player count, icon, art), with the account's
  display name and avatar picture; only IDs from the logs are sent. The window's content
  policy allows pictures from `*.rbxcdn.com`, where those pictures are. The interface
  keeps the last answer in local storage to draw at start, and reads the history again
  when a Play settles, on Refresh, and on focus at most once a minute.
- Discord presence (ADR 0007): `src-tauri/src/roblox_activity.rs` follows joins and leaves
  in Roblox's player log, `src-tauri/src/roblox_games.rs` looks up the experience's name and
  icon on Roblox's public web APIs, and `src-tauri/src/discord_ipc.rs` sets and clears the
  activity on Discord's local socket. It is hidden until `APPLICATION_ID` in
  `src-tauri/src/discord_presence.rs` names the devs' Discord application.
- Game looks (ADR 0065): `src-tauri/src/game_looks.rs` keeps a preset per game, follows joins
  and leaves through `roblox_activity`, and writes `look-request` beside `ReShade.ini`; its
  `LookSwitcher` holds the rules (what to ask for, what comes back, a pick in game is never
  undone). The Presets page's Game looks view (`src/components/GameLooksSection.tsx`) chooses
  them. The runtime reads the request in `poll_look_request` and parses it with
  `engine/reshade/PSFXLookRequest`, which takes only a preset load.
- Roblox's installer leaves `ClientSettings` owned by root. The first Play with game
  settings asks macOS for an administrator password once, through `osascript`, to give
  that folder to the current account. Cancelling stops the Play with Roblox unchanged.
- Appearance and Settings are launcher-only and live in the webview's local storage
  (`src/settings.ts`, applied by `src/look.ts`; when the storage refuses a write, both
  pages say the choices reset at the next start): theme, accent, font, size, background,
  pointer, and logo. Picked files (a background picture, a logo, a font, a pointer
  picture) are copied to `~/Library/Application Support/PrismShade/Launcher` and handed to
  the interface as data URLs (`src-tauri/src/launcher_assets.rs`), each written as a
  `.<kind>.partial` file and renamed into place before a file of the same kind under
  another extension is removed, so a failed copy keeps the previous one. Fonts load
  through `FontFace` bytes because the window's content policy allows no data-URL fonts; a
  font that finishes loading after a newer choice is dropped, as a pointer is. None of
  this reaches the overlay, which keeps its own themes.
- The Video background plays a picked video file (`src-tauri/src/background_video.rs`):
  MP4, MOV, M4V or WebM up to 1 GB, copied in as `Launcher/video.<ext>` through a
  `.video.partial` file, so a failed copy keeps the previous video. The window plays it
  from Tauri's asset protocol, whose scope starts empty and is given this one file when it
  is picked or read (`media-src` in the content policy allows only that protocol). The
  video loops behind a tint, without the picture background's blur, which would cost the
  GPU every frame. It plays muted unless Sound is on, and pauses while Roblox runs (as the
  waves and the 3D logo stop), while the window is hidden, and under Reduce motion.
- The Video background can play a YouTube video instead
  ([ADR 0020](adr/0020-youtube-backgrounds-play-in-a-native-view.md),
  `src-tauri/src/youtube_background.rs`). A pasted link (watch, youtu.be, embed, shorts,
  live, with `t=` or `start=`) is checked with YouTube's oEmbed endpoint first, which sends
  only the video's ID. The player is a second `WKWebView` under the launcher's page,
  loaded from a string with an https base URL, because YouTube refuses the embed inside the
  page's `tauri://localhost`. `src/components/YoutubeBackground.tsx` draws nothing and only
  tells that view what to show; the page stays clear over it and draws the tint.
- Appearance shares a look as a `.prismshade-look` file (`src-tauri/src/launcher_looks.rs`):
  the Appearance choices and the background, logo and pointer pictures they use, as data
  URLs. Fonts and video files stay out, since most font licenses don't allow passing the
  file on and videos are large; a look with a video file goes out with the Glass
  background. Opening a
  look stores its pictures through the same type and size checks as picking a file, and the
  interface checks every choice as it checks its stored settings.
- The window is transparent over a native material (`src-tauri/src/material.rs`):
  `NSGlassEffectView` (Liquid Glass) where AppKit has it, from macOS 26, and the frosted
  sidebar `NSVisualEffectView` before that. Page content sits on its own translucent layer
  so text never depends on what shows through, and AppKit makes both materials opaque when
  Reduce transparency is on. The Waves and Solid backgrounds paint over the material. The
  waves draw at up to 30 frames a second and stop, holding where they are, while the
  window is hidden, while Roblox runs, and under Reduce motion, so they never share the
  GPU with the game.
- Home's last-played card shows the logo in 3D until a game has been played (`src/components/LogoStage.tsx`), modelled in Blender by
  `launcher/branding/logo-3d.py` and exported to `src/assets/3d/logo.glb` without animation:
  the blue base, the glass tile with its rim, and the core. `src/components/logoMotion.ts`
  turns and slides the whole logo as one piece, so its layers never pass through each other.
  Every movement follows a critically damped spring or a slow wave, so a change of state
  blends into what is already moving. The logo slides and half-turns into place when Home
  opens (not under Reduce motion), sways and floats slowly while idle, leans towards Open
  Roblox while the pointer is on it and it can start a Play, turns steadily while a Play or check runs and
  slows to rest on a whole turn when it ends, shakes its head when a failure appears, and
  turns once when clicked. A state already showing when Home opens starts no shake. The
  pointer tilts the logo, the environment turns slowly so reflections sweep across it, and
  the core glows in the accent with a slow breath. The accent reaches the materials and
  the backdrop's shader as `new Color(hex)` (`src/components/logoAccent.ts`), which colour
  management already converts from sRGB to linear. Movement is motion blurred
  (`src/components/motionBlur.ts`): each frame is drawn at up to 8 moments across a shutter
  open for half the frame, into a 4x multisampled half-float target, and the average is tone
  mapped once; how many moments follows how far the logo's outline moved, so a still or
  slowly swaying logo is drawn once. Without half-float targets the logo is drawn once,
  unblurred. The rim and core are drawn with the transparent pass, after the glass, because
  three.js glass refracts every opaque object, even those in front of it. The stage draws at
  up to 60 frames a second and holds its last frame while the window is hidden, while Roblox
  runs once the logo has come to rest, and under Reduce motion. A custom logo replaces the
  model with a card that moves the same way, and without WebGL the logo shows
  flat. Everything else is flat except Home's buttons, which stand on a darker edge and sink
  onto it when pressed: each page has one Phosphor icon (`src/pageIcons.ts`) that the
  sidebar, its header and its loadout chip share, and the Cursor and Font previews sit on a
  Poly Haven photograph that REFERENCES lists.

## Build and verification

The dependency graph is CMake-owned. Profiles are `development`, `release`, `probe`, and
`strict`. The strict profile applies the full first-party warning policy with `-Werror`;
vendored Dear ImGui implementation warnings are isolated at the third-party boundary.

```bash
./tools/psdev verify
PS_PROFILE=strict ./tools/psdev verify
```

Verification builds the real dylib, runs host contracts, checks the expanded shader layout,
entry-point and binding manifests, validates repository links/source coverage/file hygiene,
compiles Metal independently, and validates shell syntax. CI runs the strict build and tests.
Client preparation and loading are never part of an ordinary build or test. `build/dev-run.sh` adds
the explicit real-client gate with PID-scoped load, hook, stability, render-target, grading,
and Metal-validation controls. CMake embeds the project version, Git revision/dirty state,
and selected profile into the dylib; the load banner and overlay footer expose the
same identity, while the runner records the artifact SHA-256 in `/tmp/prismshade_run.txt`.

## Invariants

- No fog parameters, shader path, or control.
- Parameter layout is append-only and configs use stable names.
- Volatile runtime slots are not persisted or reset by config loads.
- The generic engine API contains no named features.
- The scene grade remains immediately before Roblox's UI/FX composite.
- Reversed-Z and MSAA resolve behavior remain unchanged.
- Expensive temporal effects advance once per present and cache repeated scene grades.
- Neural lighting is opt-in, uses the checkpoint's absolute world/6 and fixed-light feature contract,
  and fails open without a valid camera, depth, model or pipelines.
- Sharpening and deband preserve their terminal handoff order; the scene is copied once per
  render before the grade, so a scene graded again never grades a grade.
- A normal Roblox launch remains vanilla unless persistent mode is on (ADR 0058, off by default).
- Runtime verification requires positive controls.
- ReShade FX techniques run after the deband write on every grade, always on a scene graded
  from its render and never on a graded one, unless the devs
  apply them after the UI (ADR 0003, opt-in); they never run at both stages.
- A broken effect fails alone; the render call never waits on compilation or disk.
