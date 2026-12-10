# PrismShade codebase audit and revamp plan

Audit date: 2026-08-20

Status: production-foundation revamp implemented and live-validated; residual concentration
is explicitly tracked as follow-up structural debt

Implementation checkpoint: 2026-08-20

Implemented through the current repository state:

- Git baseline and generated-artifact exclusions.
- Dependency-correct CMake build, real compilation database, isolated `out/` artifacts,
  presets, and `tools/psdev` workflow.
- Initial parameter, scene-signature, config-value, input-capture, and color-math tests.
- Strict finite config parsing and atomic parameter transactions.
- Cross-thread ImGui capture snapshots and synchronized LUT selection/device publication.
- Atomic LUT imports, correct LUT accounting, monotonic load timing, and device-scoped tables.
- Asynchronous serialized diagnostics and a seven-symbol exported engine surface.
- Extracted scene-signature, color-math, pipeline-builder, and render-target modules.
- Split parameter defaults, environment ingestion, and synchronized storage/API units.
- Embedded precompiled metallib loading in place of first-frame source compilation.
- Canonical README, operations guide, ADRs, dependency provenance, CI, and archived plans.
- Strict `.cube` parsing and interpolation fixtures, including malformed, truncated,
  non-finite, extra-sample, 1D, 3D, and domain-remapped inputs.
- PNG LUT layout fixtures: strip and square-atlas detection, size bounds, the texel each
  grid entry reads, and an identity strip in ReShade's LUT.fx layout.
- A `tsan` profile building every target with Thread Sanitizer; the host tests and the
  ReShade FX runtime check run under it without reports.
- An `asan` profile building every target with Address and Undefined Behavior Sanitizers;
  the host tests, the 459-effect corpus compile in both modes, and the ReShade FX runtime
  check run under it without reports.
- Frozen 476-slot/1,904-byte parameter ABI, named-row coverage, finite defaults, and a
  byte-level default snapshot hash.
- ARM64 scheduler signature and target-decoding fixtures for valid, patched, corrupt, and
  ambiguous instruction sequences.
- Shader contract verification for the CPU/MSL parameter layout, all 35 entry points, the
  pipeline registry, and every named composite texture binding.
- Shader decomposition into 15 focused source modules with a 15-line composition root.
- Explicit pipeline-set, fullscreen-pass, target-allocation, and device-reset infrastructure.
- Feature-owned AO, GI, DoF, autofocus, auto-exposure, and color-resolution lifecycles.
- One independent UI panel per surfaced feature plus a shared parameter-widget library.
- A strict build profile that compiles first-party code with warning escalation and `-Werror`;
  CI uses that profile.
- Repository-wide source-map, Markdown-link, archive-banner, script-mode, output-hygiene, and
  end-of-file verification, registered as a host test and run by every verification profile.
- A strict-by-default development runner with profile-correct artifacts, exact PID controls,
  hook and executable verification, an eight-second stability window, complete diagnostic
  cleanup, fatal code-sign/Metal validation gates, live render/grade positive controls, and
  embedded/visible version, revision, profile, path, and artifact-hash identity.

The baseline findings below are retained as the evidence and rationale for the work. The
following resolution matrix is the authoritative current status.

| Area | State after revamp | Remaining acceptance work |
| --- | --- | --- |
| Repository/build | Complete | Confirm clean/no-op timing on any future generator change |
| Host contracts | Complete for ABI, defaults, config values and files, LUT cube/grid/PNG layout, color math, scene signatures, input capture, scheduler signatures, shader manifest, and composite bindings | None for config files: `prismshade_config` saves, loads, inspects, renames and rejects real files in a build-tree home, including under a comma decimal locale |
| Shared-state defects | Complete | `PS_PROFILE=tsan` runs the host tests and the ReShade FX runtime check without reports; the host tests have no concurrent LUT or input-capture stress yet |
| Shader modularity | Complete | `prismshade_effect_check` renders every built-in effect, bloom and the composite offscreen and fails on non-finite output; the flare, god ray, SSR and finishing bindings are mirrored from `PSRenderPass.mm` until those effects are extracted |
| UI feature modularity | Complete | Extract the Home/config host sections only if independent ownership is needed |
| Render infrastructure | Complete | None for shared pipeline/target/fullscreen/device ownership |
| Render effects | Partial | Extract SSR, flare, god rays, sharpening/clarity, and deband state from `PSRenderPass.mm` |
| Parameter contract | Enforced, not generated | A schema generator remains optional; current build/tests fail on layout, registry, default, or CPU/MSL drift |
| Hooking | Signature decoder complete; runtime hook host still concentrated | Split scheduler patch application, presentation hooks, frame histogram, and scene-boundary interception |
| Operations/docs | Complete for local build/test/sign/launch and repository consistency | Repeat the live matrix after future client or render-topology changes |

Current concentration measurements:

| File | Current lines | Baseline lines | Change |
| --- | ---: | ---: | ---: |
| `ui/PSOverlay.mm` | 1,725 | 5,498 | -69% |
| `engine/shader/shade.metal` | 15 | 4,399 | -99.7% composition root |
| `engine/renderpass/PSRenderPass.mm` | 2,722 | 3,959 | -31% |
| `engine/hooking/PSHooking.mm` | 1,768 | 1,848 | -4% |
| `engine/lut/PSLut.mm` | 1,026 | 1,410 | -27% |
| Exported dylib symbols | 7 | 1,132 | -99.4% |

Static revamp verification is green with:

```bash
./tools/psdev verify
PS_PROFILE=strict ./tools/psdev verify
```

The 2026-08-20 strict live-client run passed all three tests and repository verification,
loaded the exact launched player PID, installed the CAMetalLayer hook, held the expected
RobloxPlayer executable through the stability window, observed fmt=80/90/92/115 targets,
advanced scene grading beyond `GRADE #1200`, and reported zero Metal validation errors.

Scope: all first-party source, shaders, build and launch tooling, repository layout,
configuration and LUT services, diagnostics, documentation, dependency integration,
testing, and developer workflow. Vendored Dear ImGui internals were treated as an
upstream boundary; its integration, provenance, build flags, and exported symbols were
audited, but upstream implementation code was not reviewed line by line.

## Baseline verdict and revamp outcome

At baseline, PrismShade contained substantial, carefully measured rendering work, but its
development architecture had not scaled with its feature count. It was a collection of large
translation units coordinated through file-scope state rather than a modular engine with
explicit ownership and dependency boundaries.

The revamp replaced the unsound handwritten build, established automated contracts, fixed the
confirmed shared-state defects, isolated generated output, split shaders and feature panels,
introduced reusable render infrastructure and effect lifecycles, reduced the exported API to
seven intentional symbols, and added repository and real-client gates. The remaining large
coordinator and hook host are now documented concentration debt behind tested facades rather
than unbounded cross-feature dumping grounds.

