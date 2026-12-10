# ADR 0057: A Play that Roblox hands to its updater is followed and started again

Status: accepted

Date: 2026-10-16

## Context

The first Play after a Roblox release opened Roblox without PrismShade. The devs saw it on
2026-10-16 and read the logs with the launcher: the player the launcher started wrote
"Update mode is chosen as SKIP" and "launching finalize stage" in its own log at 14:56:10 and
quit with status 0 after one second. The installer (`RobloxPlayerInstaller`) started in the
same second, replaced the bundle at 14:56:14, and the new player opened at 14:56:16 with the
original hardened signature and none of what the loader prepared. The runtime had loaded and
hooked inside the short-lived player, so the launcher counted the session as hooked and its
exit observer returned the window to Idle without saying anything. Pressing Play again
re-signed the new bundle and hooked. A launch that ends before the hook already says "Roblox
updated itself" through `closedDuringStartup`; this one never reached that message.

## Decision

- The exit observer of a launched Roblox recognises a hand-off: the player quit with status
  0 within 30 seconds of the launch and Roblox's installer ran after it, either as a running
  process (found by its command line, since its name is longer than the sixteen characters
  macOS keeps) or as a `RobloxPlayerInstaller_*.log` written since the launch.
- On a hand-off the session becomes `updatingRoblox`, which counts as active so Play cannot
  begin another attempt, and the launcher waits for the installer to end (up to ten minutes).
  It then closes the Roblox the updater opened, with the same gentle quit the Quit Roblox
  button uses, and runs Play again once with the same join link. That second Play re-signs the
  new bundle through the loader as any Play does.
- The second Play does not follow a hand-off again, so a Roblox that keeps handing over
  ends as it did before and cannot loop.
- A wait that runs out, or a Roblox that will not quit, ends in `updateFollowFailed` with the
  reason and the log.
- A join link waits for the pid to be listed as launched; `open_link` now gives up as soon as
  the process is gone instead of waiting 20 seconds for a Roblox that handed over.

## Consequences

- The launcher closes a Roblox it did not start, but only the copy that appears after an
  installer it watched, and only after the Play the devs pressed. It never kills Roblox.
- A Play that meets a Roblox update takes as long as the update plus a few seconds of
  re-signing, with the Home banner saying so, instead of ending quietly in a vanilla Roblox.
- The check is written from one observed hand-off. It has not run against a live update
  since: that needs a Roblox release. Unit tests cover the checks, the installer's command
  line and log, and the session state; the flow from hand-off to second Play is not run
  headlessly because stopping a fake player would also stop a real one.
- Roblox opened any other way still stays vanilla and is not followed; see ADR 0058 for the
  switch that keeps PrismShade in a normally opened Roblox.
