# Recording check

Compares each stage of a recording with what the game drew, so a difference between an export
and the game can be put on one stage. Results and what they meant are in `docs/PLAYBOOK.md`
("Recorded effects against live ones").

## Stages

1. The input effects read in the game: `PS_FX_INPUT_DUMP=1` and `/tmp/prismshade_fx_dump_request`
   write `<name>.color.rgba8`, `<name>.depth.f32` and `<name>.json` into `/tmp/prismshade_fxinput`.
2. The game's output for the same present: `PS_FRAME_CAPTURE=1` and
   `/tmp/prismshade_capture_request` created in the same moment write `/tmp/prismshade_frame.png`.
3. The recording: `PS_RECORD_CONTROL=1` and `/tmp/prismshade_record_request` (`start 0 60` keeps
   the presented size, `stop` ends it).
4. A recorded frame as the clip renderer reads it, and through a preset:
   `prismshade-render probe --clip <recording.prismclip> --frame <n> --out <prefix> [--preset <ini>]`.
5. `prismshade-render frame --color <dump>.color.rgba8 ... --depth <dump>.depth.f32` puts the
   game's own input through the clip renderer.

`docs/OPERATIONS.md` has each switch in full. Back up the session's logs and settings before a
run (`/tmp/prismshade_*.txt`, `ReShade.ini`, the preset) and restore them after.

## Reading a result

- Stage 1 against stage 2 with no techniques on must be identical; otherwise the dump is not
  what effects read.
- Stage 5 against stage 2 compares the effects runtime alone. Identical inputs should give
  identical output.
- Stage 4 without a preset against stage 1 compares the recording. Players and animation move
  between the two, so compare pixels that did not change across several dumps. Codec noise is
  within one level with no channel leaning one way; a lean is a decode or color problem.
- `compare.py delta` on stages 1, 2 and 4 compares the change effects made rather than the
  frames, which keeps a different input from looking like a different effect.

`compare.py image`, `depth` and `delta` print their figures; `--out` writes a side-by-side image.
