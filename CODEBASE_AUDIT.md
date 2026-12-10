# PrismShade Codebase Audit

Second audit date: 2026-09-26. Source reference throughout this pass: `95bc7674419235678f8b9f510e3b3f04c857aa42`.

This report supersedes the first audit. The second pass began and ended at `95bc7674419235678f8b9f510e3b3f04c857aa42`, with no tracked application changes. A fresh export of all 463 tracked paths and a SHA-256 inventory are retained under `out/audit-2/`. The devs' current source, current compiled frontend and current host runtime were checked again. File and line references refer to this fixed revision. No implementation fixes were made.

The first audit began on an older revision and later caught up. This pass removes that mixed-baseline ambiguity: its new tests, browser reproductions and source review all target the revision above. Existing architectural context and documented historical observations are retained where the source is unchanged. Vendored code and hardware/runtime exclusions remain explicit below.

## 1. Executive Summary

PrismShade has a substantial working foundation: a React/Tauri launcher, a documented loader boundary, a Metal runtime, parameter/configuration contracts, built-in effects, and a ReShade FX compiler and runtime. The strict build and five registered test suites pass. The launcher typecheck, production frontend build, and 86 Rust tests pass. The current synthetic ReShade semantics check passes all 66 checks with Metal validation enabled. The runtime integration runner passes 92 controls with a small safe effect, including current raw-depth and Real distances behavior. An isolated arithmetic-definition variant fails three depth controls, confirming B14.

Those successes do not establish readiness for broad distribution. The most urgent confirmed issue is recovery code that deletes the original-file backups when its session record cannot be read or parsed. Distribution also lacks a consistent minimum macOS version: the launcher advertises macOS 14, while the runtime produced on this host requires macOS 27. Concurrent launcher settings writes, incorrect launch positive controls, small-window rendering exclusion, padded-target geometry, and two reproducible frontend failures need targeted fixes.

Fourteen confirmed findings are documented: two High, eleven Medium, and one Low. This pass newly reproduced loss of saved-settings recovery after a read error (B12), confirmed the formerly suspected concurrent FX INI writer defect (B13), and confirmed incorrect optional distance conversion for arithmetic macro definitions on the GPU (B14). No Critical vulnerability or remote compromise was established. Several concurrency, decoder, and temporal-rendering concerns remain explicitly unconfirmed. The architecture's main limitation is still incomplete validated camera/projection state; artistic parameters and historical observations do not supply a general camera contract.

The recommended release decision is to resolve backup preservation and deployment compatibility first, then complete the P1 fixes and the real-client verification matrix. No renderer rewrite is justified by this audit.

### Scope and coverage

All 463 tracked paths were freshly inventoried and hashed. Repository consistency verification includes the audit report as a 464th path, with 38 Markdown documents and 69 first-party C++/Objective-C++ implementation units. Review followed execution paths across subsystems rather than treating individual files as independent programs.

| Area | Investigation performed | Coverage limit |
| --- | --- | --- |
| Root configuration, `.github/`, `cmake/`, `tools/`, `build/` | Guidance, CMake targets/profiles, CI, verification, loader preparation, launch and packaging contracts | No release upload, actual installation, signing, or client preparation was performed |
| `launcher/src-tauri/` | Commands, paths, runtime staging, process monitoring, assets, presets, mods, settings, restoration, diagnostics, optional Discord integration | Filesystem fault reproductions used fake app/data folders; native dialogs and privilege elevation were not exercised |
| `launcher/src/` | Initialization, state, page/action flow, appearance persistence, WebGL lifecycle, imports, preview behavior; later game-settings/logo changes | Browser checks used the compiled web bundle and development preview, not native WKWebView or VoiceOver |
| `engine/runtime/`, loaders, hooking, render pass and infrastructure | Startup, Metal interception, scene selection, depth resolve, present ownership, resources and shutdown | No fresh live Roblox tracing, multi-threaded hook stress, or client mutation |
| Parameters, configuration, LUT services, built-in effects and shaders | Persistence/ABI contracts, validation, asynchronous services, effect order, padded resources, depth/geometry and histories | Synthetic GPU controls; no broad subjective scene-quality assessment |
| `engine/reshade/` | Preprocessing/translation/build boundaries, worker state, caches, uniforms, textures, presets, crash guard, before/after-UI stages, newer opt-in distance encoding | Fresh synthetic runtime integration and arithmetic-definition GPU controls; no exhaustive external shader corpus, adversarial GPU workload, or sanitizer campaign |
| `ui/` | Overlay initialization/input, generic parameter bindings, pages, preferences and service calls | No complete keyboard/accessibility or live overlay interaction matrix |
| `tests/` | Existing contract, configuration, shader, FX unit and GPU checks; coverage inspected against findings | Passing host tests do not prove actual Roblox topology or other hardware |
| `third_party/` | Dependency provenance, licenses, local patches, compiler/decoder integration and selected boundary code | Approximately 156,000 initial vendored text lines were not all reviewed line by line; no exhaustive upstream vulnerability review |
| `docs/` and ADRs | Current playbook, architecture, operations, references, active audit plan, all ADRs through 0010; historical material used for context | Historical runtime results are attributed to documentation, not represented as fresh audit results |
| Branding, images, fonts, cursors, binary assets | Inventory, build/import use and relevant provenance | No exhaustive binary/media/font analysis or legal license opinion |

Project-specific `.opencode/skills/` were absent in this checkout. The supplied workspace instructions, project documents, available review guidance, and camera-reconstruction guidance informed the investigation. The nested older guidance describes private PrismShade workflows; the supplied PrismShade rules and current launcher/distribution behavior govern this report.

### Main execution paths

