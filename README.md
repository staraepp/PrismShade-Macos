<div align="center">

<img src="docs/assets/logo.png" alt="PrismShade logo" width="128" height="128">

<h1>PrismShade</h1>

<p><b>Real-time Metal post-processing for Roblox on macOS</b></p>

<p>
   <img alt="Platform: macOS 14+" src="https://img.shields.io/badge/platform-macOS%2014%2B-1b2f7a?style=for-the-badge&logo=apple&logoColor=white">
   <img alt="Apple silicon and Intel" src="https://img.shields.io/badge/Apple%20silicon%20%2B%20Intel-universal-3a5bb4?style=for-the-badge">
   <img alt="Renderer: Metal" src="https://img.shields.io/badge/renderer-Metal-7aa2ff?style=for-the-badge">
   <img alt="Licence: GPL-3.0" src="https://img.shields.io/badge/licence-GPL--3.0-b58cff?style=for-the-badge">
</p>

<p>
   <a href="https://discord.gg/prismshade"><b>Discord</b></a> &nbsp;|&nbsp;
   <a href="#what-you-get">Features</a> &nbsp;|&nbsp;
   <a href="#how-it-works">How it works</a> &nbsp;|&nbsp;
   <a href="#build-from-source">Build</a> &nbsp;|&nbsp;
   <a href="docs/PLAYBOOK.md">Docs</a>
</p>

</div>

---

PrismShade adds real-time post-processing to Roblox on macOS. It draws with Metal and runs
ReShade FX effects, so color grading, bloom, ambient occlusion, depth of field, screen-space
reflections, sharpening and debanding work in game. An optional, default-off neural lighting
experiment runs the embedded trained checkpoint natively on Metal. It changes graphics only. It
does not change gameplay, run scripts, or try to hide from Roblox or its integrity checks.

Created and maintained by the people at [discord.gg/prismshade](https://discord.gg/prismshade).

## What you get

<table>
   <tr>
      <td width="33%" valign="top">
         <h3>ReShade FX on Metal</h3>
         Bloom, ambient occlusion, depth of field, screen-space reflections, sharpening, debanding and
         color grading, from your own ReShade effect files.
      </td>
      <td width="33%" valign="top">
         <h3>In-game overlay</h3>
         Press <code>F8</code> to pick effects, tune settings, manage presets and read the log, without leaving the game.
      </td>
      <td width="33%" valign="top">
         <h3>Launcher</h3>
         A Tauri and React app that starts Roblox, imports effect packs and keeps your presets.
      </td>
   </tr>
   <tr>
      <td valign="top">
         <h3>Clips and editor</h3>
         Record color and depth, then render the same clip again with different effects.
      </td>
      <td valign="top">
         <h3>PrismShade Games</h3>
         A second app that loads PrismShade into other single-player Metal games.
      </td>
      <td valign="top">
         <h3>Neural lighting</h3>
         An opt-in, default-off experiment that runs a trained checkpoint on Metal.
      </td>
   </tr>
</table>

> [!NOTE]
> PrismShade loads only when Roblox starts through its own launcher or tooling, which inserts an
> ad-hoc-signed Metal library into a prepared client. An ordinary Roblox launch stays vanilla.

## How it works

<div align="center">
<img src="docs/assets/pipeline.svg" alt="Roblox renders a frame, PrismShade hooks it, runs effects, draws the overlay, and the frame is shown" width="100%">
</div>

The repository holds four products and their tools:

| Part | Where | What it is |
| --- | --- | --- |
| Runtime | `engine/` | A Metal library that hooks Roblox's command path and draws the effects. |
| Overlay | `ui/` | The in-game panel where players pick effects and change their settings. |
| Launcher | `launcher/` | The PrismShade app, built with Tauri and React, that starts Roblox. |
| Games | `games/` | PrismShade Games, a second app that loads PrismShade into other single-player Metal games. |

## Where to read next

- [docs/PLAYBOOK.md](docs/PLAYBOOK.md) is the source of truth for verified invariants and
  known rendering behavior.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) describes the current rendering design.
- [docs/OPERATIONS.md](docs/OPERATIONS.md) covers builds, signing, client preparation,
  launching, diagnostics and verification.
- [CONTRIBUTING.md](CONTRIBUTING.md) explains how to build, what the checks expect and how to send a change.
- [TODO.md](TODO.md) lists what is open, from known defects to pending verification.
- [docs/REFERENCES.md](docs/REFERENCES.md) lists the external sources PrismShade uses, with the
  status of each.
- `docs/adr/` holds the architecture decisions, and `docs/archive/` holds finished plans and
  historical notes.
- The [codebase audit and revamp plan](docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md) records
  completed work, measured improvements and the remaining structural backlog.

## Build from source

You need macOS 14 or newer on Apple silicon or Intel, Xcode with the Metal toolchain,
CMake 3.28 or newer, and Python 3 for the neural checkpoint generator. Dear ImGui is vendored.
The launcher and the Games app also need Node.js and Rust (through rustup). Builds and checks
target your Mac's own architecture, and the shipped runtime is universal (ADR 0022).

```bash
./tools/psdev build
./tools/psdev test
./tools/psdev verify
```

Build output goes under `out/<profile>/artifacts/`. The default development library is:

```text
out/development/artifacts/PrismShade.dylib
```

Set `PS_PROFILE` to pick a preset:
`development` (the default), `release`, `probe`, `strict`, `universal`, `x86_64`, `tsan` or
`asan`. Signing and client launching are separate from ordinary builds and tests. See
[docs/OPERATIONS.md](docs/OPERATIONS.md).

