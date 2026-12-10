# ADR 0015: Clips store color and depth as two movies

Status: accepted

Date: 2026-09-29

## Context

The launcher's clip editor applies presets to recorded gameplay after the fact, so a recording
must keep each presented frame, its depth and the clip planes effects were given. Depth errors
grow when effects reconstruct normals from it, so depth has to come back close to what the game
had. `docs/RECORDING-AND-EDITOR-PLAN.md` lists the candidates (R1): 16-bit depth with lossless
compression, ProRes 4444 with depth in its alpha, and 10-bit HEVC of log depth.

Host tests on the devs' M2 Pro on 2026-09-29 found:

- ProRes 4444 keeps a 16-bit alpha exactly. Its color is lossy: fine noise came back a few 8-bit
  steps off, smooth content within one.
- With depth in the color movie's alpha, QuickTime and Quick Look show the recording as
  transparent, and its thumbnail is white.
- Both ProRes 4444 encoders on that Mac, hardware and software, take frames of odd size.
- A writer's first frame takes 13 to 22 ms while its encoder starts. After that, a 1856x1080
  color movie with 1440x838 depth encoded at about 318 frames a second.
- A frame of full-screen 16-bit noise made the hardware encoder fail with error -12912.

## Decision

- A recording is a folder `<name>.prismclip`. The game writes `clip.json`, `color.mov`,
  `depth.mov` and `frames.bin`. The launcher's audio capture adds `audio.caf` and `audio.json`,
  and the editor adds `look.ini`.
- `color.mov` is the presented frame in ProRes 4444, encoded from 16 bits a channel with an
  opaque alpha, so any player shows it. The frame keeps its presented size, or is scaled to a
  height cap with a box filter in linear light. Sizes are not rounded to even numbers.
- `depth.mov` is a second ProRes 4444 movie whose alpha holds 16-bit codes of log2 of Roblox's
  reversed-Z depth: 20 octaves in 65535 steps, code 0 where nothing was drawn. Its color
  channels are black. It is stored at the depth's own size when that fits in the color frame,
  and otherwise as large as fits. Its frame covers `color.mov`'s frame. Each stored pixel takes
  the one depth texel under its centre, and a centre on a texel edge takes the texel after it.
- `frames.bin` holds one 32-byte record per frame of both movies: host time, clip planes,
  whether depth was valid, and frames dropped before it.
- Both movies take every frame or neither does. Both write a movie fragment every two seconds,
  and `clip.json` stays in the `recording` state until both are closed.
- `kPSClipShaderSource` in `engine/recording/PSClipFormat.mm` packs frames into the movies and
  unpacks depth. The recorder and `prismshade-render` both use it.

## Consequences

- Depth reads back within about 0.011% wherever something was drawn, whatever the clip planes.
- `depth.mov` looks like a silhouette in a player. It is data, not a video to watch.
- Recording runs two encoders. The first frame holds the writer queue while they start, and
  the six buffers in flight for each movie absorb that at the rates Roblox presents.
- An interrupted recording plays to the last fragment of each movie. Readers use the frames
  present in both movies and in `frames.bin`.
- An encoder failure ends the recording, and the clip records the reason.
- The size and cost in game are measured in the R2 session and recorded in `docs/PLAYBOOK.md`.