The revamp proceeded in this order:

1. Establish source control, a clean repository boundary, and a correct dependency-aware
   build.
2. Add characterization tests and freeze the parameter ABI and observable pass topology.
3. Fix the confirmed concurrency and input-validation defects.
4. Introduce explicit engine, render, effect, UI, service, and diagnostics contexts.
5. Extract one feature at a time behind stable facades, preserving output and diagnostics.
6. Split the shader and UI by feature only after the build and contracts can prove parity.
7. Retire the compatibility facades and duplicated documentation after the migration is
   complete.

This is a refactor, not a feature rewrite. The current visual algorithms and the project's
measured invariants remain authoritative.

## Non-negotiable behavior to preserve

- `PSParams` remains append-only, with the C and MSL layouts identical.
- Configurations remain keyed by stable names rather than numeric slots.
- Every parameter remains represented in the registry, and volatile runtime slots are not
  persisted or reset by config loads.
- The public engine capability surface remains generic. UI features bind through indexed
  parameters rather than direct `g_ps_params` access.
- No fog feature is introduced.
- Scene grading remains immediately before Roblox's UI/FX composite.
- MSAA scene color grades the single-sample resolve, and reversed-Z depth resolves with Max.
- The UI remains above Roblox's own composite and does not re-match scene detection.
- Expensive temporal effects advance once per present and reuse outputs across repeated
  grades of the same present.
- A normal Roblox launch remains vanilla; only the explicit launch script injects.
- Headless verification continues to require a positive control, not only an absence of
  errors.

## Audit baseline

The measured repository baseline is:

| Measure | Current value |
| --- | ---: |
| Handwritten first-party source | 21,937 lines |
| First-party Objective-C++ implementation units | 11 |
| Project documentation | 9,435 lines |
| Generated shader header | 4,402 lines |
| `PSParams` fields | 476 floats / 1,904 bytes |
| Saved configuration fields | 437 |
| Shader entry points | 35 |
| Render pipeline construction calls | 39 |
| Diagnostic write call sites | 78 |
| Environment-variable reads | 81 |
| Automated tests, fixtures, or benchmarks | 0 |
| Exported PrismShade-prefixed dylib symbols | 83 |
| Total exported dylib symbols, including ImGui | 1,132 |

Largest handwritten files:

| File | Lines | Main concern |
| --- | ---: | --- |
| `ui/PSOverlay.mm` | 5,498 | Entire UI shell, config UI, metrics, all feature panels, presets, and preview widgets |
| `engine/shader/shade.metal` | 4,399 | Shared math, all effects, 35 entry points, and a 17-texture composite |
| `engine/renderpass/PSRenderPass.mm` | 3,959 | Pipeline creation, all GPU resources, all effect encoders, meters, readbacks, diagnostics, and orchestration |
| `engine/hooking/PSHooking.mm` | 1,848 | Swizzling, scene interception, present interception, frame pacing patches, probes, and telemetry |
| `engine/lut/PSLut.mm` | 1,410 | Library IO, two parsers, interpolation, async loading, GPU upload, cache, previews, and hot reload |
| `engine/params/PSParams.mm` | 1,124 | Defaults, registry verification, environment parsing, engine API, and diagnostics |
| `engine/config/PSConfig.mm` | 949 | Storage, parsing, migration, inspection, startup selection, and file operations |

Two functions illustrate the concentration directly:

- `ps_render_scene_grade` spans approximately 1,265 lines
  (`engine/renderpass/PSRenderPass.mm:2579-3843`).
- `prismshade_fragment` spans approximately 766 lines
  (`engine/shader/shade.metal:3095-3860`).

`PSRenderPass.mm` declares 171 file-scope state items before its first function. This state
includes pipeline objects, textures, dimensions, history flags, frame tokens, readback
rings, meters, counters, locks, and derived measurements for unrelated effects.

The strict syntax audit completed successfully, and the Metal compiler accepted
`shade.metal`. Enabling `-Wall -Wextra -Wpedantic -Wconversion -Wshadow` emitted 76
warnings across the first-party translation units. Several are repeated header warnings,
but the result still exposes signedness conversions, unused callback arguments, use of C
extensions in Objective-C++, and precision conversions that the normal build does not
surface.

## What is already strong

The revamp should retain these design strengths:

- The project documents critical render-order, scene-format, depth, and verification
  invariants unusually well.
- Scene detection is a small, isolated module instead of being embedded in the hook body.
- Parameter snapshots are copied under a short lock before render encoding.
- The parameter table has both a compile-time row-count assertion and a runtime coverage
  check for duplicates and omissions.
- Named config keys provide forward and backward tolerance across appended parameters.
- Config save uses a sibling temporary file and rename rather than overwriting the live
  config in place.
- LUT async loads carry generation counters, preventing an older completed job from
  replacing a newer selection.
- Several expensive effects have explicit zero-work gates and once-per-present caching.
- Diagnostics are designed around measurable positive controls rather than screenshots.
- Dear ImGui is vendored with its license and a visible version (`1.91.5`).

These are foundations to formalize, not behavior to discard.

## Prioritized findings

The findings and line references in this section describe the pre-revamp baseline. They are
retained as the causal record for the implemented changes; the resolution matrix and live
control above describe current behavior.

Severity meanings:

- P0: blocks a safe refactor or can produce a build whose contents do not match its source.
- P1: concrete correctness, concurrency, isolation, or major maintainability risk.
- P2: material developer-experience, operability, performance, or governance weakness.
- P3: cleanup that should follow the architectural work.

### P0-1: There is no source-control boundary

The project directory is not a Git repository and has no `.gitignore`. Generated objects,
the dylib, metallib, clangd cache, compile database, editor state, and `.DS_Store` all live
inside the source tree.

Impact:

- The next agent cannot create reviewable checkpoints or reliably distinguish authored
  source from generated state.
- A large mechanical move has no safe rollback or history-aware rename tracking.
- Binary and cache artifacts can be mistaken for source inputs or accidentally archived.
- There is no stable revision identifier to place in diagnostics or compare against a
  performance baseline.

Required solution:

- Initialize Git before the first refactor commit, unless an existing upstream repository
  is discovered and restored instead.
- Add `.gitignore` for `.DS_Store`, `.cache/`, `build/`, `out/`, generated shader payloads,
  compile databases or their symlink target, `*.o`, `*.air`, `*.metallib`, and `*.dylib`.
- Commit only source, build definitions, tests, tools, and intentional documentation.
- Keep Claude-specific local files untracked. The current instruction that `CLAUDE.md` is
  canonical conflicts with the repository rule that Claude-related files must not be
  committed; resolve this by making `AGENTS.md` and normal project documentation canonical.