1. **Launcher startup:** React loads local appearance settings before mounting. Tauri resolves application paths and exposes backend commands. Overview/recovery checks inspect Roblox and pending session changes.
2. **Play:** stage the bundled runtime; check/prepare through the selected loader; apply selected content and allowlisted settings with a recovery record; launch Roblox; observe a load banner and hook marker; monitor exit and attempt restoration. New saved-menu settings also modify the selected Roblox settings XML for the session.
3. **Rendering:** the loader entry calls the runtime facade; hooks observe Metal passes and collect scene/depth state; the coordinator runs effects at the established composite boundary; ReShade defaults to before UI, with an explicit after-UI path; the overlay is presented separately.
4. **FX:** source preprocessing and ReShade parsing produce SPIR-V, SPIRV-Cross produces Metal, and background jobs build pipelines and resources. Preset settings, crash-guard state and frame permutations coordinate execution. ADR 0010 keeps raw Roblox depth as the default; distance encoding is a per-preset option.
5. **Data and external services:** appearance lives in browser storage; launcher/runtime/configuration/preset/session files live on disk. There is no independent PrismShade authentication flow to audit. Roblox manages its account. Optional Discord presence follows Roblox logs, queries Roblox public APIs and communicates with local Discord IPC; its application ID is currently empty, so the feature is unavailable.
6. **Failure/shutdown:** shader errors can disable an effect, invalid frame inputs can bypass work, launcher errors surface through commands, and exit monitoring attempts to restore session changes. Worker draining is bounded. Several persistence/recovery failures below are not handled reliably.

## 2. Confirmed Bugs

“Reproduced” means an isolated fixture or browser control exhibited the behavior. “Source-confirmed” means the erroneous branch/data flow is directly established; the full production symptom was not exercised. Severity describes practical impact under the stated trigger.

| ID | Severity | Exact source reference | Evidence and reproduction | Recommended solution |
| --- | --- | --- | --- | --- |
| B01 | High | `launcher/src-tauri/src/roblox_overlay.rs:326`, `:392` | Reproduced: apply a font to a fake Roblox app, corrupt `Session/applied.json`, then revert. It returns success, deletes the backup directory, and leaves the replacement installed. | Distinguish absent record from unreadable/invalid record; preserve recovery artifacts on every uncertain path. |
| B02 | High | `launcher/src-tauri/tauri.conf.json:47`, `CMakeLists.txt:3`, `cmake/MetalShaders.cmake:22` | Artifact-confirmed: launcher minimum is 14.0; built runtime `LC_BUILD_VERSION` minimum is 27.0. No explicit common deployment floor governs both products. | Declare a supported deployment floor, compile all components for it, and gate packaging on artifact inspection. |
| B03 | Medium | `launcher/src-tauri/src/roblox_settings.rs:175`, `:193`, `:199` | Reproduced: concurrently change cursor and game flags. In 100 fixture pairs, every pair lost at least one update and one save failed. | Serialize complete read/modify/write transactions and use unique staging files. |
| B04 | Medium | `launcher/src-tauri/src/roblox_overlay.rs:173`, `:219` | Reproduced: a destination `content/sounds` directory symlink lets a normal imported pack overwrite a file outside the content root. | Enforce destination containment, including symlink ancestors, for apply and restore. |
| B05 | Medium | `launcher/src-tauri/src/controls.rs:23`, `:32` | Reproduced: PID 111 banner, PID 222 banner, then a hook line is accepted as successful hooking for PID 111. | Put PID/session identity on every positive control and require matching identity. |
| B06 | Medium | `engine/hooking/PSHooking.mm:1080`, `:1094` | Source-confirmed: an otherwise valid 1280x720 drawable fails the unconditional one-million-pixel composite threshold. | Use validated drawable/pass relationships without an unconditional area floor for known drawables. |
| B07 | Medium | `engine/effects/ao/PSAOEffect.mm:33`, `engine/shader/PSAO.metal:70`, `engine/shader/PSGI.metal:7`, `engine/shader/PSDoF.metal:82` | Source-confirmed: independent 64-pixel rounding changes the aspect used for geometry and blur. A logical 480x270 surface becomes 512x320. | Carry logical dimensions/source projection separately from allocation dimensions. |
| B08 | Medium | `launcher/src/settings.ts:64`, `:75`, `launcher/src/main.tsx:17` | Reproduced in Node and compiled browser UI: persisted JSON `null` throws before React mounts, producing a blank window. | Validate parsed top-level shape and provide a startup recovery fallback. |
| B09 | Medium | `launcher/src/components/WavesBackground.tsx:159`, `:161` | Reproduced in the production web bundle: enable Waves, then change accent. The existing canvas's WebGL context becomes lost. | Separate context lifetime from uniform changes; dispose resources without losing a reused context. |
| B10 | Medium | `engine/reshade/PSFXRuntime.mm:1095`, `:1101`, `:1976` | Source-confirmed: failed open/write/sync still results in `guard_on_disk = wanted`. | Return and propagate durable-write success; do not mark unpersisted protection as installed. |
| B12 | Medium | `launcher/src-tauri/src/roblox_overlay.rs:281`, `:385` | Reproduced on the new saved-settings path: an unreadable XML file is treated as restored, and the session record holding its original values is deleted. | Preserve recovery state on read/parse errors and retry after access is restored. |
| B13 | Medium | `engine/reshade/PSFXIni.cpp:240`, `engine/reshade/PSFXRuntime.mm:2665`, `:3432` | Reproduced with the unchanged INI writer: 95 failed saves and one file matching neither writer across 100 concurrent pairs. | Serialize destination transactions and replace unique staging files in revision order. |
| B14 | Medium | `engine/reshade/PSFXRuntime.mm:505`, `:531`, `:537` | GPU reproduced: changing a far-plane definition from `500.0` to equivalent `(250*2)` fails three known-distance controls with Real distances enabled. | Read evaluated macro constants or report unsupported conversion; never silently use a different value. |
| B11 | Low | `ui/core/PSOverlayPrefs.mm:133`, `:136` | Source-confirmed C++ undefined behavior: malformed color text leaves array elements uninitialized, which are read before checking the parse count. | Check `parsed == 4` before reading components; initialize storage and reject non-finite values. |

### B01: Recovery destroys the only originals on a malformed record