To stop Roblox, prepare the client if needed, build, launch through the loader and check the
result, run:

```bash
./tools/psdev run
```

`./tools/psdev dev-run` and `./build/dev-run.sh` do the same thing. The command defaults to
the strict profile. It passes only when the exact launched process loads the library,
installs the CAMetalLayer hook, stays up through a stability window and produces no Metal
validation errors. The overlay footer and `/tmp/prismshade_run.txt` show the loaded version,
Git revision, profile, artifact path and SHA-256.

Other commands:

- `./tools/psdev preview [page]` renders the overlay to a PNG without Roblox.
- `./tools/psdev launcher dev|test|build` works on the launcher.
- `./tools/psdev games dev|test|build` works on the Games app.

The `loader` and `game` commands, and the rest of each command's options, are in
[docs/OPERATIONS.md](docs/OPERATIONS.md).

Before a handoff, run the warning gate that CI also runs:

```bash
PS_PROFILE=strict ./tools/psdev verify
```

## Experimental neural lighting

`Neural lighting` is an opt-in Metal effect trained on one fixed procedural scene. It is not a
general Roblox relighter. The checkpoint is embedded and verified by SHA-256; no model download or
launcher setup is required. Roblox does not expose the model's true per-pixel roughness, metallic
or shadow map, so the effect uses visible assumptions and strict numeric range checks rather than
claiming ground truth.

To inspect it, launch through PrismShade, join a place, open the overlay with F8, switch to Advanced
view, then open Legacy > Neural lighting. Start with Correction or Before / neural split debug view.
The session log's `NEURAL` lines must show the model hash, target size and accepted/rejected/sky
counts; an all-black Accepted pixels view can also mean no measured camera, unusable depth or an
unavailable model. See [docs/OPERATIONS.md](docs/OPERATIONS.md#experimental-neural-lighting) for
launch probes and the live validation checklist.

## Runtime loaders

A loader decides how the library enters Roblox. `PS_LOADER` (default `dyld-insert`) selects the
delivery script under `build/loaders/<name>/` and the in-process entry that calls the stable
`ps_runtime_start`. [build/loaders/README.md](build/loaders/README.md) describes the contract
and the steps to swap or add a loader.

<details>
<summary><b>Source map</b></summary>

<br>

- `engine/api`: the stable generic capability API.
- `engine/runtime`: `ps_runtime_start`, the loader-independent composition root.
- `engine/loaders`: in-process loader entries selected by `PS_LOADER`.
- `engine/hooking`: finds the AGX command-buffer class at run time and intercepts layers,
  drawables, encoders and frames.
- `engine/hooks/scheduler`: matches and decodes ARM64 scheduler signatures.
- `engine/scenedetect`: scene-pass classification.
- `engine/params`: the append-only CPU parameter ABI and the named registry.
- `engine/config` and `engine/lut`: persistence and LUT services.
- `engine/render`: reusable Metal pipeline and resource infrastructure.
- `engine/effects`: feature-owned render lifecycles and pure color logic.
- `engine/neural`: the embedded trained checkpoint, native Metal inference, temporal history and
  adaptive quality policy for the optional fixed-scene lighting effect.
- `engine/renderpass`: the explicit coordinator for the remaining effects and the stable
  render facade.
- `engine/reshade`: the ReShade FX compiler and runtime.
- `engine/shader`: modular Metal sources and the shared composite binding manifest.
- `engine/geometry`: mesh capture and scene building for ray traced reflections.
- `engine/gameprofile`: pure logic for games other than Roblox, such as the depth-clear tally
  and the GPU watchdog.
- `engine/recording`: the recording folder format for the clip editor.
- `engine/diagnostics`: the asynchronous diagnostic sink.
- `ui/core`: UI infrastructure that owns no feature behavior, such as input capture, theme,
  interface preferences, fonts and Finder folder shortcuts.
- `ui/widgets`: translated ReShade widgets and the shared indexed parameter controls.
- `ui/panels`: independently owned feature panels and the static effect registry.
- `ui/pages`: the overlay pages (the simple and advanced Home, Legacy, Settings, Log and
  About), the recording controls and the preset manager.
- `ui/PSOverlay.mm`: the ImGui and Metal host, the overlay window and tabs, the Statistics
  page and the on-screen display.
- `tests`: host characterization and contract tests, the offscreen check of the built-in
  effects and the composite, and the ReShade FX host tools (the corpus check, the runtime
  check on synthetic frames and the fuzz tool). Their commands are in
  [docs/OPERATIONS.md](docs/OPERATIONS.md#reshade-fx).
- `launcher`: the PrismShade app (Tauri and React). It starts Roblox through the loader
  contract and records the game's sound for recordings. See
  [docs/OPERATIONS.md](docs/OPERATIONS.md#launcher).
- `games`: PrismShade Games, a separate library app (Tauri and React) that loads PrismShade
  into other single-player Metal games, built on the launcher's Rust core. See
  [docs/OPERATIONS.md](docs/OPERATIONS.md#prismshade-games-app).
- `tools/render`: `prismshade-render`, which renders frames captured in game with the same
  ReShade FX runtime for the launcher's clip editor. See
  [docs/OPERATIONS.md](docs/OPERATIONS.md#clip-renderer).
- `build`: client preparation, launch and loader delivery scripts.
- `third_party`: vendored sources and their licences. See
  [third_party/README.md](third_party/README.md).

Build output, generated files, compile databases and local assistant configuration are not
source and stay ignored.

</details>
