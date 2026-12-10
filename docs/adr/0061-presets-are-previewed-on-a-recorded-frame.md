# ADR 0061: Presets are previewed on a recorded frame

Status: accepted

Date: 2026-10-16

## Context

The Presets page is a list of names with the effects each one turns on. To see what a preset
does, the devs switch to it, start Roblox and look, which takes a minute per preset and cannot
be undone by anything but another minute. The clip editor already draws a recorded frame
through any preset, as recorded or beside the original, with the same renderer that exports
a recording ([ADR 0018](0018-exports-render-a-recording-the-same-way-every-time.md)). The
picture the devs want exists; it is only reachable one preset at a time, from inside a clip.

Drawing many presets on one frame raises three questions the editor never had.

- The clip renderer keeps one look at a time. Setting a look and asking for its frame is a
  pair, and two callers that interleave would put one preset's picture under another's name.
- Effects compile lazily, and one that never finishes would hold the lane, and the GPU, for
  every preset behind it.
- A recording whose movies are gone cannot be drawn, and every preset would fail the same way.

## Decision

The Presets page gains a Previews view beside the list. It draws the recording as recorded
and then every preset on one moment of one of the devs' recordings, as a grid. A tile opens
a large view with the recording beside the preset on a split divider and a Use button.

- **Frame source.** The devs' own recordings, newest first, with a moment picker. A bundled
  sample scene for the devs who have no recording is a later change; the empty state names
  how to record one until then.
- **One lane.** Every request, tile or large view, goes through `RenderLane`
  (`launcher/src/lookRenderLane.ts`), which runs one request at a time and does a request's
  set-look and ask-for-frame as one unit. The large view goes ahead of tiles still waiting,
  and a request nobody wants any more, because the moment or recording changed, ends
  without asking the renderer.
- **Give up.** A look that is still preparing after 45 seconds is given up on. Three looks
  in a row that give up stop the batch and leave the rest undrawn with a notice, since the
  effects, not the one preset, are the likelier cause. A recording that cannot be drawn as
  recorded stops the batch at once with its reason.
- **Roblox open.** No previews are drawn while Roblox is open, as the editor's batch would
  take the GPU from the game. The view says so and releases the renderer.
- **Pictures.** Tiles are 270 rows and the large view 720; effects run at the recording's own
  size either way, so the sizes do not count against the runtime's frame-size limit
  ([ADR 0019](0019-effects-have-hard-gpu-limits.md)). Finished tiles are kept for the session
  under the recording, moment, size, and the preset's path and modified time, so a preset that
  is edited is drawn again and one that is not is not. Redraw clears them. Effect files are
  not part of the key.
- **What it never does.** It does not change the active preset, write to the recording, or
  save a look. Use is the Presets page's own switch.

`Preset` carries the file's modified time in milliseconds, which the launcher reads from the
file system.

## Consequences

- A preset can be chosen by eye on the devs' own footage without starting Roblox.
- Opening the view on many presets keeps the renderer busy for as long as their effects take
  to compile, once for each, one after another. Heavy presets make that long.
- A preview is the frame from nothing, not what an export shows after its warm-up (see the
  clip editor's note in the PLAYBOOK), so an effect that builds up over frames, such as
  Trail, looks like its first frame.
- The picture of a preset whose effect file changed since it was drawn stays until Redraw.
- The batch and the lane are plain TypeScript with unit tests; the renderer's behaviour they
  rely on is recorded in the PLAYBOOK.

## Not decided here

Comparing two presets by their settings and a shared `.prismlook` file follow as their own
changes, as does the bundled sample scene.