**Cause:** `read_record` converts both I/O and JSON errors into `None`. `revert_unlocked` interprets `None` as safe absence and removes the entire session directory. That directory contains the original files required for restoration. The same path runs before a subsequent apply.

**Realistic trigger:** a damaged, truncated, incompatible, or temporarily unreadable record after a session applied modifications. Atomic rename reduces partial-write exposure but does not justify treating all read errors as “no session.”

**Expected versus actual:** recovery should leave evidence intact and report that restoration needs attention. The fixture instead returned `Ok`, discarded the original font backup, and left the replacement in the app. Production Roblox was not modified for this test.

**Fix and side effects:** return `Result<Option<AppliedRecord>, Error>`, reserve `None` for a genuinely absent record, preserve unknown versions/corrupt sessions, and expose a recovery-needed state before another apply. Add a versioned record and a supported recovery/export path. Play may become blocked until recovery is resolved; that is preferable to silently discarding originals. Audit the related swallowed restore errors at `launch.rs:219`, `launch.rs:243`, and `commands.rs:260` so the devs receive an actionable failure instead of an apparent clean state.

### B02: Advertised and built macOS compatibility disagree

**Cause:** Tauri declares macOS 14.0, while CMake sets architecture but no common minimum OS target. The Metal compiler command also has no explicit deployment target. Local artifact inspection returned `platform MACOS`, `minos 27.0`, `sdk 27.0` for `out/strict/artifacts/PrismShade.dylib`.

**Reproduction:** build the strict runtime on this macOS 27/Xcode environment and inspect it with `xcrun vtool -show-build`. Compare with the launcher configuration. Packaging this artifact would carry a runtime that cannot satisfy the advertised older-system support. Actual loading on macOS 14 was not tested, and this report does not assert that a previously distributed DMG has the same metadata.

**Expected versus actual:** a supported launcher installation should include a runtime compatible with that support floor. Here compatibility depends on the build host.

**Fix and side effects:** set the CPU deployment target before CMake language initialization, pass a compatible target to Metal compilation, inspect all Mach-O/metallib artifacts, and run the packaged product on the oldest supported system. API availability may require guards or a higher honestly documented minimum. Do not simply edit the Mach-O version metadata without compiling and testing for that OS.

### B03: Concurrent settings writes lose unrelated changes

**Cause:** backend mutators independently load a whole settings object and save it, and all writers share `.settings.json.partial`. Atomic rename protects an individual replacement; it does not serialize the transaction or stop another writer truncating the same staging file. Backend commands can run on independent blocking workers. Page-local queues do not coordinate every page or application instance.

**Reproduction:** start `set_cursor("plasma")` and `set_flags(gray_sky=true)` behind a barrier against the same temporary folder. Repeated 100 times on the final source snapshot: 100 lost-update pairs and 100 save errors. In ordinary UI use, navigating to another settings page while a previous operation is pending can supply overlap; that exact UI timing was not measured.

**Expected versus actual:** both independent choices should survive. One is lost, and a rename can fail because another writer already consumed the shared staging path.

**Fix and side effects:** put the entire read/modify/write sequence behind a backend transaction lock, allocate unique staging names, and choose either a single-instance policy or cross-process locking. Sequence frontend responses so stale completion data cannot overwrite newer state. Serializing writes can briefly delay an action; error handling must avoid nested-lock deadlocks.

### B04: Destination symlinks escape the content boundary

**Cause:** imported source traversal avoids symlink entries, but destination writes join relative paths onto the app content path and follow existing ancestor symlinks. Protecting the source tree is insufficient.

**Reproduction:** create a fake app whose `content/sounds` is a symlink to a separate fixture folder, then import a plain `sounds/sound.ogg`. Apply overwrites the outside file; revert restores it. All paths remained inside the isolated audit fixture.

**Expected versus actual:** content mods should affect the intended app content tree. They can write outside it when the destination has a redirected ancestor. This is a local trust-boundary weakness; no remote exploit or privilege escalation was demonstrated.

**Fix and side effects:** validate every destination ancestor and recovery-record path, reject absolute/traversal paths, and use no-follow/directory-relative operations where practical to avoid a validation/write race. Merely canonicalizing once is not enough against concurrent replacement. Legitimate symlink-based custom layouts may need an explicit, narrowly scoped supported policy.

### B05: A hook marker is not tied to the launched process

**Cause:** after finding the requested PID's banner, `read_controls` accepts any later untagged hook marker. A subsequent process banner does not invalidate or scope it. The source itself documents that Roblox's crash handler can inherit the loading environment.

**Reproduction:** feed two different PID banners followed by one hook line. The test proves acceptance for the first PID; it does not prove which process generated an untagged line in a real log.

**Expected versus actual:** “runtime ready” should require a positive control attributable to the launched process. Shared/interleaved log content can instead produce success for the wrong process.

**Fix and side effects:** emit and parse a PID plus launch/session token for the banner and hook control, ideally in a session-specific log. Update CLI and launcher consumers together. Old runtimes may stop satisfying the stronger check, so version the protocol or present an explicit compatibility error.

### B06: Small valid drawables cannot reach the composite grade trigger

**Cause:** `is_ui_composite` requires both matching drawable dimensions and at least 1,000,000 pixels. Known drawable dimensions do not override the area test.

**Reproduction:** for a valid BGRA8 drawable at 1280x720, area is 921,600 and the expression is false. 1024x768 also fails. These are physical texture dimensions; a Retina window with that many logical points may have a larger texture and avoid the issue.

**Expected versus actual:** a valid scene/composite chain at a smaller resolution should still trigger processing. This branch cannot call `maybe_grade_at_composite`, affecting built-in/default before-UI processing dependent on it. No fresh small-window Roblox run was performed; after-UI behavior should be tested separately rather than assumed identical.

**Fix and side effects:** keep strict format/order/attachment and drawable matching, and make any startup fallback size heuristic apply only while drawable evidence is unavailable. Relaxing classification carelessly can mistake another BGRA pass for the UI boundary. Require positive scene/UI ordering controls at small and large resolutions, render scales, and fullscreen transitions.

### B07: Allocation padding becomes geometry truth

