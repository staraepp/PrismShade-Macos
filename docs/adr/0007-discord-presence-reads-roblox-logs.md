# ADR 0007: Discord presence reads Roblox's logs

Status: accepted

Date: 2026-09-26

## Context

The devs asked for Discord Rich Presence showing the game being played, PrismShade and the
preset, read from Roblox's logs as Bloxstrap does. Roblox offers no interface for the current
game. Its player log in `~/Library/Logs/Roblox` records each join and leave, and the lines
Bloxstrap's `ActivityWatcher.cs` (MIT) follows on Windows appear in the macOS 0.740 logs on the
devs' Mac too, with one difference: `universeid:` comes after `userid:`, so Bloxstrap's
pattern, which expects it first, would not match there.

The log carries place and universe IDs, not names. Bloxstrap asks Roblox's public web APIs for
the name and icon. Until now the launcher made no network requests.

## Decision

- Presence runs only for a Roblox that PrismShade's Play started, only when "Show on Discord"
  is on (off by default), and only while that Roblox runs. It reads the newest player log
  written since the launch, from the start, in its own thread.
- Joins start at `[FLog::Output] ! Joining game`, are confirmed by
  `[FLog::Network] Replicator created: `, and end at
  `[FLog::Network] Time to disconnect replication data:`. Each field is read on its own, not
  by position.
- The launcher asks `games.roblox.com` for the experience's name and `thumbnails.roblox.com`
  for its icon, through `/usr/bin/curl`, sending only the universe ID from the log.
  `apis.roblox.com` maps a place to its universe when the log has no universe ID. Nothing
  about the account is sent.
- The activity goes to Discord's local socket (`$TMPDIR/discord-ipc-0` to `-9`) and is
  cleared when Roblox quits. When Discord is closed, nothing is shown and the connection is
  retried every 15 s.
- The Discord application is the devs' own. Its ID is `APPLICATION_ID` in
  `launcher/src-tauri/src/discord_presence.rs`; while it is empty the setting is hidden and
  nothing runs.

## Consequences

- The log lines are Roblox's diagnostics, not an interface. A Roblox update that renames them
  stops presence silently; it does not affect Play or effects.
- Presence shows only games joined through a PrismShade Play, not a Roblox opened another way.
- A teleport clears the activity and sets it again for the new place.
- The join parsing, the socket protocol and the activity contents are covered by unit tests
  with log lines from the devs' Mac and a local socket. Presence with a real Discord
  application and a running Roblox has not been tried.
