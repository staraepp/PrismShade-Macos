# ADR 0049: Games other than Roblox end themselves when the GPU stops answering

Status: accepted

Date: 2026-10-10

Partly supersedes [ADR 0048](0048-the-games-app-quits-a-game-that-is-stuck-on-the-gpu.md): the
app watchdog stays, but it is no longer the protection that matters.

## Context

The Sims 4 was run through the game loader twice on 2026-10-10, and the Mac crashed both times.
The second run had the effects runtime turned off (`PS_FX=0`) and the app watchdog of ADR 0048
running, and it crashed all the same. The second report (a WindowServer spindump that lists every
process) shows:

- WindowServer's main thread was blocked in the same GPU wait as in the first report
  (`-[_MTLCommandBuffer waitUntilCompleted]` in its window effects pass) and had last run 35.9
  seconds before the report. That is about two seconds after the runtime attached.
- The Sims 4's main thread had last run 35.96 seconds before the report too, but this time it was
  blocked in a kernel call made from the game's own code, not in `waitUntilCompleted`. So a
  check that looks for a GPU wait in the game's stacks, as ADR 0048 does, would not have fired.
- In both runs the frame count stopped within two seconds of the first scene grade (the first run
  logged the grade at 17.2 seconds and stopped at 20.6, the second logged it at 1.6 seconds and
  stopped at about 2). Both sessions logged `GRADE #1` and then the depth, pixel and perf probes,
  and never another present. With the effects runtime off the grade still ran, so the cause is not
  the effects library.
- The scene classification that triggered the grade came from the `sims4` profile, which names
  BGRA8 as a scene colour format. That profile was added after the one successful Sims 4 run
  (2026-10-09) and had never run in a game. The successful run had no profile, so it graded
  nothing as a scene and drew its colour effects on the presented image.

The Mac was not rebooted the second time. WindowServer was restarted, which ends the user session.

## Decision

- The `sims4` profile names no scene colour format, which puts The Sims 4 back on the
  configuration that ran on 2026-10-09: colour effects on the presented image, no scene, no depth.
  Scene classification for any game other than Roblox stays off until a safe experiment shows
  the pass can be graded.
- The runtime has its own GPU watchdog (`engine/hooking/PSGpuWatchdog.mm`, decision logic in
  `engine/gameprofile/PSGpuWatchdogLogic.cpp`). Once the hooks are installed, a thread asks the
  GPU a trivial question each second by committing an empty command buffer on its own queue. If the
  question stays unanswered for 8 seconds, it writes a `GPU WATCHDOG` line to the journal, flushes
  it and ends the process with SIGKILL, long before WindowServer's 40 seconds. A gap of more than
  3 seconds between two looks is read as the thread itself having been stopped, such as by a
  debugger, and forgives the wait.
- It is on for every profile except Roblox. `PS_GPU_WATCHDOG=1` turns it on for Roblox and
  `PS_GPU_WATCHDOG=0` turns it off everywhere.
- The games app shows the `GPU WATCHDOG` line in the Last session card.
- The app watchdog of ADR 0048 stays as a second line for a game that stops drawing without
  stalling the GPU. It is not relied on for a stalled GPU.

## Consequences

- A game whose GPU work stops completing ends about 9 seconds after it stalls. The decision logic
  has unit tests. The thread was run against a healthy GPU, where it survived, and against a fake
  device whose command buffers never complete, where the process ended after 8 seconds. It has
  not been run against a real GPU stall, so whether ending the game lets the GPU recover is
  assumed from macOS freeing a dead process's GPU resources, not shown.
- Whether a ping on a separate queue stays unanswered when the game's own queue is the one that
  hangs is also unshown. If the GPU still services the second queue, this watchdog stays quiet
  and the protection falls back to the app watchdog.
- The cause of the hang is not established. The grade path, not the effects, is the suspect, and
  the Sims profile is the likely trigger, but the BGRA8 pass was never examined (its texture usage,
  whether it is the drawable's own framebuffer-only texture, and storage mode are not logged).
  The next run should log those before any scene classification is attempted again.
- The Sims 4 gets colour effects at present only, with no depth, as on 2026-10-09.
