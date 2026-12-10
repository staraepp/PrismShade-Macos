# ADR 0058: Persistent mode keeps the runtime in a normally opened Roblox

Status: accepted

Date: 2026-10-16

## Context

Testers asked for a switch that does not "disinject": today Roblox loads PrismShade only when
the launcher starts it with `DYLD_INSERT_LIBRARIES`, so a Roblox opened from the Dock, from a
browser's Play button or after an update is vanilla. The devs agreed to the request on
2026-10-16 with one condition they stated themselves: a Roblox update breaks it, as an update
replaces the bundle, and the user fixes that in the launcher.

AGENTS.md, ARCHITECTURE.md and the loader contract each said that a normal Roblox launch
remains vanilla and that injection occurs only through explicit tooling, with the instruction
not to change that without an explicit architecture decision. This is that decision.

ADR 0004 keeps the launcher out of Roblox's files: it reaches Roblox only through the loader
contract and never re-signs, inserts or patches anything itself.

Mechanisms considered:

- **A weak load command in `RobloxPlayer`** (chosen). dyld loads the runtime on every launch,
  by any route, with no environment, and skips it when the file is not at that path.
- `LSEnvironment` in Roblox's `Info.plist` with `DYLD_INSERT_LIBRARIES`: a plain plist edit, but
  only Launch Services launches carry it, Roblox's helper processes inherit it, and an inserted
  library that is missing stops the process, so deleting the runtime would break Roblox.
- A small library inside the bundle that loads the runtime when it exists: fail open as well,
  but one more signed binary to build and ship for every architecture.
- Replacing a library Roblox already loads with a copy that re-exports it: it hides the entry
  point behind another name, which the project does not do.
- A launch agent setting the variable for every process: far too wide.

## Decision

- Persistent mode is a switch in the launcher, off by default. Only the launcher turns it on,
  and the Settings page and Home say what it does and whether it holds.
- The loader contract gains three optional commands. `persist <dylib>` makes a normal launch of
  the client load the runtime, `unpersist` undoes it, and `persistent-status <dylib>` reads
  whether it holds, exit 0 when it does. A loader that cannot do this prints `unsupported` and
  exits 3. The launcher calls them through `select.sh` as it calls `status` and `prepare`, so
  ADR 0004 stands.
- The `dyld-insert` loader implements them with `loadcmd.pl`, which adds or removes one
  `LC_LOAD_WEAK_DYLIB` naming the runtime in the zero padding after RobloxPlayer's load
  commands. The edit changes a few bytes of each header, and removing the command restores the
  file byte for byte. The tool refuses unless every slice has room and the padding is zero.
- The loader edits a copy of the player and signs the copy with the entitlements prepare uses,
  then swaps it in with one rename and seals the bundle again, so every step before the swap
  leaves a Roblox that launches and a failure after it leaves one with a valid signature. The
  client is prepared first, as for any launch. A running player is refused, judged by whether
  this client's own executable is open.
- The weak command makes persistent mode fail open: with the runtime missing, Roblox starts
  without PrismShade and nothing else changes.
- The runtime is the copy the launcher stages in `~/Library/Application Support/PrismShade/Runtime`,
  one path for every launch. The launcher stages it again when it opens with persistent mode on.
- What the devs asked for stays the devs' to see: the launcher keeps whether persistent mode is
  wanted. When Roblox updated and the command is gone, Home and Settings say PrismShade is no
  longer in Roblox and offer Set up again, and a Play prepares and sets it up again on the way.

## Consequences

- A Roblox opened normally now loads PrismShade while the switch is on, which widens what a
  detection system could see from "launches through the launcher" to "every launch". The
  toggle's text says Roblox loads PrismShade every time it opens; it does not name that risk, and
  the devs may want it to. The project still adds nothing whose purpose is hiding PrismShade.
- Roblox has about 176 bytes of header padding in 0.743.0.7431134. The command takes 24 bytes
  plus the path and a terminator, rounded to 8, which is 112 bytes for a user name of twelve
  characters. A longer path or a Roblox with less padding refuses with the numbers, and the
  switch reports that it cannot be turned on.
- A Roblox opened normally loads the runtime only. Roblox page choices (cursor, font, game
  settings, mods), the ReShade.ini move, Discord presence and the Home banner's session follow
  only a Roblox the launcher starts.
- The runtime's load banner still names `dyld-insert`, as the entry is the same constructor.
- Controls run without Roblox: `tests/loaders/loadcmd_check.sh` proves on a toy program that the
  stub loads before main with the command and a signature, does not load without it or after
  remove, lets the program run when the library is missing, refuses a command that does not fit,
  and restores thin and universal files byte for byte, and flipping the command to a strong one
  made the missing-library check fail. `tests/loaders/persistent_loader_check.sh` runs the
  loader against a fake bundle signed with the hardened runtime. Neither has run against the
  real Roblox or a real update; that needs the devs' go-ahead.
