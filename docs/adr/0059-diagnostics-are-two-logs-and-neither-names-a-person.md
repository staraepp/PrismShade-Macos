# ADR 0059: Diagnostics are two logs and neither names a person

Status: accepted

Date: 2026-10-16

Supersedes: the diagnostics layout in ADR 0023 (the `/tmp` files as the primary record, the
launch log, and a bundle that kept the home folder in journals). The journal, the heartbeat and
the failure sync in ADR 0023 stay.

## Context

A tester's diagnostics reached the devs as a zip of about 30 files: the session journals, the
launch log, up to 27 `/tmp/prismshade_*.txt` files and Roblox logs. Reading them took knowing
which file held which fact, and they named the tester. The journals in the Sessions folder held
`/Users/<name>/...` paths, the launch log held the same, Roblox's own stdout carried the home
folder, and a machine's host name and the account's full name can appear in a path, a crash
report or a log line. The bundle replaced the home folder with `~`, but only the bundle did,
and only for the home folder: a name outside a path, a computer name, an e-mail address or an
address on the network went through, and the files on the tester's disk kept everything.

The devs asked for two things: logs that cannot identify the person, and two logs, a session
log and a global log, instead of a folder of files.

## Decision

- A session has one log, the session journal of ADR 0023:
  `~/Library/Logs/PrismShade/Sessions/<UTC start>-<process>-<pid>.log`. Every diagnostic
  channel goes into it, tagged by channel as before. The 27 `/tmp/prismshade_*.txt` files are
  no longer written. `PS_DIAG_CHANNEL_FILES=1` brings them back for a run by a dev, and
  `tools/psdev run` and `build/dev-run.sh` set it, so the host checks and the docs that read
  those files keep working. A process without a journal (`PS_SESSION_LOG=0`, or the crash
  handler) also writes the plain file, so a diagnostic is never lost.
