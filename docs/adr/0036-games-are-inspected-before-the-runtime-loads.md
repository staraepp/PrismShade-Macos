# ADR 0036: Games are inspected before the runtime loads

Status: accepted

Date: 2026-10-09

## Context

The devs want PrismShade to work on games other than Roblox, starting with single-player
Metal games on macOS. The Sims 4 copy proved the runtime can load into another game, but it
also showed that how the runtime gets in depends on the game's code signature: the Sims 4 is
ad-hoc signed with `get-task-allow`, so `DYLD_INSERT_LIBRARIES` works for the first process
and a debugger can attach to the process the EA app starts after the hand-over (ADR 0013 in
that copy). A game signed by its developer with the hardened runtime drops inserted libraries,
and a Mac App Store app cannot be loaded into at all. Re-signing replaces the developer's
signature and can break updates, store checks and saved logins.

## Decision

- Before PrismShade acts on a game it inspects the bundle read-only. It never launches the game
  or edits it. The inspection reads the code signature (`codesign`), the entitlements, the
  Mach-O architectures, the libraries the binaries link (`otool -L`), file names inside the
  bundle, the Mac App Store receipt and the quarantine flag.
- The inspection reports a verdict (`ready`, `caution`, `blocked`), how the runtime would get
  in (`dyldInsert`, `debuggerAttach`, `resignThenInsert`, `resignThenAttach`, `unavailable`)
  and a list of plain-language warnings, each with a severity and a stable code.
- A game that is ad-hoc signed is reported as such. A game that is not says so ("this game
  isn't ad-hoc signed, so proceed with caution") and names why.
- Re-signing is never silent. Any warning that depends on re-signing is marked
  `requiresConfirmation`, and the launcher must not change the game until the player agrees.
- Anti-cheat clues, Mac App Store apps and macOS system apps are blocked. PrismShade does not
  add anything meant to hide itself from such systems. Every report also states that PrismShade
  is for single-player games.
- What the inspection finds are clues. A library a game links is not proof it draws with it,
  and a missing clue does not prove absence. The report says "appears" and "looks like" and
  never reports a depth convention it has not measured. Without a game profile only colour
  effects are expected to work.
- The inspector lives in the launcher (`game_inspect.rs`), is exposed as the `inspect_game`
  command, and runs from the command line as `tools/psdev game inspect <Game.app>`.

## Consequences

- The Roblox flow is unchanged. The inspector does not decide how Roblox loads.
- The delivery names describe a plan; only `dyldInsert` for Roblox and the debugger attach for
  the Sims 4 have been run, in separate copies of the project. Neither is verified through this
  inspector yet.
- Tested against the apps on the devs' Mac: Roblox and the Sims 4 (ad-hoc), Blender and
  Discord (developer signed, hardened). No Unity, Unreal, Steam, MoltenVK or Wine game was
  available, so those clue rules are covered by unit tests only.
- The generic `game` loader (`build/loaders/game/loader.sh`) follows the report's delivery. It
  ran against a toy app (`dyldInsert`) and against the Sims 4 (`debuggerAttach`, runtime loaded
  and drawing colour effects). Depth effects there have no depth yet.
- A later step adds game profiles for pass roles and depth.
