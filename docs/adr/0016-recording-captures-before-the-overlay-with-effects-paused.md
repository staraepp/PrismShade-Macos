# ADR 0016: Recording captures before the overlay with effects paused

Status: accepted

Date: 2026-09-29

## Context

On 2026-09-29 the devs chose how recording behaves in game:

- Live effects pause while recording.
- The Roblox UI in a recording is a toggle.
- Game audio is a toggle, with no microphone.

With effects paused, a recording holds Roblox's own frame, and the editor applies any look to it
afterwards. The recording must not contain PrismShade's overlay, and capture must never make the
game wait for the GPU or the encoder.

## Decision

- The hooking layer hands the recorder the image about to be presented, in the present hook,
  ahead of the frame capture and the overlay, so neither is recorded.
- Depth is the copy made at the composite, the one effects after the UI read. It follows the
  same rule for when a scene's depth is current, and comes with the clip planes effects are
  given. Those planes come from the depth settings, not from Roblox's camera.
- From the moment a recording starts until it stops taking frames, `ps_recorder_capturing()` is
  true. While it is, the scene grade, the standalone post-process and the effects after the UI
  are skipped, and the depth copy is still made.
- Capture packs the frame on the GPU into pooled buffers. The writer queue appends them once the
  GPU is done. A frame that finds no free buffer is dropped and counted.
- While recording, every present is held until its work is scheduled, including presents the
  recorder skipped. A present made at once would otherwise overtake a held one.
- Recording defaults to 60 frames a second and 1080 rows.
- A `.current` file in the recordings folder and the notification
  `io.github.prism-shader.prismshade.recording` tell the launcher when a clip starts and stops.
- The recorder lives in `engine/recording/` and consumes generic frame data. Where the frame and
  its depth come from stays in the hooking layer.

## Consequences

- While recording, the game shows no PrismShade effects. The overlay's Record control says why
  (T7).
- The Roblox UI stays in recordings until a frame without it is found (R5).
- The cost in game is still to be measured (R2).
