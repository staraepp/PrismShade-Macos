# ADR 0018: Exports render a recording the same way every time

Status: accepted

Date: 2026-09-30

## Context

The launcher's clip editor exports a recording through a preset with `prismshade-render
export` (T10 in `docs/RECORDING-AND-EDITOR-PLAN.md`). A recording holds the presented frame,
its depth and clip planes, and the host time each frame was presented at; its game sound
comes from the launcher on the sound device's own clock, placed by host-time anchors
([ADR 0015](0015-clips-store-color-and-depth-as-two-movies.md),
[ADR 0017](0017-the-launcher-records-game-sound-with-a-process-tap.md)).

Several things would make an export depend on more than the recording and the preset:

- Effects build in the background. Frames drawn while they build change what effects that
  keep history carry forward, and how many there are depends on how long builds take.
- Effects read time: `timer`, `frametime`, `framecount`, `date`, `random`, `pingpong`, and
  techniques with a `timeout`.
- Frames were presented with jitter, at a rate that need not be the export's, and a
  recording can have gaps.
- The sound's clock drifts from the host's.

## Decision

- Every recorded frame from the warm-up's start to the last one exported renders once, in
  order. The warm-up is the second before the first exported frame and is not written. An
  export without a preset has none.
- Before anything is written, effects prime on the first frame rendered, with the frame time
  held at zero so `timeout` and `pingpong` do not move. Priming ends once every technique the
  preset turns on has built or failed, the last frame drew every one that built, and, when
  frames have depth, the pipelines that give effects depth are ready. An effect that faulted
  stops the export; effects the preset names that are not installed, and blocked ones, are
  left out with a warning. `ps_fx_reset_history` then clears the textures effects draw into
  or write, loads their source images again, and starts runtime-driven uniforms over.
- Each frame's clock is the recording's (`ps_export_frame_clock`): its frame number, the time
  since the frame recorded before it, the time since the recording started, the date the
  recording started moved on by that time, and the clip's seed.
- Every rendered frame must draw every technique that built, or the export stops and says
  why.
- The export has a constant frame rate, by default the recording's frame-rate cap. Output
  frame n shows the last recorded frame from before n / fps seconds past the first exported
  frame plus half the shorter of the recording's median interval and the output's, so
  boundaries fall between frames and jitter does not decide which one shows. A frame repeats
  through a gap, and frames that came faster than the rate are passed over; nothing is
  blended. The last frame lasts one median interval.
- The sound follows the anchors from the first exported frame (`PSClipSoundReader`): between
  anchors at their measured rate when they agree, with the time a skip left out silent, and
  resampled with a Kaiser-windowed sinc. It ends with the video.
- Frames go to the encoder exactly as rendered: H.264 High or HEVC Main (`hvc1`) at 0.15 or
  0.1 bits a pixel unless another rate is asked for, a keyframe every two seconds, tagged as
  the recording is (BT.709 primaries and matrix, sRGB transfer), with the sound as AAC.
- The export is written to a hidden file beside the output and renamed into place once
  finished, so a failed or cancelled export leaves nothing behind.

## Consequences

- The same export gives the same frames before encoding however long builds take;
  `--digest` prints a hash of them. The encoded files of two runs differ in bytes.
- An effect whose history reaches further back than the warm-up starts a trimmed export
  differently from how it looked at that point of the whole recording.
- Priming holds the export until every effect has built, up to `--timeout`.
- Changing the rate repeats or drops recorded frames; nothing is interpolated.
- Sound recorded before the first exported frame is left out, and the export is silent
  where no sound was recorded.