**Cause:** AO, GI and DoF targets round width and height independently to multiples of 64 (`PSAOEffect.mm:33`, `PSGIEffect.mm:50`, `PSDoFEffect.mm:34`). Shaders derive projection/aspect or blur offsets from these allocated dimensions. The allocated aspect can differ from the actual scene.

**Reproduction:** 1920x1080 at quarter resolution is logically 480x270; rounding gives 512x320. The shader uses aspect 1.6 instead of approximately 1.7778, a 10% reduction. This is also a documented existing rendering limitation; this audit confirmed the active source mechanism, not a new live visual measurement.

**Expected versus actual:** allocation strategy should not change camera geometry or physical blur shape. Padded aspect changes reconstruction and sampling.

**Fix and side effects:** pass logical viewport dimensions and the shared source projection separately, or use exact-sized targets where appropriate. Preserve sampling bounds and clear unused texels if retaining padding. Corrected output may differ from presets tuned around the error; do not hide that by retuning artistic defaults. Any added shared parameter must respect the append-only CPU/Metal ABI.

### B08: Valid JSON of the wrong shape prevents launcher startup

**Cause:** the try/catch covers JSON parsing, but `null` is valid JSON. `settingsFrom` dereferences it outside the catch. `main.tsx` calls this before mounting React and has no recovery UI for the rejected startup promise.

**Reproduction:** on an isolated launcher origin, set `prismshade.launcher.settings` to the literal string `null`, then reload. The root remained empty. The same source function threw in Node. `{}` and malformed JSON were positive controls that fell back successfully. The audit origin's injected value was removed afterward.

**Expected versus actual:** unusable local settings should fall back to defaults with a recovery option. They instead produce a persistent blank launcher until storage is cleared.

**Fix and side effects:** require a non-null plain object after parsing and guard startup/application of persisted appearance. Keep damaged data available for diagnostics if useful, without blocking launch. Invalid appearance preferences may reset; explain that narrowly rather than resetting unrelated files.

### B09: Changing Waves appearance destroys its reused WebGL context

**Cause:** the effect depends on `accent` and `light`, and its cleanup explicitly loses the canvas context. The next effect runs on the same canvas without restoring that context. Development StrictMode's effect replay also exercises this lifetime mismatch.

**Reproduction:** serve the production Vite bundle, select Waves, inspect `canvas.waves.getContext("webgl").isContextLost()` as false, then select Violet. It becomes true; a newly created control canvas remains usable. This was a browser proof, not native WKWebView validation.

**Expected versus actual:** changing color/theme should redraw waves. It invalidates their rendering context.

**Fix and side effects:** create/dispose the rendering context with the canvas lifetime and update colors through uniforms, or recreate the canvas explicitly. Delete owned buffers/shaders/programs and handle context restoration. Avoid leaking resources while fixing the appearance transition; test both production and StrictMode behavior.

### B10: Crash protection claims persistence after a failed write

**Cause:** `write_guard_file` returns no status, ignores short/failed writes and sync errors, and returns silently if opening fails. Its caller unconditionally marks the requested set as on disk.

**Reproduction:** trace the branch with an unwritable path or full volume: the helper returns without a usable record, then `guard_on_disk` is updated. This control-flow defect is confirmed from source. A real GPU crash, full disk, or machine power failure was intentionally not induced.

**Expected versus actual:** an unconfirmed effect should be considered protected only after the recovery record is successfully persisted. The runtime can proceed while the protection does not exist, risking another attempt at the same faulty effect after restart.

**Fix and side effects:** propagate open/write/sync/rename results, handle short writes, and use a durable atomic replacement with explicit failure diagnostics. Keep the state unconfirmed and bypass newly risky effects until protection is established. Storage failures may temporarily prevent enabling a shader; avoid blocking the render thread on retries.

### B11: Incomplete overlay color values read uninitialized floats

**Cause:** `sscanf` can populate fewer than four elements of an uninitialized array; `has_nan` reads all four before the `parsed != 4` check.

**Reproduction:** a stored style color such as `0.1,0.2` reaches this parser. The invalid read is established by C++ control flow; no crash was demonstrated, and typical builds may appear to reject the value normally.

**Expected versus actual:** malformed preference text should be rejected using only initialized values. Actual behavior includes undefined reads.

**Fix and side effects:** check the parse count first and reject non-finite components before applying/clamping. Initializing the array is a useful additional guard. Valid colors should remain unchanged; malformed styles will consistently fall back.

### B12: A valid session record is discarded when saved settings cannot be read

**Cause:** the newly added `revert_user_settings` returns `Ok(())` for every `read_to_string` failure at `roblox_overlay.rs:281`. Its caller therefore considers restoration successful and deletes `Session` at line 385. Unlike B01, the session record itself is valid here; it contains the original setting, but the target file is temporarily unreadable. Related content/client-settings branches also conflate a read failure with evidence of a newer external edit.

**Reproduction:** a fresh fake Roblox data folder starts with frame cap 240. Apply sets 30 and records 240. The test temporarily moves the XML aside and places a directory at its path to force a deterministic read error. Revert returns success and deletes the record. Put the exact modified XML back and retry: the cap remains 30 because its recovery information is gone. All operations were confined to the fixture. The directory substitution is fault injection for the read-error path, not a claim that Roblox normally performs that substitution.

**Expected versus actual:** an I/O failure should preserve the recovery record and report incomplete restoration. Actual behavior permanently loses the ability to restore the original value automatically. Temporary access denial or file unavailability is the practical failure class.

**Fix and side effects:** distinguish missing/replaced data from unreadable data, propagate errors, and delete recovery state only after each entry is restored or explicitly reconciled as a newer choice. Keep per-entry recovery progress when some restores succeed. This can leave a pending-recovery warning after a session; coordinate it with B01's recovery UI rather than retrying destructive writes blindly.

### B13: Concurrent FX INI saves can fail and corrupt the resulting file