- One global log, `~/Library/Logs/PrismShade/global.log`, spans sessions. The runtime adds the
  lines that open and end a session (`SESSION begin` names the session log's file) and the
  lines that name a failure (`FAULT`, `GUARD`, `QUARANTINE`, `BYPASS`, `GPU`, `MEMORY`,
  `THERMAL`, `PERFORMANCE`); the launcher adds what it did (`Play`, the launch, how Roblox
  ended) and Roblox's own output. Each line is `<UTC time>Z <source> <text>` with the source
  `launcher`, `runtime`, `roblox` or `snapshot`. Each runtime line is one open, append and
  close, so a launcher that rotates the file between two lines is followed. The launcher
  rotates at 2 MiB to `global.log.1`. A process may add 96 KiB of failure lines to the global
  log; `SESSION` lines are exempt, and a full session log does not stop the global copy.
  `launcher.log` is replaced by this file.
- The Diagnostics bundle is two logs and attachments: `session.log`, the newest recent session
  that did not end cleanly (else the newest), and `global.log`, the end of the global log
  followed by a snapshot of this Mac and the Diagnostics report. Apple's crash and panic
  reports about Roblox or PrismShade and Roblox's own newest logs go in `attachments/`, since
  they are not ours. The page offers Show session log, Show global log and All session logs.
- Nothing that identifies a person is written, by one set of rules in two places that share a
  fixture of 52 cases, `tests/fixtures/log-scrub-cases.txt`: `launcher/src-tauri/src/log_scrub.rs`
  and `engine/diagnostics/PSLogScrub.h`. Both run against the fixture in their own tests, so
  they cannot drift apart.
  - The account name, the account's full name, the host and computer names and the home folder
    are read from the Mac (`getpwuid`, `HOME`, `gethostname`, `scutil`). A line has the home
    folder replaced by `~`, any other `/Users/<name>` by `/Users/user` (`Shared`, `user` and
    `Guest` stay), `/Volumes/<name>` by `/Volumes/volume` (system volumes such as
    `Macintosh HD` stay), host names by `host` and the person's names by `user`, whole word,
    case-insensitive, at least 3 characters, longest first. The words of the account's full
    name that have at least 4 letters count as names too, because a device called "Pat's
    iPhone" reaches a log without the full name in it.
  - Tickets, tokens, the `.ROBLOSECURITY` cookie and authorization headers become `REDACTED`,
    as in ADR 0023; a ticket that opens a JSON object is removed to the end of the line, since
    Roblox's own logs hold one with escaped quotes, the account's fields and the join data in
    it. Account fields (`userId`, `username`, `displayName`, `alternateName`, `modelName`,
    `accountId`, `characterAppearanceId`, `appearanceId`) and hardware identifiers (serial
    number, hardware UUID, provisioning UDID, platform UUID) are redacted too, in plain text,
    in JSON, and in the forms Roblox writes them in: inside a URL (`%26userId%3d1`) and inside
    JSON inside JSON (`\"UserName\"%3a\"name\"`).
  - The launcher adds one thing the runtime does not need, because Roblox's own text names the
    signed-in account where no fixed rule can list it (`Workspace.<name>.Animation`, `modelName
    = <name>`, `failed for '<name>'`). A name that a field or `Players.<name>.` gives away, and
    an account id of 5 digits or more, is remembered and hidden wherever it appears in the text
    and in what the Roblox output relay reads after it. The fields are read before the ticket
    is removed, because the ticket is where the name and the id are told. A line that comes
    before the one that tells is not corrected in the relay's stream; the bundle scrubs a whole
    file at once, so a file in the bundle is not affected by order.
  - E-mail addresses become `EMAIL`, IPv4 addresses `IP` and MAC addresses `MAC`.
  - The rules run where a line is written (the runtime's sink, the launcher's log writers) and
    again when the Diagnostics page reads a file, so a journal written before this decision is
    clean in the report and in the bundle. The files themselves are not rewritten.
- Roblox's stdout and stderr, which carry the home folder, go to a private file in the
  temporary folder (mode 0600, created new, removed when the launch ends, and one older than a
  day removed at the next start). A launcher thread reads it, scrubs it and adds it to the
  global log under `roblox`, within 1 MiB a launch and 4 KiB a line. A file, not a pipe: a pipe
  would deliver SIGPIPE to Roblox when the launcher quits first.
- The launcher confirms that the runtime loaded by reading the session log of the pid it
  started (`*-<pid>.log`) for the banner, and falls back to `/tmp/prismshade_scene.txt` only
  for a runtime from before this decision.

## Consequences

- A report is two files and the crash reports. The first thing in the global log says which
  session to open.
- A log can still hold things that are not the person: the Mac model, macOS and Roblox versions,
  the GPU name, the preset and effect names, and paths inside the app and the support folders.
  The scrubber is a list of known shapes; it cannot find a name that is not the account's, the
  host's or in an address, such as one a person typed into a preset name.
- A development run keeps its `/tmp` channel files only with `PS_DIAG_CHANNEL_FILES=1`. A dev
  who runs the dylib some other way and expects `/tmp/prismshade_scene.txt` has to set it. Every
  mention of those files in the PLAYBOOK and OPERATIONS describes that run, or the same lines
  under their channel tag in the session log.
- Tools in the repository that write their own `/tmp` logs outside the runtime (the helper
  processes, the reference tools) are unchanged; they run on a dev's Mac, not a tester's.
- Files written before this decision stay on disk as they were: `launcher.log` and the old
  journals in Sessions. They are scrubbed when read and not deleted, since deleting a person's
  files is the devs' decision.
- The rules were also run over this Mac's own files, which is where the Roblox forms above
  were found: 14 Roblox logs, 30 session journals, the 12,884-line `launcher.log`, 8 crash
  reports and 3 `.diag` reports. Before the fixes the Roblox account's name and id, and the
  rest of a join ticket, were in the Roblox logs; after them none of the account name, the
  full name's words, the Mac's name, or the Roblox account's name and id was left in any of
  the 56 files.
- Not verified: a Roblox run. The rules and the two logs are checked by the diagnostics unit
  tests (scenarios in child processes), the 52-case fixture in Rust and C++, the launcher's
  Rust tests and the Diagnostics page in the browser preview. The relay's handling of a real
  Roblox's output, the Roblox crash handler's lack of a journal, and the first Diagnostics bundle
  from a real session are checked when the devs next run the game.
