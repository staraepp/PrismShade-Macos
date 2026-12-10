# ADR 0028: Ray traced reflections start as a hybrid and begin by recording the game's draws

Status: accepted

Date: 2026-10-05

## Context

Screen-space reflections cannot show what is off screen, which is why they fade as the camera
looks up or toward a wall. The devs asked for ray tracing against the game's real scene, even
if it costs more, and chose a hybrid as the default with a full mode behind a toggle.

What is known:

- The high-performance repository has a recorder for this, merged in its pull request 35 into
  the branch `feat/full-size-effects`, not into its `main`. It records the game's draw
  calls and has never run inside Roblox, so how Roblox stores its meshes is not known: shared
  or private buffers, a vertex descriptor or vertex pulling, where per-draw transforms live,
  and whether draws are indirect.
- The runtime hooks pass boundaries and presents. It does not see individual draws or vertex
  bindings, which a ray tracer needs to build acceleration structures.
- On the devs' Apple M2 Pro, `supportsRaytracing` is true and the Apple 9 family, which has
  ray tracing hardware, is not supported. Hardware starts at M3.
- A ray tracer can find what is off screen, but not how it is lit. Shading an off-screen hit
  needs an approximation from vertex color and the sun, or surfaces seen in earlier frames.

## Decision

- The default mode is hybrid. Screen-space reflections run first, and rays are traced only for
  the pixels where they find nothing. The full mode, which traces every reflective pixel, is
  a toggle added after the hybrid. Neither mode exists yet.
- The first stage is the recorder, ported from the high-performance repository. It is inert
  unless `PS_GEOMETRY_CAPTURE=1`, and without it no method is swizzled. The launcher sets the
  variable from Game settings > Display > Ray traced reflections (experimental), which is off
  by default and applies from the next Play. The device hooks must run before the game
  builds its pipelines, so the choice cannot change while Roblox runs.
- The recorder writes `/tmp/prismshade_geometry.txt`, and its lines reach the session journal
  under the tag `geometry`. Snapshots at frames 120, 600, 2400 and 7200 list each render pass,
  the vertex layouts and function names of the busiest pipelines, and a sample of the
  first draws. A `FRAMES` line every 300 frames gives per-frame counts.
- PrismShade's own encoders are left out of the record. Work PrismShade does on a thread is
  bracketed with `PSGeometryOwnWork`, and the FX worker threads stay inside one for good.
  The high-performance repository did this through its camera probe, which this repository
  does not have.
- Later stages each need their own decision after the first capture from Roblox shows the
  mesh layout: building acceleration structures, the trace pass, and how off-screen hits are
  shaded.

## Consequences

- With the switch off nothing is hooked and the only cost is two thread-local counter updates
  around PrismShade's own hooks.
- With it on, every draw call of the game goes through a hook while it runs. The cost is small
  on most frames, since a frame that is not a snapshot only counts. It has not been measured
  in Roblox.
- Nothing changes on screen at this stage. The switch's text says so.
- The limits of ADR 0019 apply to every stage that adds GPU work.
- An M2 or older traces in software, so the full mode will be heavy there. The hybrid bounds
  the cost by how many pixels miss.
- Verified on the build machine's GPU with a synthetic scene of known draws, with the
  encoder inside an own-work bracket as the negative control. Not verified in Roblox.
