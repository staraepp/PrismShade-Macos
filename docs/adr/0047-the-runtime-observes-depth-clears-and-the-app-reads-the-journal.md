# ADR 0047: The runtime observes depth clears and the games app reads the journal

Status: accepted

Date: 2026-10-10

## Context

The runtime has a game profile for Roblox and The Sims 4 and a generic profile for every other
game. The generic profile accepts no scene pass, so a game without a profile gets colour effects
on the presented image and no depth, and the depth encoding of a game nobody has measured is
unknown. The games app also had no way to show what happened in the last session, so a game
that loaded but drew nothing looked the same as one that worked.

The Roblox client's journal (ADR 0023) already records a session for any process the runtime
loads into.

## Decision

- `engine/gameprofile/PSDepthConvention.{h,cpp}` is a pure tally of how a game clears depth. A
  clear to 0.0 counts toward reversed-Z, a clear to 1.0 toward the standard encoding, and
  anything else is counted apart. The verdict needs 30 clears and nine in ten on one side, and
  stays unknown otherwise.
- The render-pass hook counts the clears of every colour pass of at least 250,000 pixels that
  clears depth. The heartbeat writes `depth_clears=<verdict>(zero=,one=,other=)` into the
  journal. Nothing reads the verdict yet. It is observation, so the devs can compare it with a
  game's real encoding before any effect trusts it.
- The games app reads the newest journal for a game by its process name through a new
  `game_session` command and shows a Last session card: GPU, profile, frames presented and
  graded, the depth attachment, the depth clears and the reasons effects were bypassed. It
  states observed facts only. A journal with no end line is described as "still running, crashed
  or force-quit", never as a crash.
- The game loader appends its dylib to `DYLD_INSERT_LIBRARIES` instead of replacing the
  variable, and its re-sign pass signs every Mach-O file found by its header, deepest first,
  instead of only files in known folders and with known extensions.
- The inspector names more anti-cheat systems (PunkBuster, FACEIT, Ricochet, GameGuard) and treats
  any file that calls itself an anti-cheat as one. Anti-cheat still blocks loading.

## Consequences

- A depth-clear verdict for The Sims 4 and Roblox Studio will exist after the next run of each,
  and ADR work on using it comes after that. The compare function is not observed, because that
  needs a hook on the encoder.
- A pass that clears depth but is not the scene (a reflection probe, a large offscreen pass) is
  counted. The nine-in-ten rule is the guard, and a game that mixes encodings stays unknown.
- Studio was re-signed only as a scratch copy outside `/Applications` and was never launched.
- The re-sign pass changed from a name filter to a header check. It was tried on a toy app with
  a helper tool outside `Contents/MacOS` and on a scratch copy of Roblox Studio, and both passed
  `codesign --verify --deep --strict`. It has not been tried on a game that uses nested
  frameworks with symlinked versions beyond that copy.
- Research behind these choices is in `docs/CROSS-GAME-RESEARCH.md`.
