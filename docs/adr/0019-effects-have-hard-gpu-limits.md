# ADR 0019: Effects have hard GPU limits

Status: accepted

Date: 2026-09-30

## Context

On 2026-09-30 the devs reported that on some Macs PrismShade uses so much of the machine
that it goes down with a kernel panic, and asked for a hard cap. The evidence so far:

- A tester's panic on 2026-09-28 (Mac16,3, macOS 26.6.2) was the watchdog's: WindowServer
  had not checked in for 120 seconds. The kernel thread that submits GPU work (`IOGPU
  Submission`) was stuck holding a lock that WindowServer and one of Roblox's GPU threads
  waited on. Memory was not short. The report cannot name what the GPU was running.
- On the development Mac on 2026-09-24, a host check running effects with unclamped values
  made the GPU restart for an MMU fault, then WindowServer's own GPU work faulted 17 times,
  its watchdog timed out twice, and the Mac had to be forced off.
- The runtime's frame-size bug fixed on 2026-09-29 made a command queue and a frame-sized
  texture for every frame, heavy use of the driver path that was stuck.

Before this decision the runtime already turned off the effect changed last when a frame
failed on the GPU or took over 500 ms, stopped all effects after three such frames in a row
not blamed on a change, and let effects of one frame size hold up to half the GPU's working
set, up to 4 GiB, with two sizes kept.

What makes the driver hang is not known. The limits below remove the load patterns seen
around both hangs, without claiming to prevent every panic.

## Decision

Four limits in the ReShade FX runtime, none of them a setting. Each turns effects off with
a notice and leaves Roblox's frame as it was. `engine/reshade/PSFXSafety.{h,cpp}` holds the
numbers and the policies, unit tested without a GPU.

- **GPU errors.** A GPU error or a frame over 500 ms that no changed effect explains stops
  all effects at the first one, not the third, until effects reload. Each is a GPU reset,
  and resets in a row came before both hangs. The effect changed last is still the one
  blamed first, as before.
- **Sustained load.** When frames carrying effects average more than 100 ms on the GPU over
  2 seconds, effects pause. The time is the whole command buffer's, the game's work
  included. The pause holds while the same techniques run at the same frame size with the
  same code and values, and lifts at the first change, which measures again from nothing.
  100 ms is under 10 frames a second, where the display is already starved.
- **Frame-size builds.** At most 8 new frame sizes a minute get frame resources; beyond
  that, effects wait with a notice until the limit allows another.
- **Texture memory.** The effects of one frame size may hold a quarter of the GPU's
  recommended working set, at most 2 GiB, so the two sizes kept stay under half of it. A
  texture over the limit fails its effect's build, as before.

Host checks may lower the load limit through `ps_fx_set_load_limit_ms` to see the pause
without loading the GPU.

## Consequences

- A heavy preset that ran at under 10 frames a second now pauses instead, and says so.
- A game whose own frames take over 100 ms pauses effects too, since the measured time
  includes its work; the notice gives the measured time.
- A preset whose textures fit before may fail to build an effect at large sizes on Macs
  with little memory.
- A second fault in a session ends effects until they reload, where before two more were
  allowed.
- Whether these limits stop the panics is unverified. A later decision can change the
  numbers once testers' logs show where their Macs were when they failed.
