# ADR 0004: A Tauri launcher app over the loader contract

Status: accepted

Date: 2026-09-25

The devs asked for a launcher that is user-friendly, highly customizable, and built with
Electron or something like it. They chose, on 2026-09-25:

- Tauri with React and TypeScript, in `launcher/` in this repository;
- a Play button as the only way to start Roblox, and no automatic launch when the app opens;
- Roblox prepared in place: check the installed Roblox, re-sign it only when it is not ready,
  then launch it with the runtime;
- the window hidden to the menu bar after Play;
- clear failures that explain what happened, link to what fixes it, and offer Check again;
- unsigned builds on a disk image for testers;
- one small pull request per feature: Play and status first, then presets, diagnostics,
  Roblox tweaks, Discord Rich Presence, and launcher themes separate from the overlay's.

## Decision

The launcher is a Tauri 2 app. Its Rust side owns processes, files, and the menu bar, and its
React interface owns the wording. Tauri uses the system WebKit, so the app stays small and
gets a native window and menu bar item without extra layers. The interface is modelled on
the devs' earlier Electron launcher in `prism-shade-high-performance`: a sidebar of pages
and settings-style rows.

The launcher reaches Roblox only through the loader contract (`build/loaders/README.md`).
It bundles `build/loaders/` and runs `select.sh`, then the selected loader's `status`,
`prepare`, and `launch`, exactly as `tools/psdev` does. A new loader therefore needs no
launcher change, and the launcher never re-signs, inserts, or patches anything itself.

A launch counts as successful only when the runtime's own positive controls appear for the
launched PID: the load banner, then the layer-hook control. Each failure is reported as the
state that was observed, with the loader output or the tail of Roblox's output attached. The
blueprint's product-layer rule, that the launcher reports renderer failures accurately and
never as a generic "injection failed", is met by construction.

The bundled runtime is copied to `~/Library/Application Support/PrismShade/Runtime` before
each launch, through a temporary file and a rename. Roblox then always loads the runtime from
one path, wherever the app was opened from, and a running Roblox keeps the file it mapped.

## Consequences

- Launcher builds need Node.js and Rust. Runtime builds and `tools/psdev verify` do not, and
  the launcher has its own `tools/psdev launcher test`.
- The bundle carries a runtime verified with the strict profile, and its build identity.
- Unsigned test builds depend on macOS allowing the app twice: Open Anyway at first launch,
  and App Management before the first re-sign of Roblox.
- A Roblox started by the launcher is its child for macOS privacy prompts, so the launcher
  declares microphone and camera purposes for Roblox's voice chat and camera features.