Acceptance gate:

- `git status --short` is empty after a clean checkout and build artifacts remain ignored.
- A tagged baseline commit can reproduce the pre-refactor dylib and verification readings.

### P0-2: The incremental build is dependency-incorrect

`build/build.sh:13-18` regenerates `shade_source.h`, but the compile decision at
`build/build.sh:81-82` compares only each `.mm` source timestamp with its object. Header
dependencies are ignored. A shader-only change can therefore rebuild the offline metallib
while leaving `PSRenderPass.o` unchanged, so the dylib still contains the old embedded
shader source. Any ordinary header-only change can similarly produce a mixed-generation
binary. The documentation explicitly acknowledges the need to manually delete
`build/obj` after a header edit (`AGENTS.md:345-348`).

This is the highest-confidence release-correctness defect in the repository.

Required solution:

- Replace timestamp-only loops with CMake plus Ninja, or at minimum emit and include Clang
  depfiles using `-MMD -MP -MF`.
- Model `shade.metal -> metallib -> embedded payload -> render target` as an explicit build
  graph.
- Never write generated headers into the source directory.
- Make object paths preserve source-relative directories rather than using only basenames.
- Make a no-op build perform no compilation or relinking.

Acceptance gate:

- Touching any included header rebuilds every dependent translation unit and no others.
- Changing only `shade.metal` changes the embedded payload and final dylib.
- A no-op second build is clean.
- A clean build and incremental build produce equivalent runtime behavior.

### P0-3: There is no automated regression safety net

No test, fixture, golden, benchmark, CI definition, formatter, or static-analysis policy is
present. The only validation path is an injected run against a live Roblox client. That path
is valuable but too slow, stateful, and external to guard thousands of lines of structural
movement.

Required solution:

- Add host-side unit tests before moving behavior.
- Add ABI, config, LUT, scene-detection, scheduler-signature, shader-compile, and pipeline
  manifest tests described later in this plan.
- Record a controlled pre-refactor diagnostic baseline for every currently wired feature.
- Require tests and a clean build at each extraction commit.

Acceptance gate:

- The first extraction begins only after tests cover the contract being moved.
- Every phase has a local test command that does not launch or modify Roblox.

### P1-1: Feature boundaries are absent in the render engine

`PSRenderPass.mm` is simultaneously a pipeline library, resource allocator, render graph,
effect collection, adaptation system, telemetry module, and public query service. Each
feature's state is distributed through one global namespace. `ps_render_scene_grade` then
manually coordinates all allocation, caching, pass encoding, fallback textures, terminal
handoffs, probes, and diagnostic logging.

Impact:

- A change to one effect creates merge conflicts with every other effect.
- State lifetime and device ownership cannot be reasoned about locally.
- A resource or pipeline failure in one effect can disable unrelated rendering.
- Unit testing an individual effect requires constructing the entire global engine.
- It is difficult to prove that repeated grades advance exactly once per present.

Required solution:

- Introduce one explicit `PSRenderContext` owned by the engine instance.
- Give each effect a state object containing only its pipelines, resources, temporal state,
  and counters.
- Keep a small, explicit coordinator that calls feature modules in the existing fixed order.
- Use plain functions and structs rather than a dynamic plugin framework. This project has
  a known static feature set, so virtual interfaces and runtime registration would add
  abstraction without value.
- Move common fullscreen encoding, texture allocation, pipeline lookup, readback rings, and
  frame context into focused render infrastructure modules.

Acceptance gate:

- Each effect can be compiled and host-tested independently from the coordinator.
- Enabling or disabling one effect touches only its state and declared outputs.
- Base grading remains available when an optional effect pipeline fails.

### P1-2: Shader code and CPU bindings have no enforceable module contract

The shader contains every effect in one 4,399-line file. The composite takes 17 positional
textures at `shade.metal:3095-3113`; the CPU recreates the same ordering with a raw array at
`PSRenderPass.mm:3654-3662`. General helpers bind positional texture lists without a typed
manifest (`PSRenderPass.mm:1492-1624`). Pipeline function names are repeated as string
literals during a 39-pipeline build (`PSRenderPass.mm:626-681`).

Impact:

- Adding or reordering a texture can silently bind the wrong resource.
- CPU and MSL contracts are checked only when Metal validation happens to catch a mismatch.
- Shader ownership follows a single-file bottleneck even when effects are independent.

Required solution:

- Split shaders into `shared`, `composite`, and per-effect `.metal` units or generated
  includes.
- Define buffer and texture indices in one generated binding manifest usable by CPU and MSL.
- Add pipeline reflection tests that assert function names, buffer sizes, texture indices,
  attachment counts, and formats.
- Keep the composite as a deliberately central stage, but extract effect application into
  named functions with small typed input/output structures.

Acceptance gate:

- A binding change fails a build-time test until both sides agree.
- Each shader unit compiles independently and the linked metallib contains the expected 35
  entry points.

### P1-3: The UI is one feature-wide compilation and ownership bottleneck

`PSOverlay.mm` owns overlay initialization, fonts, styling, metrics, config management, all
feature state, every feature panel, presets, custom diagrams, LUT preview textures, tab
registration, present tracking, and Metal encoding.

The file is reasonably sectioned internally, but sections are not module boundaries. A
feature is not independently testable or assignable, and every panel edit recompiles the
entire UI implementation.

Required solution:

- Keep `PSOverlayHost.mm` responsible only for ImGui lifetime, frame begin/end, Metal
  encoding, and tab orchestration.
- Move generic parameter widgets and layout helpers into `ui/widgets/`.
- Move each feature panel and its presets into `ui/panels/<feature>/`.
- Move config browser, performance panel, and LUT preview upload into separate service-backed
  panels.
- Register panels through a small compile-time table. Preserve user-driven wiring; do not
  auto-generate controls merely because parameters exist.

Acceptance gate:

- A panel can be removed from the build without changing overlay infrastructure.
- Panel registration has a uniqueness test for labels and ImGui IDs.
- Existing `PS_OVERLAY_TAB` diagnostics still prove each selected panel draws.

### P1-4: The input bridge performs undefined cross-thread ImGui access

`ui/PSInput.mm:239-267` reads `ImGui::GetCurrentContext()` and `ImGui::GetIO()` on the main
thread while the render thread owns and mutates the ImGui context. The comment treats the
result as a one-frame-stale read, but an unsynchronized C++ read/write is a data race and
therefore undefined behavior.

Required solution:

- The render thread publishes `WantCaptureMouse`, `WantCaptureKeyboard`, and any navigation
  override into atomics after each ImGui frame.