**Cause:** `PSFXIni::save_file` uses one destination-derived `.partial` file and releases all runtime state locking before I/O. Independent global-queue jobs such as stage changes and remembered frame updates can save the same config concurrently. Writers can truncate/write the same inode and race its rename. Several callers ignore the return value.

**Reproduction:** the isolated C++ harness links the unchanged `PSFXIni.cpp` from the current snapshot. Two threads start behind a barrier, each saving a distinct complete INI to one path. Across 100 pairs this run produced 95 failed saves; one final file's parsed value matched neither writer. The payloads were 50,000 and 10,000 characters to expose overlapping writes. This confirms the writer's behavior under permitted concurrency; it does not measure how often ordinary interactive use overlaps those callers.

**Expected versus actual:** concurrent persistence should produce complete files in a defined update order, or an explicit handled failure. Actual results include failed renames and mixed/trailing content. A state mutex that protects snapshot construction does not protect these later saves.

**Fix and side effects:** serialize persistence per destination, assign ordered revisions, use unique temporary paths, and surface failures. Unique names prevent shared-inode corruption but alone allow older snapshots to replace newer ones. Flush or explicitly preserve pending saves at shutdown; avoid introducing file I/O under the render-state mutex. Tests should assert complete output and latest-revision persistence under overlap.

### B14: Equivalent arithmetic macro definitions change Real distances output

**Cause:** `definition_number` strips parentheses/whitespace and calls `strtof`; it accepts a plain numeric token only. A valid ReShade expression such as `(250*2)` therefore falls back to 1000 in the runtime's depth encoder, while the effect compiler evaluates it as 500. The encoder and shader use different far planes. This affects the optional Real distances mode; raw-depth mode does not need this inverse conversion.

**Reproduction and control:** first run the unchanged current `prismshade_fx_runtime_check` with the safe `Audit@Audit.fx` fixture: all 92 controls pass. In an isolated copy of the test runner, change only its per-effect preset definition from `RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=500.0` to `RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=(250*2)`. Link against the same runtime/library objects and run with Metal validation. The 12-, 150- and 400-stud checks fail; the unchanged numeric and raw-depth cases pass. Three failures are recorded in `out/audit-2/fx-expression.log`. The test visualizes ratios through a clamped color encoding, so its displayed 0.9 limit must not be interpreted as an exact maximum distance error.

**Expected versus actual:** mathematically equivalent accepted shader definitions should produce the same depth conversion. The effect compiles, but the runtime silently substitutes a different constant and produces wrong distances.

**Fix and side effects:** obtain the resolved numeric constants through the same preprocessing/constant-expression semantics used for the shader. If a conversion input cannot be resolved, mark conversion unavailable and give an actionable diagnostic instead of guessing. Add arithmetic, aliases, suffixes, parentheses and default-definition controls. Do not change the preset's macro or upstream ReShade semantics; preserving raw-depth behavior and accurate per-effect cache keys is essential.

## 3. Potential Bugs

These six items remain unconfirmed. Earlier P01 and P07 were promoted to confirmed B13 and B14; their IDs remain retired for traceability. Priorities below are provisional.

| ID / severity | Source and suspected mechanism | Scenario; expected versus possible actual | Evidence needed, fix direction and side effects |
| --- | --- | --- | --- |
| P02 / Medium | `engine/renderpass/PSRenderPass.mm:249`, `:274`, `:291` | New depth resolve texture is published before its private-queue prime/verify finishes. Concurrent encoding could use it while priming; expected resource readiness is not explicit. | Instrument two callers during resize and inspect cross-queue ordering. Publish after readiness or provide explicit synchronization; preserve the verified Max resolve behavior. A fix can change resize latency. |
| P03 / Medium | `engine/shader/PSSSR.metal:565`, `:576` | History and metadata use current UV, without camera reprojection. Camera motion may retain unrelated surfaces despite depth/normal rejection. | Fresh host history run left 230 values outside its comparison tolerance after 60 frames; that diagnostic is not a failing assertion. Capture camera translation/rotation and moving-object controls to establish visible impact. Shared validated camera reprojection plus conservative rejection is the direction; may reduce stability when valid history is scarce. |
| P04 / Medium | `engine/reshade/PSFXImage.cpp:250`, `:269`, `:289` | The generic preflight does not establish DDS dimensions; the DDS-specific decoder is called before the final texel cap. An oversized source may allocate excessively before rejection. | Use a bounded allocator/subprocess with crafted DDS headers, never allocate unbounded memory in Roblox. Validate dimensions/depth/byte products before decoding. Some malformed or unusually large textures will be rejected earlier. No memory corruption was established. |
| P05 / Medium | `engine/reshade/PSFXRuntime.mm:1112` | Exit waits only about three seconds for compiler jobs; an unusually slow job could continue into static destruction. | Controlled delayed compiler job plus sanitizer-enabled host shutdown test. Give shared compiler lifetime a coherent shutdown policy or avoid destroying state still in use. Full joins can increase exit time, so define a bound safely. |
| P06 / Medium | `engine/diagnostics/PSDiagnostics.mm:23` | Predictable shared `/tmp` paths are opened with append `fopen`. Existing symlinks or cross-account ownership may redirect output or deny logging. | Verify actual macOS permissions and protections with isolated paths/accounts. Use a private per-account/session directory and no-follow file creation. CLI consumers and support tools must migrate with it. No cross-account exploitation was attempted. |
| P08 / Low | `launcher/src-tauri/src/discord_presence.rs:18`, presence synchronization below `:100` | A previously shown activity may not reconnect after Discord restarts without a game change. Expected presence should return; a cached shown state can prevent another send. | Test disconnect/reconnect once an application ID is configured. Recheck connection health with bounded reconnects. Currently dormant because the ID is empty; do not prioritize as an active shipped failure. |

The new saved-settings XML editor intentionally targets Roblox's observed serialization. Attribute/order/format changes and a competing Roblox writer deserve fixture and integration coverage before treating it as a general XML editor. B12 establishes a recovery failure under an injected file-read error. Normal documented Roblox XML output passed the existing tests. Similarly, lack of offscreen geometry is an inherent screen-space limitation, not itself a depth bug.

