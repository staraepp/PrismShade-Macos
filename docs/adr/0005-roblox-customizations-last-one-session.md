# ADR 0005: Roblox customizations last one launcher session

Status: accepted

Date: 2026-09-25

Supersedes the sentence in ADR 0004 that the launcher never patches anything itself. The
loader contract, and everything else in ADR 0004, stands.

The devs asked for the Roblox customization pages of the earlier Electron launcher back:
Roblox cursor packs, a Roblox interface font, Roblox settings, and mods that replace Roblox's
own files. Each of these changes files inside `Roblox.app`. `AGENTS.md` requires that a normal
Roblox launch stays vanilla unless PrismShade's launch tooling is used.

## Decision

The Roblox pages only save choices, under
`~/Library/Application Support/PrismShade/Roblox`. Play applies them after the loader's status
check and just before launch, and the launcher puts Roblox back when that Roblox exits.

- Files are copied into `Contents/Resources/content`, which Roblox's installer leaves
  writable by the account that installed it. Game settings are merged into
  `Contents/MacOS/ClientSettings/ClientAppSettings.json`, keeping every key Roblox wrote
  itself.
- Before anything changes, a record (`Session/applied.json`) and backups of every replaced
  file are written. Each record entry keeps an FNV-1a fingerprint of what PrismShade wrote.
- Restoring puts back only files that still hold what PrismShade wrote. A file that changed
  since, most likely through a Roblox update, is left alone.
- Restoring runs when the launched Roblox exits, when a spawn fails, when the launcher starts,
  and when the overview refreshes while no Play is active and no Roblox runs.
- Game settings offer only flags on Roblox's allowlist for local client configuration. The
  frame-rate cap is not on that list and is not offered. Roblox ignores flags outside it.
- `ClientSettings` is created by Roblox's installer as root. The first Play with game settings
  asks macOS for an administrator password once, with an explanation, and gives that folder
  to the current account. Nothing else is done with that authority.

The launcher never touches Roblox's executable code, its signature beyond what the loader
does, or anything outside `content` and `ClientSettings`.

## Consequences

- Roblox opened from the Dock or a website after a PrismShade session looks as installed.
- If the launcher quits or the Mac shuts down while a launched Roblox runs, the changes stay
  until the next launcher start or Play. A Roblox opened from the Dock in that window carries
  them. This gap is known and accepted; closing it would need a helper that outlives the
  launcher.
- The loader's `status` checks only the main executable's signature flags, and the kernel
  checks the main executable's code directory, not the bundle's resource seal. Changed
  `content` files are therefore expected not to affect launch. This follows from the loader
  documentation and has not yet been confirmed in game.
- Forcing Roblox's MSAA sample count through game settings changes the scene's depth sample
  count, which the depth path must handle (`docs/PLAYBOOK.md`). Both cases need in-game
  verification before the setting is recommended.