- The main-thread event monitor reads only that immutable atomic snapshot.
- Keep the existing locked event queue for input delivery; never access ImGui itself from
  the main-thread callback.

Acceptance gate:

- Thread Sanitizer on a host overlay harness reports no access to ImGui state from the main
  thread.
- Input capture remains correct through overlay visibility toggles, text fields, drags, and
  Left/Right navigation.

### P1-5: GPU state is process-global rather than device- or engine-owned

Textures, pipeline states, queues, dimensions, histories, and meters are globals. Resource
cache checks normally compare size and format but not the `MTLDevice`; examples include
`ps_resolve_swap_for` and `ps_depth_resolve_for` at `PSRenderPass.mm:775-826`. LUT device
state is also a global written on the render thread and read on the loader queue
(`PSLut.mm:865` and `PSLut.mm:1141`).

Impact:

- A device replacement or second Metal device can reuse resources created by another
  device.
- Shutdown, reset, resize, and error recovery are implicit.
- Tests cannot construct two isolated engine instances.

Required solution:

- Make device identity part of every cache key through `PSRenderContext`.
- Centralize resource reset when the device, scene format, or engine generation changes.
- Give the LUT service an explicit serial ownership model and publish immutable texture
  snapshots to rendering.
- Add a defined shutdown path even if process exit remains the common case.

Acceptance gate:

- A simulated device-generation change releases and rebuilds every device-owned resource.
- No mutable Objective-C object crosses queues without a lock, serial executor, or immutable
  retained snapshot.

### P1-6: Pipeline construction is synchronous, eager, and all-or-nothing

The build produces `shade.metallib` for validation, but runtime code ignores it and compiles
an embedded 186 KB source string synchronously with `newLibraryWithSource` under the resource
lock (`PSRenderPass.mm:590-622`). It then constructs every optional feature pipeline on the
first grade. `all_built` requires the complete pipeline set (`PSRenderPass.mm:671-688`), so
one optional pipeline failure prevents the core grade from publishing.

Required solution:

- Load a build-produced embedded metallib payload rather than compiling source in the first
  render frame.
- Build the core composite and terminal pipelines as one required set.
- Build optional feature pipeline sets independently and expose per-feature failure state.
- Create pipelines at initialization or asynchronously before first use where Metal permits.
- Never hold the general resource lock during compilation or blocking GPU waits.

Acceptance gate:

- First-grade CPU time has a defined budget and contains no shader-source compilation.
- Deliberately failing an optional pipeline disables that effect and leaves the base grade
  active with a precise diagnostic.

### P1-7: The parameter contract has four manually synchronized representations

The same model is represented by:

1. The C layout in `PSParams.h`.
2. The MSL layout at `shade.metal:9-130`.
3. Names and volatility in `PSParamTable.h`.
4. Defaults in the 582-line `ps_params_defaults` function.

The UI adds further manual group ranges and reset lists. For example, SSR reset requires
three separate ranges (`PSOverlay.mm:2287-2298`), god rays use an explicit slot array
(`PSOverlay.mm:4770-4790`), and LUT reset hard-codes defaults rather than calling the default
registry (`PSOverlay.mm:3933-3949`). This is an inevitable consequence of append-only
feature extensions no longer being contiguous.

Required solution:

- Create an append-only declarative parameter schema containing stable name, field name,
  default, saved/volatile flag, group, type, allowed range, and UI-independent semantics.
- Generate the C layout, MSL mirror, indices, table, defaults, and validation metadata.
- Preserve every existing field offset and config key. Commit a golden offset manifest and
  fail generation if an existing row moves or changes meaning.
- Use group metadata for resets; do not assume contiguous slots.

Acceptance gate:

- Generated C and MSL sizes are both exactly 1,904 bytes at the current baseline.
- All 476 current offsets and 437 saved names match the frozen manifest.
- Appending one test parameter updates every generated representation and cannot reorder an
  existing field.

### P1-8: Parameter writes lack centralized validation and batching

`ps_engine_set_param` checks only the slot index (`PSParams.mm:1105-1114`). It accepts
non-finite values, writes volatile slots, and applies no per-parameter bounds. UI presets and
config loads perform many independent writes. Shaders and allocation paths defensively clamp
some values, but not through a single contract.

Required solution:

- Make schema metadata the authoritative validator for finite values, enums, integer-like
  floats, and ranges.
- Reject writes to volatile slots through the public channel; provide an internal runtime
  state update path for engine-owned measurements.
- Add batch or transaction APIs so presets and config loads publish one coherent snapshot.
- Return an explicit status for invalid index, invalid value, read-only slot, or accepted
  clamp.

Acceptance gate:

- No public API can place NaN or infinity in the frame snapshot.
- Preset and config changes become visible as one generation rather than hundreds of
  separately locked writes.

### P1-9: Config parsing and application are not fully validated or transactional

`config_parse_float` accepts a valid numeric prefix with trailing garbage and checks the
`double` for finiteness before narrowing it to `float` (`PSConfig.mm:85-95`). A finite value
such as `1e300` can therefore become float infinity. Config load resets defaults, then writes
each parameter independently (`PSConfig.mm:547-600`). Duplicate keys increment `applied`
more than once, making the missing count inaccurate. Text-key LUT changes cannot report
failure through the current void setter contract.

Save also reads one slot at a time instead of writing one snapshot
(`PSConfig.mm:384-395`), and every save of a given config shares the same `.tmp` path
(`PSConfig.mm:358-415`).

Required solution:

- Parse into a `PSConfigDocument` first, requiring full-token consumption and a finite
  representable float.
- Detect duplicate keys and define an explicit policy; rejection is preferable for a
  hand-edited config.
- Validate all known values through parameter metadata.
- Build a complete candidate snapshot, then publish it under one lock only after all parsing
  succeeds.
- Coordinate text resources separately and report partial external-resource failures without
  claiming a fully successful load.
- Save one captured snapshot to a unique same-directory temporary, flush it, and atomically
  rename it.

Acceptance gate:

- Round-trip, unknown, missing, volatile, duplicate, malformed, overflow, truncated, and
  concurrent-save fixtures all have deterministic results.
- A failed load leaves the live parameter generation unchanged.

### P1-10: LUT service concurrency and state reporting contain confirmed defects

High-confidence issues include:

- `ps_lut_selected` returns a pointer into mutable shared state without locking or copying
  (`PSLut.mm:1010-1015`) while the loader queue updates that state.
- `g_lut_device` is shared across render and loader queues without synchronization.
- `lut_clear` releases the texture but does not clear `g_slot_bytes[slot]` or recompute
  `g_lut_bytes` (`PSLut.mm:923-940`), so reported memory remains stale.
- Import deletes the existing destination before attempting the copy
  (`PSLut.mm:254-260`), so a failed copy can destroy a valid installed LUT.
