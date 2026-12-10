# ADR 0008: Game settings set Roblox's saved settings for one session

Status: accepted

Date: 2026-09-26

Supersedes the sentence in ADR 0005 that the frame-rate cap is not offered. Everything else in
ADR 0005 stands, and this decision extends its session model to one more file.

## Context

The devs asked for more game settings, as other Roblox launchers offer: a frame-rate cap, full
screen, mouse sensitivity, camera inversion, volume, the performance stats readout and reduced
motion, besides more allowlisted flags. None of the menu settings are Fast Flags. Roblox keeps
them in `~/Library/Roblox/GlobalBasicSettings_<version>.xml`, one element per property inside
the `UserGameSettings` item, and writes that file itself whenever its in-game menu saves.

Roblox staff wrote on the DevForum in April 2026 that the settings menu supports caps up to 240
and that higher caps are not supported. A player reports that a larger value in the file comes
back as -1.

## Decision

- The Game settings page offers the frame-rate cap (30, 60, 120 or 240), mouse sensitivity
  (0 to 4), master volume, the performance stats readout and reduced motion. Each defaults
  to leaving Roblox's own value alone. Full screen and inverted camera were planned too and
  are not offered, because Roblox does not take them from the file (`docs/PLAYBOOK.md`).
- Play writes the chosen values into the newest `GlobalBasicSettings_<version>.xml`, never the
  `_Studio` one, together with the ADR 0005 changes. Only those elements change; everything
  else in the file stays as Roblox wrote it. A value Roblox never saved is added and later
  removed again.
- The session record keeps, per value, what the file held before and what PrismShade wrote.
- Restoring puts back each value that still holds what PrismShade wrote, comparing floats by
  value because Roblox rewrites them with more digits. A value changed in Roblox's menu during
  the session is kept, since it is the player's newer choice.
- Roblox saves a mouse sensitivity as the gamepad and the first and third person
  sensitivities too. The record keeps those copies' originals, and they go back, or stay,
  with the mouse sensitivity.
- Nothing is written before Roblox has saved its settings once. The file needs no password.
- The added flags come from the same allowlist as before: the four union level-of-detail
  distances set to 0 for simpler unions, and `DFFlagDebugPauseVoxelizer` for frozen lighting.

## Consequences

- Roblox opened from the Dock after a PrismShade session starts with the player's own menu
  settings, as ADR 0005 requires for its files.
- The ADR 0005 gap applies here too: if the launcher quits while a launched Roblox runs, the
  values stay until the next launcher start or Play.
- In game on 2026-09-26, Roblox 0.740 for Mac ran at the cap it read and kept every offered
  value through its own save (`docs/PLAYBOOK.md`). Whether the stats readout and reduced
  motion showed on screen was not looked at. The frame-rate cap is also limited by the
  display's refresh rate.
