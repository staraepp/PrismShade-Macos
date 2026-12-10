# ADR 0023: Roblox sessions keep a journal that survives a restart

Status: accepted

Date: 2026-10-01

## Context

The runtime wrote every diagnostic to `/tmp/prismshade_*.txt`. macOS empties `/tmp` at a
restart, and a kernel panic can leave the last seconds of a file unwritten because the lines sit
in memory until the system flushes them. The cases the devs most need evidence for are exactly
those two, and the testers' reports showed it: an M4 tester's Diagnostics said "None recorded
since this Mac started" for effects, load and GPU with a launch log that stopped mid-line, and
the Intel tester's `/tmp` logs held several sessions of the same files with no way to tell
which crashed. Nothing recorded memory, swap, memory pressure or the GPU's allocation, which
are the first things to check on an 8 GB Mac with a 4 GB GPU.

Testers also cannot be expected to run shell scripts. The first two diagnosis kits asked for
Terminal and a dragged `.sh` file.

## Decision

- The runtime opens a session journal when it starts in a Roblox process other than the crash
  handler: `~/Library/Logs/PrismShade/Sessions/<UTC start>-<process>-<pid>.log`. Every line
  that goes to a `/tmp` diagnostic is also written there, prefixed with the seconds since the
  session began and a tag taken from the file name. `/tmp` is unchanged, so host checks and
  `tools/psdev` read what they always read.
- A heartbeat line every 5 seconds carries the process footprint and peak, memory the system
  could give back, compressed memory, swap, the system's memory pressure level, the thermal
  state, and values the hooks and the effects runtime register (`ps_diag_add_heartbeat_source`):
  present count, GPU allocated and recommended working set, effect, compile and failure counts.
  Sources read shared state without waiting for a lock, so the heartbeat cannot stall or
  deadlock a render thread.
- Lines that name a failure and every heartbeat are pushed to the disk with `F_FULLFSYNC`, at
  most once every 2 seconds; other lines are synced about once a second.
- A normal exit writes `SESSION end clean`, from an `atexit` handler and from the application
  termination notification. A journal without it is a crash, a force quit or a restart.
- The newest 30 journals are kept. A file stops taking ordinary lines at 4 MiB and stops at
  8 MiB. `PS_SESSION_LOG=0` turns the journal off.
- The launcher's Diagnostics page reads the newest three journals (their start, whether they
  ended normally, the last heartbeat, the last lines) and falls back to them for the load
  banner and GPU line when `/tmp` was cleared. "Save logs for the devs" asks for a file in
  the macOS Save panel and zips the report, the newest six journals, the launch log, the
  newest two Roblox logs, recent Roblox, PrismShade and panic reports, and a few facts about
  the Mac. Login tickets, tokens, cookies and authorization headers become `REDACTED` and the
  home folder becomes `~`; reports about other apps are not copied.
- The launch log records how Roblox ended (`signal: 11 (SIGSEGV)` against `exit status: 0`),
  which until now it did only when Roblox died during startup.

## Consequences

- A tester's report after a restart or a panic still says how the last session ended and what
  memory, swap and the GPU were doing before it did.
- The journal is evidence, not a fix: it does not make a crash less likely. The extra cost is
  one `fsync` a second on a background queue and a few KB of heartbeat a minute.
- Journals hold paths under the tester's home folder, the Mac model, macOS and Roblox versions
  and the GPU name. The bundle replaces the home folder; the journals in the Sessions folder
  keep it.
- Not verified in a real Roblox session: whether Roblox's quit reaches `atexit` or the
  termination notification (a quit that skips both would show as an unclean end), and the
  cost of `F_FULLFSYNC` on a spinning disk. Both are checked from the first tester journals.
- `os_log` was not used: the PLAYBOOK records that the unified log throttles and redacts
  high-rate messages. Moving `/tmp` itself was not done: the host checks and docs address
  those paths.