- Load timing uses process CPU time from `clock()` rather than monotonic elapsed time
  (`PSLut.mm:855-856`).
- Several returned pointers have borrowed lifetime without a snapshot contract.

Required solution:

- Split file parsing/interpolation, library catalog, async loader, GPU texture cache, and
  preview generation into separate modules.
- Own mutable service state on one serial queue or behind one state object and lock.
- Return value snapshots or caller-provided buffers rather than internal mutable pointers.
- Publish retained immutable texture snapshots by generation.
- Import through a unique temporary and atomic rename without deleting the valid target
  first.
- Use monotonic wall time for latency.

Acceptance gate:

- Thread Sanitizer host tests pass concurrent select, clear, scan, preview, and hot-reload
  operations.
- Clear immediately reports zero bytes for the cleared slot.
- Failed import preserves the previous file.

### P1-11: Runtime probes are permanently coupled to production rendering

Diagnostics and feature implementation live in the same translation unit and call graph.
Examples include:

- Two synchronous `waitUntilCompleted` round trips whenever a fresh depth resolve texture is
  created (`PSRenderPass.mm:828-860`).
- Depth and pixel GPU readbacks every 300 grades.
- SSR convergence readbacks every eighth active SSR grade
  (`PSRenderPass.mm:2469-2477`).
- A GPU completion handler every eighth grade for broad command-buffer timing
  (`PSRenderPass.mm:3781-3791`).
- `ps_diag_write` opens and closes a predictable `/tmp` file for every line
  (`PSParams.mm:1117-1123`).

These probes are valuable for research and validation, but their always-compiled,
always-scheduled form makes production performance depend on diagnostic behavior.

Required solution:

- Define `Release`, `Development`, and `Probe` build profiles.
- Keep low-cost health counters in Release; enable readbacks and synthetic controls only in
  Probe or through an explicit runtime session.
- Move diagnostics behind an `PSDiagnostics` interface with structured event types,
  rate-limiting, run identity, and asynchronous or buffered sinks where safe.
- Store each run under a PID or run-ID directory and expose a stable pointer to the current
  run. Avoid ambiguous stale files.

Acceptance gate:

- Release emits no probe readback commands when probes are disabled.
- Probe mode reproduces the current positive-control files and pass counts.
- Diagnostic overhead has a measured budget and cannot block the render thread on file IO.

### P1-12: Hooking, scene interception, frame pacing, and telemetry share one risk domain

`PSHooking.mm` combines Objective-C method replacement, renderer discovery, scene and
composite interception, associated-object state, drawable presentation, overlay dispatch,
frame histograms, VSync behavior, Mach-O scanning, and runtime instruction patching.

The instruction patcher is necessarily version-sensitive and high risk, but it shares state
and a file with the always-required scene hook. This makes it difficult to test the safe
default independently or prove that frame pacing remains hands-off.

Required solution:

- Split layer/drawable interception, command-buffer/render-encoder interception, scene
  boundary tracking, overlay scheduling, frame telemetry, scheduler discovery, and scheduler
  patching.
- Keep scheduler signature decoding as a pure module tested against captured instruction
  fixtures.
- Make optional patches explicit capabilities returned by discovery, not globals assumed by
  UI code.
- Keep all actual patch application behind the existing opt-in controls.

Acceptance gate:

- Hook installation tests can exercise method-swizzle bookkeeping without enabling scheduler
  patching.
- Captured known-good and known-bad Roblox instruction fixtures prove fail-closed behavior.
- A default launch records that both scheduler clamps and display sync were untouched.

### P2-1: Public headers leak implementation details and reverse dependencies

`PSEngine.h` claims to expose a generic capability surface but includes `PSParams.h`, which
exports the entire layout, lock, and globals. It also exposes diagnostics. `PSConfig.h`
includes parameter table internals. Most notably, `PSParams.h:607` declares the weak UI
bootstrap symbol, creating a params-to-UI dependency.

Required solution:

- Make `PSEngine.h` self-contained and opaque.
- Move raw parameter layout and runtime update APIs to internal headers.
- Give config and LUT consumers narrow service interfaces and snapshot DTOs.
- Move UI bootstrap declaration to the composition root or UI header.
- Split diagnostics from the engine capability API.

### P2-2: The dylib exports nearly the entire implementation

The current dylib exports 1,132 symbols, including 83 PrismShade-prefixed functions/classes
and large parts of Dear ImGui. The build does not set hidden visibility or an export list.
For an injected library, this increases collision surface and prevents clear API ownership.

Required solution:

- Compile with hidden default visibility and hidden C++ inline visibility.
- Export only an intentionally documented external surface, if any. The constructor itself
  does not require a public symbol.
- Use a linker export list and dead-strip unused code.
- Add a symbol-surface test.

### P2-3: Build definitions, generated outputs, and developer tools are mixed together

The `build/` directory contains scripts and object output. The root contains the compiled
dylib and compilation database. `engine/shader/` contains authored source, generated source,
and compiled metallib. This makes clean operations dangerous and obscures which files are
authoritative.

Required layout:

- `tools/` or `scripts/` for authored build, run, signing, and verification commands.
- `out/<preset>/` for all objects, generated payloads, metallibs, dylibs, reports, and
  compilation databases.
- `dist/` only for an explicitly assembled local artifact, if a stable path is required.
- Source directories contain authored source only.

### P2-4: The compilation database is stale and does not match the build

`build/gen_compile_commands.sh:21-32` omits `engine/config/PSConfig.mm` and
`engine/lut/PSLut.mm`, and its include list omits their include directories. Its flags also
differ from the real build. The current database has only 14 entries and is tied to an
absolute Xcode SDK path.

Required solution:

- Generate `compile_commands.json` directly from the real build graph.
- Do not maintain a second handwritten source list or flag list.
- Point clangd at the preset output or create a root symlink.

### P2-5: Operational scripts can report false confidence

- `build/resign.sh:110` ignores a failed `codesign --verify` with `|| true`.
- `build/dev-run.sh:79-80` counts generic occurrences of "error" but does not fail on Metal
  validation errors.
- `dev-run.sh` clears only four diagnostic files, leaving other feature logs potentially
  attributable to an older process.
- The development loop uses broad forced `pkill -9` patterns rather than a captured process
  identity and graceful termination fallback.
- The dylib has compatibility/current version `0.0.0` and diagnostics do not identify a
  source revision.

Required solution:

- Separate `build`, `sign`, `launch`, `verify`, and `clean` commands with precise exit codes.
- Verify the expected bundle identity before re-signing and fail if final verification fails.
- Track launched PID/run ID and scope diagnostics to it.
- Treat Metal validation messages as a failed verify command while preserving an explicit
  allowlist for benign text.
