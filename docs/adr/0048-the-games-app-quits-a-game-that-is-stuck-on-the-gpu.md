# ADR 0048: The games app quits a game that is stuck on the GPU

Status: accepted

Date: 2026-10-10

## Context

On 2026-10-10 a Mac (M2 Pro, macOS 27.0 build 26A428) crashed during the first run of The Sims 4
through the game loader. The report is a WindowServer watchdog stackshot: WindowServer's main
thread had not answered for 40 seconds and the system gave up. The stackshot shows what each
side was doing:

- WindowServer's main thread was inside `-[_MTLCommandBuffer waitUntilCompleted]`, called from its
  desktop window effects pass, so it was waiting for a GPU command buffer that never finished.
- The Sims 4's own main thread was inside the same call, made from the game's own code and not
  from the PrismShade dylib, and had last run about 283 seconds before the report.
- The session journal shows the game's frame count stopped at 810 about 20 seconds after the
  runtime loaded, right after the first scene grade and the overlay start, and never moved
  again. The runtime's heartbeat kept writing. No GPU error was logged.
- The display was asleep at the time of the report.

The reading of those stacks is mine, from this machine's shared cache, and is not Apple's.
Whether PrismShade caused the stuck command buffer is not established. The stall started right
after the first grade, which is a reason to suspect it, and no GPU error or timeout was
recorded, which fits a command buffer waiting on something that never signals more than a GPU
fault. The cascade into WindowServer happened four minutes later, which is when the display
went to sleep.

## Decision

- The games app runs a watchdog for as long as it is open. Every 3 seconds it looks at the live
  session journals of games in its library. A journal counts as live when it was written within
  30 seconds and its process is one of the library's executables.
- A game whose frame count in the journal's heartbeat stays the same for 20 seconds has its
  stacks sampled with `/usr/bin/sample` for one second. A thread blocked in
  `waitUntilCompleted` or `waitUntilScheduled` for at least nine tenths of the sample counts as a
  GPU wait. A moment's wait inside a busy thread does not.
- Two GPU waits in a row, 10 seconds apart, quit the game with SIGKILL, because a thread blocked
  in the driver cannot run a termination handler. A sample without a GPU wait starts the count
  again and slows sampling to once a minute.
- A game that stays silent for 45 seconds without a GPU wait is not touched. The app only says
  so. This keeps a paused, minimised or loading game from being quit.
- Each event is written to `Watchdog.log` in the app's data folder and sent to the interface as
  `prismshade:watchdog`, which shows a notice. `Settings.json` gains `watchdog`, default on, and
  Settings has a toggle.
- `tools/psdev game guard <Game executable>` runs the same watchdog without the app, for runs
  through the loader.

## Consequences

- A stuck game is quit about 35 to 40 seconds after it stops drawing. The Sims 4 run above sat
  stuck for more than four minutes before WindowServer failed, so this very probably would have
  ended it first. That is a likelihood and not a test, because the failing GPU state has not been
  reproduced.
- The watchdog cannot save the game's progress. A game stuck in a GPU wait on its main thread
  cannot save anyway.
- It only protects games started with PrismShade and listed in the library, and only while the
  app runs. A game started by hand is not watched.
- The decision logic is pure and unit tested. The whole path was tried against a fake game stuck
  in a fake `waitUntilCompleted`, which was quit after 38 seconds. It has not run against a real
  GPU stall.
- The cause of the stuck command buffer is still open. Reproducing it needs another Sims 4 run
  and is not done here.
