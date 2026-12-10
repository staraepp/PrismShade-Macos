# ADR 0006: Effects live in the Shaders folder

Status: accepted

Date: 2026-09-26

## Context

ReShade looks for effects and textures through `EffectSearchPaths` and `TextureSearchPaths`
in `ReShade.ini`, and its own default is a `reshade-shaders` folder beside that file. The
runtime copied that default, so a new install searched
`~/Library/Application Support/PrismShade/reshade/reshade-shaders/Shaders/**` and
`.../Textures/**`. The devs asked for the effects to live in a Shaders folder in Application
Support instead, where people can find them.

The deprecated PrismShade app already kept shader packs in
`~/Library/Application Support/PrismShade/shaders`, and on the devs' Mac that folder holds 47
packs. APFS is case-insensitive by default, so `Shaders` and `shaders` name the same folder
there.

## Decision

- A new `ReShade.ini` searches `~/Library/Application Support/PrismShade/Shaders/**` for both
  effects and textures, written as an absolute path (`ps_fx_shaders_directory`). The runtime
  creates that folder. `ReShade.ini`, presets and the rest of the runtime's files stay in
  `PrismShade/reshade`.
- `Shaders/reshade-shaders/**`, where the deprecated app installed the official pack, is listed
  before `Shaders/**`. A missing folder is skipped with a log line.
- The runtime still reads whatever search paths `ReShade.ini` lists, as ReShade does. Nothing
  in the runtime rewrites them.
- The launcher moves a `ReShade.ini` that still holds the runtime's old default (exactly
  `.\reshade-shaders\Shaders\**` or `.\reshade-shaders\Textures\**`) to the Shaders folder,
  only while no Play is active and Roblox is closed: at launcher start and just before each
  Play. When the old folder holds any file, it stays listed after the Shaders folder, so no
  effect disappears. Search paths set any other way are never touched.
- The devs' own `ReShade.ini`, which listed 43 packs in the fx-library one by one with the
  official pack first, now lists the same two Shaders paths. The old file is kept in
  `PrismShade/Backups`.
- The launcher's Settings opens the Shaders folder.

## Consequences

- Shader packs dropped into the Shaders folder load without editing `ReShade.ini`, and packs
  the deprecated app installed there load too.
- Search paths are read in order and an earlier file wins, so with several packs in one
  recursive path, the first folder in sorted order provides a name that several packs share.
  An `#include` is looked up beside the including file first, so this only matters for
  headers an effect does not ship. On the devs' 47 packs, a single `Shaders/**` would have
  compiled 398 effects against the modified `ReShade.fxh` in CorgiFX's
  `StageDepthPlus with depth buffer modification` folder; with the official pack first, every
  effect resolves its includes as it did from the fx-library except two that take Depth3D's
  newer `Overwatch.fxh` (`Temporal_AA.fx`, `SuperDepth3D_WoWvx.fx`), and all 527 effects are
  still found. That was checked by replaying the runtime's search order over the files, not
  in game.
- Without the official pack in `Shaders/reshade-shaders`, a pack that ships a modified
  `ReShade.fxh` can still provide it to effects in other packs that include `ReShade.fxh`
  without shipping it.
- `ReShade.ini` carries the account's home folder in its default search paths, so a copied
  `ReShade.ini` from another account keeps pointing at that account's folder until edited.
- A shader library installer, when it comes, installs into the Shaders folder.