- Embed project version, schema version, build profile, and Git revision in the load banner.

### P2-6: Development standards are declared but not enforced

There is no `.editorconfig`, `.clang-format`, `.clang-tidy`, shell lint configuration, or
pre-commit check. VS Code settings do not establish the incumbent three-space indentation.
The strict compiler pass exposed 76 warnings, while the real project build uses only
`-Wall`. Large compound conditions also contradict the project's stated decomposition rule;
examples include the pipeline `all_built` expression and feature activation logic in
`ps_render_scene_grade`.

Required solution:

- Add `.editorconfig` with three-space indentation for first-party source and explicit
  exceptions for vendored code and data formats.
- Add a project-compatible `.clang-format` and format only touched or newly extracted code
  during migration to avoid a repository-wide blame rewrite.
- Enable `-Wall -Wextra -Wpedantic` for first-party code, then adopt selected conversion and
  shadow warnings after existing findings are resolved.
- Run shellcheck or an equivalent shell policy on authored scripts.
- Exclude `third_party/` from project warning-as-error and formatting policies.

### P2-7: Documentation is detailed but governed as duplicated mutable state

The repository holds 9,435 lines of project documentation. `AGENTS.md` and `CLAUDE.md` are
approximately 86 KB and 1,061 lines each, differing only in a few identity references. The
playbook calls itself the one source of truth while `CLAUDE.md` is also described as the
canonical project-state snapshot. Historical implementation plans remain alongside current
architecture without status metadata.

Impact:

- Every architecture change requires synchronized edits across several encyclopedic files.
- Agents spend substantial context on duplicated history before reaching source.
- Stale plans can be mistaken for current design.

Required solution:

- Add a concise root `README.md` for purpose, boundary, quick build, and links.
- Keep current structure and contracts in `docs/ARCHITECTURE.md`.
- Keep operational verification in `docs/OPERATIONS.md`.
- Move hard-won decisions into small immutable `docs/adr/NNNN-*.md` records.
- Move completed plans and research to `docs/archive/` with status and date headers.
- Reduce `AGENTS.md` to non-negotiable rules, invariants, and links.
- Keep Claude-specific guidance local and ignored rather than duplicating canonical state.

### P2-8: Third-party provenance is incomplete

Dear ImGui carries its license and version, but there is no dependency manifest containing
the upstream repository, exact commit/tag, local patch list, update procedure, and integrity
hash. That makes upgrades and diff review unnecessarily risky.

Required solution:

- Add `third_party/README.md` or a lock manifest recording provenance and local changes.
- Keep vendored files read-only in normal formatting and lint tasks.
- Add a repeatable update script or documented subtree/vendor procedure.

### P3 cleanup findings

- Use C++ `static_assert`, value initialization, and `std::atomic` consistently instead of
  relying on C11 extensions in Objective-C++.
- Replace permissive `atoi`/`atof` environment parsing with strict shared parsers that log
  rejected values.
- Centralize monotonic timing rather than mixing `clock()`, `CACurrentMediaTime`, and other
  helpers.
- Replace internal returned string pointers with caller-owned buffers or value objects.
- Add explicit allocation-failure paths for all render targets and readback buffers.
- Keep essential local "why" comments, but move multi-paragraph experiment history into
  ADRs so feature code remains scannable.
- Give all generated files a clear header and verify that generated output is current rather
  than regenerating it silently in the source tree.

## Target architecture

The target should preserve the current top-level concepts while making ownership explicit.
A practical layout is:

```text
prismshade/
   CMakeLists.txt
   CMakePresets.json
   README.md
   cmake/
      MetalShaders.cmake
      Warnings.cmake
   engine/
      api/
         PSEngine.h
      core/
         PSEngineContext.h
         PSEngineContext.mm
         PSFrameContext.h
      params/
         PSParamSchema.def
         generated/
         PSParamStore.h
         PSParamStore.mm
      render/
         PSRenderCoordinator.h
         PSRenderCoordinator.mm
         PSPipelineLibrary.h
         PSPipelineLibrary.mm
         PSResourcePool.h
         PSResourcePool.mm
         PSFullscreenPass.h
         PSFullscreenPass.mm
         PSReadbackRing.h
         PSReadbackRing.mm
      effects/
         bloom/
         ao/
         ssr/
         gi/
         dof/
         exposure/
         color/
         lut/
         flare/
         sharpen/
         deband/
         rim/
         godray/
      hooks/
         PSLayerHook.mm
         PSPresentHook.mm
         PSRenderEncoderHook.mm
         PSSceneBoundary.mm
         PSSchedulerDiscovery.mm
         PSSchedulerPatch.mm
      services/
         config/
         lut/
      diagnostics/
         PSDiagnostics.h
         PSDiagnostics.mm
         PSProbeSession.mm
      injection/
         PSInjection.mm
   shaders/
      shared/
         PSParams.metal
         PSBindings.metal
         PSMath.metal
      composite/
      effects/
      PrismShade.metal
   ui/
      core/
         PSOverlayHost.mm
         PSInputBridge.mm
         PSPanelRegistry.mm
      widgets/
      panels/
         home/
         color/
         lut/
         ao/
         ssr/
         gi/
         dof/
         exposure/
         flare/
         sharpen/
         deband/
         rim/
         godray/
   tests/
      unit/
      integration/
      gpu/
      fixtures/
   tools/
      psdev
      sign.sh
      launch.sh
      verify.sh
   docs/
      ARCHITECTURE.md
      OPERATIONS.md
      adr/
      archive/
   third_party/
      README.md
      imgui/
```

The exact folder names may change, but the ownership boundaries should not.

### Dependency direction

```mermaid
flowchart TD
   Injection["Injection composition root"] --> Hooks["Hooks and scene boundary"]
   Injection --> Engine["Engine context"]
   Hooks --> Coordinator["Render coordinator"]
   Hooks --> Overlay["Overlay host"]
   Engine --> Params["Parameter store"]
   Coordinator --> RenderInfra["Pipeline, resources, fullscreen passes"]
   Coordinator --> Effects["Per-effect modules"]
   Effects --> RenderInfra
   Effects --> Params
   Overlay --> Panels["Feature panels"]
   Panels --> EngineAPI["Generic engine API"]
   Panels --> Services["Config and LUT services"]
   Services --> Params
   Hooks --> Diagnostics["Diagnostics and probe sessions"]
   Coordinator --> Diagnostics
   Services --> Diagnostics
```

Enforced rules:

- Params has no dependency on UI, hooks, Metal, config, or LUT.
- Effects never call hooks or UI.
- Panels never access render resources or raw parameter globals.
- Hooks depend on stable engine/render facades, not individual effect internals.
- Diagnostics consumes events and snapshots; core behavior does not depend on a file sink.
- Injection is the only composition root allowed to know every subsystem.

