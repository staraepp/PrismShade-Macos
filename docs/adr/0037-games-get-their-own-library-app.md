# ADR 0037: Games get their own library app

Status: accepted

Date: 2026-10-09

## Context

ADR 0036 made it possible to inspect and load into games other than Roblox. The devs want the
way to use it to feel like a game library, not like the Roblox launcher: a list of games, a
page per game and a Play button. They also want it to be its own product. The Roblox launcher
stays what it is, a one-purpose app for one game.

## Decision

- PrismShade Games is a separate app in `games/`: a Tauri 2 shell in Rust (`games/src-tauri/`)
  around a React and TypeScript interface (`games/src/`), with its own bundle name, identifier
  (`io.github.prism-shader.prismshade-games`), window and look. It is built by
  `tools/psdev games {dev|test|build}` and its build products stay under `out/games`.
- It shares the core instead of copying it. `games/src-tauri` depends on the launcher crate as a
  library for the inspector (`game_inspect.rs`), the game launch flow (`game_launch.rs`), the
  runtime staging, the Mach-O checks, the launch log and the controls banner reader. The
  bundle carries the same runtime and the same loaders as the launcher. The Roblox launcher gets
  no Games page.
- The library is the devs' own list. Games come from a scan of `/Applications`, `~/Applications`,
  the Steam library and the Epic Games folder, and from any app the devs pick by hand. A scan
  only lists candidates; nothing is added until the devs choose it. Tiles use the app's own
  icon, and the tint of a tile or banner comes from that icon's dominant colour.
- Each game page shows the inspector's verdict, how the runtime would load, the warnings and
  the facts behind them. Play never changes a game's signature on its own. When the report
  needs a re-sign, the page asks first, in words, and only the confirmed choice sets
  `PS_CONFIRM_RESIGN` for the loader. Blocked games cannot be played.
- A game that a store launcher hands over to (the EA app) keeps the name of the hand-over
  environment variable in its library entry. Only the name is stored, and only plain identifier
  names are accepted.
- The library file is `~/Library/Application Support/PrismShade Games/Library.json`, written
  through a temporary file and a rename. Icon PNGs are cached under
  `~/Library/Caches/PrismShade Games/Icons`.
- The app answers `--json <game.app>` before it starts a window, so the generic game loader can
  use this binary as its inspector.

## Consequences

- The two apps share the staged runtime folder (`Application Support/PrismShade/Runtime`) and the
  launch log, because both resolve their paths through the same code. Two of them starting a
  game at once is not guarded against yet.
- A game's settings are kept apart by the runtime's game profile (`PrismShade/games/<name>`),
  not by the app. Roblox keeps its top-level folder. LUTs and the Shaders folder are shared.
- The interface was checked in a browser preview with mocked commands. The launch flow in
  `game_launch.rs` has not been run against a real game from this app, and the app icon was a
  placeholder copy of the launcher's (ADR 0038 replaces it).