## 4. Security and Privacy

- **Recovery and filesystem boundaries:** B01, B04 and B12 are concrete recovery/filesystem findings. Session records contain paths and originals; restoration should validate their schema, version and path scope before writes. All elevated preparation must remain limited to the documented client preparation scope. Re-signing/loading for this graphics project is an intended engineering workflow, not by itself a vulnerability.
- **Webview-to-native boundary:** custom Tauri commands can reach file operations and launch preparation. The small plugin capability list does not prove that custom commands are independently restricted. Tauri documents that registered custom commands are allowed by default unless constrained through the application manifest. Validate at every backend command and keep the webview on trusted local content. No frontend injection chain was found in this review. See [Tauri capabilities documentation](https://tauri.app/security/capabilities/).
- **Shader/texture trust:** compiler guards and decode limits are valuable, but imported FX remains native CPU parsing plus GPU execution. A user-supplied loop can still stall a GPU; do not claim an isolation sandbox. B10 and P04 address practical containment/recovery weaknesses. Preserve upstream shader semantics while handling faults around execution.
- **Secrets:** a limited scan of tracked text for private-key headers and common credential formats found no matches. This was not an exhaustive entropy scan, history scan, or credential audit of ignored local files. No secret values were printed or copied into this report.
- **Dependencies:** `npm audit --json` reported zero known advisories in its 105-dependency inventory. The fresh `npm outdated --json` also reports updates for `@tauri-apps/api` (2.11.1 to 2.12.0), `@tauri-apps/cli` (2.11.5 to 2.12.0), `@tauri-apps/plugin-dialog` (2.7.3 to 2.8.0), `three` (0.180.0 to 0.186.1) and `@types/three` (0.180.0 to 0.186.0); being behind is not evidence of a vulnerability. Review release notes and test compatible Rust/JavaScript plugin versions; update Three and its types together after rendering checks. `cargo-audit` was unavailable, so Rust lockfile advisories were not cleared. Vendored ReShade, SPIRV-Cross, ImGui and stb need a periodic provenance/patch/advisory review; present licenses and patch records are a useful starting point.
- **Diagnostic privacy:** paths, game/session information and shader/preset names can appear in logs. Support export should preview/redact personal paths and bound output size. Optional Discord communicates game/preset activity by design; retain explicit opt-in and accurately show that it is unavailable until configured. No independent analytics/authentication backend was identified.
- **Release integrity:** runtime metadata/checksums should be verified when staging and before launch, with clear version/architecture/minimum-OS errors. A displayed manifest hash alone is not a verification gate. Signed update delivery, if introduced, needs an explicit design; there is no reason to add an updater service merely to satisfy this audit.

## 5. Performance and Reliability

The existing background FX translation, pooled resources, frame permutation caches and once-per-present guards are useful foundations. No universal FPS or memory claim can be made from this audit's host controls.

| Concern | Evidence / impact | Practical action |
| --- | --- | --- |
| Geometry correctness before tuning | B07 and incomplete camera contract affect multiple effects | Correct shared dimensions/projection first; avoid per-effect guessed camera models. |
| Resize synchronization | `PSRenderPass.mm:274`, `:291` waits twice for private GPU work on fresh resolve resources | Measure resize/frame-time spikes; retain positive depth controls while moving readiness off the critical path safely. Resolve P02 before optimizing. |
| First-use pipeline work | Built-in pipeline creation and new FX permutations can cause work on first use; timing was not freshly measured | Record cold/warm activation latency and main/render thread time. Warm only the necessary pipelines and show compile readiness clearly. |
| Compiler memory | Three FX workers request 64 MiB stacks each (`PSFXRuntime.mm:49`) | Measure committed memory/high-water usage on a large shader library. Reserved stack capacity is not equivalent to resident memory; do not claim a 192 MiB leak. |
| Diagnostics grow/read whole files | `diagnostics.rs:37` reads entire logs before presenting summaries; runtime logging appends | Use bounded tail reads, size/session rotation and stable failure IDs. Avoid repeated full-file allocation for long sessions. |
| Launcher decorative rendering | New `motionBlur.ts` can render up to eight temporal samples with a 4x multisampled half-float target; `LogoStage.tsx` holds drawing while hidden/reduced-motion/settled during play | Measure launcher GPU/power use at Retina sizes; cap or disable blur under pressure. Honor existing pause behavior. Do not remove genuine 3D solely because it adds draws. |
| Waves lifecycle | B09 invalidates rendering on appearance changes | Fix lifetime first, then verify hidden/reduced-motion behavior and resource release. |
| Restoration visibility | Several restore callers discard errors; ADR 0008 also documents launcher-exit recovery gaps | Persist/display pending recovery status and make the next safe startup repair explicit. Do not promise that a Dock launch is vanilla while unresolved changes remain. |
| Temporal persistence | Host control: flare settled after 8 frames, god rays after 33; SSR retained 230 differing values after 60 | Define effect-specific visual/numeric limits and turn meaningful history diagnostics into assertions. Camera/motion tests remain necessary. |

## 6. Real-World Feature Improvements

Effort is relative: S is a localized change, M spans a subsystem and regression tests, L spans multiple boundaries and live verification. These are not delivery commitments.

| Improvement | Practical benefit | Complexity | Worth doing? |
| --- | --- | --- | --- |
| Recovery-needed screen with preserved backup location, retry and diagnostic export | Makes B01/restore failures recoverable without Terminal or silent data loss | M | Yes, before broad distribution |
| Preflight that checks runtime hash, architecture, OS floor and client readiness | Explains why Play cannot work before changing files or starting a failing session | M | Yes, release prerequisite |
| Supported-system matrix in launcher/help and packaging checks | Prevents macOS/Apple-chip support being inferred from one successful host | S documentation, M verification | Yes |
| Settings write state and per-backend transaction ordering | Prevents disappearing choices and misleading saved UI | M | Yes, alongside B03 |
| Clear shader status: queued, compiling, ready, disabled after fault, unavailable depth | Gives actionable reasons for missing effects | M, building on existing diagnostics | Yes; avoid exposing implementation jargon without an action |
| Preset depth-mode explanation beside Real distances | Prevents Windows presets being interpreted in different units without understanding why | S | Yes; preserve ADR 0010 default and preset choice |
| Bounded, redacted support bundle with version/hardware/frame state | Helps the devs reproduce issues without requesting entire private logs | M | Yes |
| Keyboard, focus, VoiceOver, contrast, reduced-motion and larger-text pass | Makes launcher tasks usable beyond pointer-only workflows | M | Yes before public release; failures were not asserted without testing |
| Import validation with exact rejected file/reason and recoverable preview | Reduces support load for malformed mods/fonts/textures | M | Yes, extend current checks rather than add a new asset framework |
| Automatic updates/community services | Potential convenience but adds signing, rollback, network and trust requirements | L | Defer until installation/recovery/release compatibility are reliable |

## 7. Architecture and Maintainability

The current loader/runtime separation, generic parameter API, ordered render coordinator and independent effect modules should remain. The append-only 476-float/1904-byte `PSParams` contract and CPU/Metal parity are particularly important; none of these findings calls for reordering it.

The desired PrismBridge/PrismRenderCore split is still a direction rather than a completely implemented boundary. Hooks retain scene topology, resource coordination and present concerns; the coordinator retains several effects. Extract only after executable controls establish current ordering and ownership. Use generic immutable frame data for camera validity, viewport, render scale, depth age and projection; avoid adding more unrelated globals to carry these values.

ADR 0010's raw-depth default and opt-in distance conversion are intentional compatibility decisions. The near-plane observation in the playbook is evidence for that tested setup, not complete per-frame camera extraction. The far plane remains unmeasured. Expose invalid/unknown camera state and keep artistic overrides distinct from authoritative geometry.

Persistence has duplicated ad hoc transaction patterns across Rust settings, session records and C++ INI saves. A small, well-tested atomic-file utility plus subsystem-level transaction ordering is justified. A new storage service or database is not. Model recovery state explicitly instead of treating parse errors as absence.

Current documentation is detailed, but the older revamp plan's “production foundation complete” status is narrower than broad production readiness. Preserve its historical evidence and clarify remaining acceptance gates rather than rewriting historical ADRs. In particular, the plan still mentions adding offscreen tests although host GPU checks now exist. Keep the active source map, supported OS claims and actual CI coverage synchronized.

Vendor changes should stay small and documented in patch/provenance files. Upgrade parsing/translation components with representative FX semantics controls; do not silently change ReShade semantics to make one effect pass. No separate Quality/Performance renderer or broad framework replacement is warranted.

## 8. Testing Gaps and Validation Record

### Checks actually performed in the second audit

Host: Apple M2 Pro, arm64, macOS 27.0 build 26A428. All fresh logs, fixtures, the source snapshot and the progress checklist are under ignored `out/audit-2/`. `inventory.json` records a SHA-256 for each of the 463 tracked paths. Git HEAD remained `95bc767` and the tracked application diff stayed empty. Application source was not edited.

| Check | Fresh result | Evidence and limit |
| --- | --- | --- |
| `PS_PROFILE=strict ./tools/psdev verify` | Passed 5/5 CTests and repository checks | `out/audit-2/strict-verify.log`; compiler warnings, Metal syntax, shell syntax and repository checks, not a dedicated static-analyzer campaign |
| `./tools/psdev launcher test` | Passed TypeScript, Vite production build, 86 Rust tests | `out/audit-2/launcher-test.log`; no native UI integration claim |
| Current `prismshade_effect_check --history` with Metal validation | Finite-output controls passed; histories reported | `out/audit-2/effect-history.log`; SSR still has 230 differing values after 60 frames, not a visual-quality pass |
| Current `prismshade_fx_semantics_check` with Metal validation | Passed 66/66 checks | `out/audit-2/fx-semantics.log` |
| Current `prismshade_fx_runtime_check` with safe `Audit@Audit.fx` | Passed all 92 controls | `out/audit-2/fx-runtime.log`; current raw/decode depth, resize, stage switches, concurrent technique changes, preset switches, reload and normal guard lifecycle; synthetic host only |
| Arithmetic-definition variant of the same runtime runner | Three known-distance checks failed | `out/audit-2/fx-expression.log`; expected failing reproduction of B14, with the unchanged runner as positive control |
| Fresh Rust fixture harness importing snapshot modules | Five defect reproductions confirmed | B01/B03/B04/B05/B12; `out/audit-2/repro/audit.rs`, `out/audit-2/repros.log` |
| C++ INI concurrent writer harness | 95 save errors; one mixed result in 100 pairs | B13; `out/audit-2/ini_race.cpp`, `out/audit-2/ini-race.log` |
| Fresh production-browser storage/Waves checks | B08 and B09 reproduced again | `out/audit-2/browser-results.json`; isolated origin port 1444; injected storage removed afterward |
| Artifact deployment metadata | Runtime minimum 27.0; launcher declaration 14.0 | `out/audit-2/runtime-platform.txt` |
| Fresh npm audit/outdated | Zero reported advisories; five packages with newer versions | `out/audit-2/npm-audit.json`, `out/audit-2/npm-outdated.json`; details in section 4 |
| Fresh limited tracked-text secret scan | No matches | `out/audit-2/secret-scan.json`; key headers and common token patterns, not exhaustive |
| Rust advisory scan | Unavailable | `cargo-audit` is not installed; no claim of Rust dependency clearance |

The launcher test wrapper only stages a runtime when its manifest is absent. This checkout's staged manifest still identifies `17acf8a8a5dc`; that staged dylib was not the runtime under the fresh native host tests, which link the current `out/strict` build. A passing launcher unit test is therefore not evidence that its staged bundle is current. The actual `launcher build` command stages afresh. A packaged installation was not tested.

The temporary Rust/C++ defect tests assert observed bad behavior; their successful exit means the reproduction worked. The arithmetic GPU variant intentionally exits with test failures. All filesystem mutations used fake app/data directories. No live Roblox preparation, signing, launch, account data or deployment was touched. The ordinary runtime runner isolates its own support directory, and the optional GPU fault mode was not enabled.

For B14, the isolated runner source is `out/audit-2/RuntimeExpressionCheck.mm`: it differs from the tracked test runner by one far-plane definition. It is compiled with the current test target's flags and linked with the same runtime and library objects. Run the ordinary runner first, then that variant, each with `--effects <absolute path to out/audit-2/effects> --technique Audit@Audit.fx --timeout 30` and Metal validation enabled. Logs and fixtures are local ignored evidence; the reproduction descriptions in this report remain usable without committing generated artifacts.

### Prior findings revalidation

All eleven previous confirmed findings remain present. B01/B03/B04/B05 were reproduced using the fresh source export; B08/B09 were reproduced in the newly built frontend; B02 was checked against the fresh runtime artifact. B06/B07/B10/B11 remain source-confirmed at the current revision, with the same explicitly stated live/failure-injection limits. B12 is new to this pass. B13 and B14 promote earlier potential findings P01 and P07 after isolated reproduction. No previous finding was silently dropped or presented as fixed.

### Regression and release gaps

| Priority | Missing control | Acceptance criterion |
| --- | --- | --- |
| P0 | Corrupt/unreadable/version-unknown recovery record and unreadable restoration targets | Originals and record remain recoverable; explicit error; another apply cannot discard them |
| P1 | Concurrent launcher settings and FX INI saves | Both changes persist, no shared staging collision, latest response wins |
| P1 | Minimum OS/package verification | Every bundled component meets declared floor and launches on that floor |
| P1 | Symlink/traversal destinations and modified recovery records | No write escapes the permitted roots; originals remain intact |
| P1 | Interleaved process logs | Only the exact launched session's controls can produce ready status |
| P1 | Malformed browser storage and WebGL appearance transitions | Launcher renders a usable fallback; Waves survives theme/accent/StrictMode cycles |
| P1 | Crash-guard open/short-write/sync/rename failure | State never claims durable protection after failure; renderer remains responsive |
| P1 | Physical drawables below one million pixels and non-64-multiple targets | Effects run at the correct boundary with correct aspect; Roblox UI ordering preserved |
| P2 | Camera movement, moving objects, stale depth/history, MSAA and render-scale transitions | Conservative invalidation and verified geometry; no invented camera truth |
| P1 | FX depth macros with arithmetic expressions and aliases | Equivalent numeric and expression definitions pass identical known-distance controls |
| P2 | Unusual DDS headers and slow shutdown jobs | Bounded behavior under isolated host tests |
| P2 | Native launcher accessibility and error recovery | Keyboard/VoiceOver paths and readable actionable errors verified in WKWebView |

CI currently runs only the strict verification command (`.github/workflows/ci.yml`). It does not run the launcher test command or standalone GPU semantics/history checks. Add launcher checks and suitable deterministic host GPU controls where the runner supports them. Keep live-client and hardware coverage explicitly separate. This audit did not run new ASan/UBSan/TSan or static-analyzer campaigns, build a fresh distributable DMG, validate an installed release, or test M1/M3/M4 and 60/120/165 Hz combinations.

## 9. Prioritized Implementation Roadmap

| Priority | Work | Relative effort | Dependencies and completion gate |
| --- | --- | --- | --- |
| P0 | B01/B12: preserve recovery data and surface failed restoration | M | First: define invalid/pending recovery states. Gate on fault-controlled restoration tests before more session features ship. |
| P0 | B02: align advertised/build/package OS compatibility | M | Select the supported floor; inspect final artifacts and test oldest supported OS before distributing the next package. |
| P1 | B03/B13: serialize launcher and FX settings transactions | M | Add concurrency controls before extending settings UI; test cross-page and chosen multi-instance policy. |
| P1 | B04: constrain destination and recovery paths | M | Coordinate with B01 record validation; include symlink and traversal fixtures without touching real client files. |
| P1 | B05: identify all runtime positive controls by session | S-M | Change emitter, CLI and launcher together; test mixed logs and older runtime error handling. |
| P1 | B08/B09: launcher startup and Waves lifecycle | S each | Add focused browser controls, then confirm in native WKWebView. Independent of renderer work. |
| P1 | B10: reliable crash-guard persistence | M | Fault injection first; keep storage I/O off frame-critical work. |
| P1 | B06/B07: small-window topology and geometry dimensions | M each | Require scene/UI positive controls and non-aligned-resolution tests; preserve ABI and effect order. |
| P1 | B14: resolve depth macro constants consistently | M | Preserve raw-depth behavior; numeric and expression GPU controls must agree before shipping Real distances. |
| P1 | B11 and launcher CI inclusion | S | Parser regression fixture; run launcher typecheck/build/tests in CI. |
| P2 | Resolve P02/P04/P05 with bounded reproductions | M each | Confirm before changing concurrency/decoder behavior; use host fixtures/sanitizers. |
| P2 | Validated camera/frame contract and temporal reprojection | L, staged | Extract observed camera/projection first, then shared geometry, then histories. Preserve raw-depth preset compatibility. |
| P2 | Support bundle, recovery UX, accessibility and performance budgets | M per slice | Use actual failure fields; measure cold/warm/resize/rendering behavior on representative systems. |
| P2 | Rust/vendor advisory review and packaged clean-install matrix | M | Record exact versions/patches and sign-off evidence; do not equate an npm audit with overall security. |
| P3 | Continue coordinator/hook decomposition and stale-document cleanup | M, incremental | Move one ownership boundary at a time after its controls exist; no visual retuning mixed into extraction. |
| P3 | Activate optional Discord/community/updater features | M-L | Only after lifecycle, privacy, reconnect and delivery requirements are specified and verified. |

P0 means immediate attention before further distribution, not that a Critical exploit was found. Each implementation should remain a small coherent change with its own positive controls. Keep uncertain findings uncertain until their proposed reproduction supplies evidence.