### Render feature module shape

Avoid a generic plugin framework. Each feature should expose a small static interface with:

- A feature-owned state struct.
- Pipeline creation or lookup declarations.
- Resource refresh and release.
- An `active` decision derived from an immutable frame snapshot.
- One encode function that receives a frame context and returns named output textures and
  pass counters.
- Optional diagnostic snapshot generation, separate from encoding.

The coordinator remains explicit about order:

```text
scene/depth preparation
   -> meters needed before grade
   -> bloom and screen-space effects
   -> composite lighting and creative grade
   -> sharpen/clarity handoff
   -> deband terminal write
```

Explicit ordering is preferable to an opaque automatic graph for this project. A small
resource/pass descriptor can still remove positional binding mistakes and centralize lifetime
management without hiding the sequence that has already been measured.

## Migration plan

Each phase should be its own reviewable commit series. Do not mix feature changes with
mechanical extraction.

### Phase 0: Freeze and baseline

Deliverables:

1. Recover or initialize Git and add repository hygiene.
2. Record toolchain, Roblox version, dylib hash, current parameter manifest, exported symbol
   list, and diagnostic baselines.
3. Capture clean control runs for engine disabled/enabled and every currently wired feature.
4. Record current build time, first-grade time, steady CPU/GPU timing, memory, and pass counts.
5. Mark generated and third-party files explicitly.

Verification:

- Clean `GRADE`, render-target signature, and depth positive controls.
- Zero Metal validation errors.
- Baseline files carry PID and revision.

### Phase 1: Repair the build and workspace

Deliverables:

1. Introduce CMake/Ninja presets for `Development`, `Release`, and `Probe`.
2. Move generated artifacts under `out/`.
3. Make shader compilation and embedding explicit dependencies.
4. Generate the compilation database from the real target.
5. Add warning, formatting, editor, and shell policies.
6. Add a single `tools/psdev` command with `build`, `test`, `run`, `verify`, and `clean`
   subcommands.

Verification:

- Clean, incremental, header-touch, shader-touch, and no-op build tests.
- Existing source compiles before warning escalation becomes mandatory.
- `compile_commands.json` includes both config and LUT modules and matches real flags.

### Phase 2: Add characterization tests

Deliverables:

1. Parameter size, offset, name, volatility, and default goldens.
2. Config round-trip and malformed-file fixtures.
3. LUT parser and interpolation tests using identity, invert, 1D, domain-remapped, PNG strip,
   square atlas, truncated, oversized, and non-finite fixtures.
4. Scene-detection tests for full resolution, half resolution, single sample, MSAA, wrong
   formats, absent depth, and recursion exclusion.
5. Scheduler signature fixtures for current, patched, and mismatched instruction sequences.
6. Shader compile and function-manifest test.
7. A host diagnostic sink for deterministic assertions.

Verification:

- Tests run without Roblox and without modifying `/Applications/Roblox.app`.
- Golden changes require an explicit review explanation.

### Phase 3: Fix correctness defects before extraction

Deliverables:

1. Replace cross-thread ImGui reads with published atomics.
2. Make config parsing strict and loading transactional.
3. Fix LUT clear accounting, selected-name snapshots, device synchronization, atomic import,
   and monotonic timing.
4. Centralize strict environment parsing.
5. Fail signing and verification commands on real errors.

Verification:

- Host Thread Sanitizer coverage for input and LUT services.
- Config and LUT negative fixtures leave prior live state intact.
- Live positive controls remain unchanged.

### Phase 4: Introduce contexts and infrastructure behind compatibility facades

Deliverables:

1. `PSEngineContext`, `PSRenderContext`, immutable `PSFrameContext`, and parameter store.
2. Pipeline library, resource pool, fullscreen pass encoder, readback ring, and diagnostics
   sink.
3. Existing exported C functions remain as thin facades during migration.
4. Device-generation reset and explicit shutdown.

Verification:

- No behavior or pass-count change.
- Two host-created engine contexts do not share mutable state.
- Existing hooks call only facade APIs.

### Phase 5: Extract render effects one at a time

Use an extraction order from lowest coupling to highest coupling:

1. Bloom and shared fullscreen utilities.
2. Auto exposure and DoF focus meters through a common adaptation/readback component.
3. AO.
4. GI.
5. SSR.
6. DoF.
7. Lens flare.
8. God rays.
9. Sharpen and clarity.
10. Deband.
11. Rim light.
12. Color grading and LUT composite integration.
13. Final composite coordinator.

For each feature:

1. Add characterization tests around current active/gated behavior.
2. Move its pipelines, textures, counters, refresh/release functions, and encode logic into
   its module.
3. Keep binding indices and pass order unchanged.
4. Compare pass counters, output probes, and performance with baseline.
5. Commit before beginning the next effect.

Verification:

- Disabled feature: zero feature passes and no feature allocation line.
- Enabled feature: expected pass topology and a discriminating positive control.
- Repeated grades: processed/cached counters preserve once-per-present semantics.
- No feature extraction regresses unrelated effect controls.

### Phase 6: Generate the parameter and binding contracts

This phase follows characterization and context introduction because it touches the most
dangerous ABI.

Deliverables:

1. Append-only parameter schema and generator.
2. Generated C layout, MSL mirror, indices, table, defaults, group metadata, and validators.
3. Generated texture/buffer binding constants and pipeline manifest.
4. Batch parameter transactions for presets and config loads.

Verification:

- Byte-for-byte offset manifest parity with all 476 current fields.
- Existing configs load with identical applied/unknown/missing behavior, except deliberately
  corrected duplicate/malformed reporting.
- Neutral color grade remains bit-exact identity.

### Phase 7: Split shader modules

Deliverables:

1. Shared sampling, depth, color, noise, and parameter modules.
2. One shader unit per effect or tightly coupled effect family.
3. Small composite stage using named effect helpers.
4. Embedded precompiled metallib payload.

Verification:

- Shader manifest and binding reflection pass.
- Offline GPU tests report finite output and identity at neutral/default settings.
- Real-client pass counts and pixel probes match baseline.

### Phase 8: Split UI panels

Deliverables:

1. Overlay host and input bridge.
2. Shared widget library.
3. One panel/preset module per feature.
4. Separate performance, config, and LUT-library panels.
5. Compile-time panel registry.

Verification:

- Every panel is selectable through `PS_OVERLAY_TAB` and emits its draw control.
- No duplicate ImGui IDs under the debug ID checker.
- Parameter writes still use only the generic channel.

### Phase 9: Split hooks and isolate optional pacing patches

Deliverables:

