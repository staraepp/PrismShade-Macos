# ADR 0024: Effects leave the game its GPU memory

Status: accepted

Date: 2026-10-01

## Context

ADR 0019 caps what effects hold at a quarter of the GPU's recommended working set, at most
2 GiB. That cap counts only what effects allocate. It does not know what the game already
holds. The testers' trouble has centred on a 2020 Intel iMac with an AMD Radeon Pro 5300 and
4 GB of video memory, driving a 5K display: Roblox's own targets at that size are large, and
a discrete GPU asked for more than it has pages resources over the bus. The panic reports in
the PLAYBOOK show the pattern that follows: the window server waits on the GPU, the GPU stops
answering, and the Mac restarts.

Metal reports both numbers: `currentAllocatedSize` (everything the device holds for every
process in this one, the game's resources included) and `recommendedMaxWorkingSetSize`. The
effect frame size and the effect textures of a library are the two places that create the
largest allocations.

## Decision

- A request is refused when what the device already holds plus the request passes 90% of its
  recommended working set (`ps_fx_gpu_has_headroom`, `PSFXSafety.{h,cpp}`). A device that
  reports no working set is not limited by this rule.
- A new effect frame size asks for room for four full-size RGBA16F targets
  (`ps_fx_frame_size_request`), roughly what a few effects hold at once, before any resource
  is created. Refused, the effects stay bypassed with the reason "the GPU has too little free
  memory for effects at this frame size" and the check repeats each frame, so effects start
  when the game leaves room. A refused size does not count against the 8 frame sizes a minute.
  The precompile at startup uses the same check.
- A texture an effect declares is checked the same way before it is created. Refused, that
  effect fails to build with an error naming the texture size, and every other effect keeps
  running.
- The rule applies to every GPU. On unified memory the same ceiling keeps effects from
  pushing the game into the system's memory compression.

## Consequences

- On a card the game has nearly filled, effects stay off at that frame size instead of
  adding to a shortage. This is by design and the reason is in the diagnostics.
- A texture refused because the game was using memory at that moment stays failed until the
  effect reloads; the frame-size check recovers by itself, the texture check does not.
- The 90% figure and the four-target request are estimates, not measurements on an AMD GPU.
  The journal's heartbeat records `gpu_allocated` and `gpu_budget` (ADR 0023), so the first
  tester journals show how close a session came and whether the ceiling is too low or too
  high.
- Not verified in a real Roblox session on any GPU. The rule is covered by unit tests and
  the build checks only.