1. Layer, drawable, encoder, scene boundary, overlay scheduling, and telemetry modules.
2. Separate scheduler discovery and patch application.
3. Pure signature-decoding tests.
4. Explicit capability/status objects for the performance UI.

Verification:

- Default launch is hands-off for VSync and both scheduler caps.
- Current-build probes retain their known positive controls.
- Unknown Roblox versions fail closed without affecting scene grading.

### Phase 10: Harden operations and documentation

Deliverables:

1. PID-scoped diagnostic sessions and structured summary command.
2. Safe build/sign/launch/verify separation.
3. Root README, concise AGENTS rules, current architecture, operations guide, ADRs, and
   archived historical plans.
4. Third-party provenance manifest.
5. Remove compatibility facades and old files only after callers reach zero.

Verification:

- A new developer can clone, build, test, sign, launch, verify, and find diagnostics from the
  documented commands alone.
- Documentation link and stale-reference checks pass.

## Test strategy in detail

### Fast host unit tests

- Parameter metadata, validation, grouping, defaults, and transactions.
- Config tokenize/parse/validate/migrate/apply without filesystem globals.
- LUT cube parsing, domain mapping, interpolation, PNG layout math, and catalog behavior.
- Color-grade matrix resolution and pure adaptation math.
- Scene-signature matching.
- Scheduler instruction decoding and patch-plan generation without writing memory.
- Ring-buffer and frame-token logic.
- Panel registry uniqueness and feature-to-slot references.

### macOS integration tests

- Temporary-directory config and LUT storage.
- Concurrent LUT select/clear/hot reload under Thread Sanitizer.
- ImGui input capture snapshot under Thread Sanitizer.
- Metal library loading and pipeline reflection.
- Resource recreation across sizes, formats, and simulated device generations.

### Offscreen GPU tests

- Every pass at neutral defaults is identity or produces its documented neutral auxiliary
  output.
- Outputs are finite across boundary values from parameter metadata.
- Reversed-Z depth fixtures distinguish sky, near, and far correctly.
- Odd-size SSR hierarchy retains trailing edges.
- Configured debug views produce known discriminating values.
- Terminal handoff order remains composite, sharpen, deband, scene.

### Real-client smoke matrix

The existing structural verification remains the final integration layer:

- Load banner with PID, revision, and profile.
- Render-target signature as positive control.
- `GRADE` increments in a game.
- No Metal validation errors.
- Depth prime/readback control.
- Feature-specific processed/cached/pass counters.
- Neutral and changed pixel controls where documented.
- Frame pacing separated by overlay-visible state.

## Performance budgets to establish

The current project logs measurements but does not define budgets. Record the baseline first,
then require at least:

- No shader source compilation during the first graded frame.
- No synchronous GPU wait in Release rendering.
- No file open/close on the render thread for ordinary per-frame telemetry.
- Disabled features allocate no feature-owned targets and encode no feature passes.
- Repeated same-present grades do not advance temporal state.
- A no-op UI frame performs no config scan, LUT parse, or preview generation.
- Build targets report clean/incremental duration separately.

Numerical thresholds should be derived from controlled M2 Pro measurements rather than
invented in the refactor.

## Commit and ownership strategy for the implementation agent

Use small commits with one reason each:

1. Baseline and repository hygiene.
2. Build graph and artifact relocation.
3. Tests only.
4. Confirmed defect fixes, one subsystem per commit.
5. Context/facade introduction without movement.
6. One effect extraction per commit.
7. Parameter generation in its own ABI-reviewed series.
8. Shader split.
9. UI split.
10. Hook split.
11. Documentation and compatibility cleanup.

Never combine parameter reordering, visual tuning, file movement, and diagnostic changes in
one commit. Never add a co-author trailer. Keep Claude-specific files and generated artifacts
out of commits.

If work is parallelized, ownership must remain disjoint:

- Build/workspace/tests.
- Parameter/config/LUT services.
- Render coordinator and effect extraction, one owner at a time for the coordinator.
- Shader modules, one owner while binding contracts change.
- UI panels.
- Hooks/pacing.

The coordinator, append-only schema, and binding manifest are temporary serialization points;
two agents must not edit them concurrently.

## Acceptance status

The production foundation is complete:

- The repository boundary excludes generated/cache output and verifies file hygiene.
- The CMake build is dependency-correct, reproducible, incremental, and profile-driven.
- Every current first-party translation unit compiles under the strict warning policy.
- Host tests cover parameter/default, config-value, LUT, color, scene, scheduler, input,
  shader-layout, pipeline-entry, composite-binding, and repository contracts.
- `PSParams` retains its frozen offsets, stable names, append-only semantics, finite defaults,
  and byte-level default image.
- CPU/MSL layout, shader entry points, and composite bindings are reflection-verified.
- UI features are independently owned panels using only the generic engine API.
- Default frame pacing remains hands-off.
- Current real-client load, hook, render-target, grade, liveness, and Metal-validation
  positive controls pass.
- Root onboarding, architecture, operations, ADRs, dependency provenance, and archive status
  describe the repository that exists.

The remaining structural acceptance backlog is deliberately visible rather than declared
finished:

- Extract SSR, flare, god rays, sharpening/clarity, and deband ownership from the remaining
  render coordinator.
- Split scheduler patch application, presentation interception, and telemetry out of the hook
  host.
- Add offscreen Metal output tests when a suitable host exists. Filesystem config round
  trips are covered by `prismshade_config`.
- Establish numerical performance budgets from controlled in-game measurements.

## Next implementation slice

The safety foundation, shader/UI modularization, shared render infrastructure, and first
effect extractions are complete. The next maintainer should continue in this order:

1. Preserve the 2026-08-20 strict live control above as the comparison point and capture a
   fresh `tools/psdev run` control after every client update or render-topology change.
2. Extract SSR into `engine/effects/ssr/` as one state object. Preserve its two depth
   pyramids, per-mip views, history metadata, processed/cached counters, and exact token gate.
3. Repeat independently for flare and god rays. Their polar targets must retain exact logical
   dimensions and their temporal histories must remain once-per-present.
4. Extract sharpening/clarity and deband together only at the terminal-handoff seam; preserve
   `composite -> sharpen -> deband -> scene` without introducing a copy.
5. Split `PSHooking.mm` by runtime risk domain. Move scheduler discovery/application first,
   then telemetry, then drawable/present hooks; keep the interception coordinator last.
6. Temporary-directory config round-trip tests: done (`prismshade_config`).
7. Re-run the real-client matrix and compare processed/cached/pass counts with the pre-move
   control after every extraction.

Do not reorder `PSParams`, retune visuals, or change pass order during these moves. The
shared composite binding names in `PSCompositeBindings.h` and the shader contract test are
serialization points: change both CPU and Metal sides in one reviewed commit.
