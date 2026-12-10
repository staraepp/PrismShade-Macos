# ADR 0029: Ray traced reflections trace a view-space scene and distrust it until the depth agrees

Status: accepted

Date: 2026-10-07

## Context

ADR 0028 chose real scene ray tracing, hybrid by default, and began with a recorder. The first
capture from Roblox showed that meshes live in a few pooled buffers in shared storage and that
each draw selects its mesh by an index byte offset and a base vertex. The high-performance
repository's verified layout research adds that the game draws most parts as instances of one
pipeline, with a u32 per instance in vertex slot 19 indexing a table of 112-byte records in
slot 9, and that the game keeps transforms for parts the camera does not see.

What a ray tracer can and cannot know here:

- The game gives no scene description, only draw calls. Every part of the traced world is
  therefore an inference from layouts that Roblox can change in an update.
- Terrain, characters and anything skinned are not in the traced world. Screen-space marching
  still sees them.
- The game's own depth buffer is the only ground truth about what is drawn this frame.
- An M2 or older traces in software. The cost per ray is high enough that a fixed ray count
  cannot be promised.

## Decision

- The bridge turns the scene pass's draws into a generic `PSRayFrame`: meshes, one instance per
  draw or per part with an object-to-world transform and a color, and a camera recovered from
  the game's view-projection matrix. All Roblox layout knowledge is in `PSGeometryScene` and
  `PSGeometryCamera`. The render core never sees it.
- The collector takes every pass that has the scene's shape, including the first, which clears
  and stores the multisampled target without a resolve. The grade's own signature needs a
  resolve target and matches only a later pass.
- The render core builds one bottom-level acceleration structure per mesh, cached, validated and
  revalidated, and a top-level structure for every frame in view space. View space is where the
  screen-space effects reconstruct positions, so a ray from a pixel needs no further transform.
- The trace is a compute pass that runs after the SSR march. In hybrid mode it traces only the
  pixels the march marked unresolved. In full mode it also traces pixels the march resolved and
  keeps the ray's hit when it is nearer than the march's by a margin. Only surfaces facing up
  are traced unless the devs choose all surfaces, because the game carries no material data to
  say which others are mirror-like.
- The measured vertical field of view replaces the assumed one while the camera is valid. The
  traced world is in true view space, so a depth reconstructed with a wrong projection cannot
  line up with it.
- The traced world is distrusted until the depth agrees:
  - A validation pass casts a camera ray through a grid of cells and compares the traced hit
    with the depth. When fewer than 40% of at least 24 cells agree and fewer than half miss
    entirely, the frame is not traced and the screen-space result stands.
  - Each part is judged by the same pass. A part the depth shows is not there, one that is in
    front of everything drawn, is set aside and rays pass through it. It comes back when the
    depth shows it again.
  - Thirty percent or more of the cells in front of the depth for eight traces in a row drops
    the parts remembered from earlier frames, as after a level change.
- The cost is governed. The trace's own GPU time is measured with a counter sample buffer. In
  automatic resolution a budget of pixels is raised or lowered to hold the trace between 1.4 and
  2.4 ms. A trace slower than 8 ms at the smallest size for 90 traces in a row, or three GPU
  errors, turns the feature off for the run and the reflections stay screen space.
- Off-screen hits are shaded from the part's color with an ambient share and a sky share, scaled
  by a light factor that follows the ratio of the frame's own color to the part color wherever a
  hit is also on screen. A hit that is on screen and visible takes the frame's own color.
- The device must report ray tracing support, and the shader kernels must build, or the module
  does not exist. The kernels are compiled into the main shader library at the existing
  deployment target.
- The controls are eight appended parameters (`rtMode`, `rtMaxDistance`, `rtLighting`,
  `rtDebugView`, `rtSurfaces`, `rtResolution`, `rtVisibleTolerance`, `rtGhostFilter`), a Ray
  tracing section and tab in the Reflections panel, and probes `PS_RT_MODE`, `PS_RT_DEBUG` and
  `PS_RT_RESOLUTION`. The launcher switch from ADR 0028 still gates collection.

## Consequences

- With the launcher switch off nothing is collected and the module does not exist. With it on
  and the mode off, collection stops and what was remembered is dropped.
- A part Roblox draws through a layout the collector does not know is missing from the traced
  world. Missing parts are harmless, because a ray that should have hit them finds nothing and
  the screen-space result stands. A part that is present but wrong is what the validation and
  the set-aside rule exist to catch.
- Only instanced parts have a stable identity. An ordinary mesh draw has none, so a mesh cannot
  be set aside; when meshes are in front of the depth, as the local avatar's are in first person,
  the gate closes the frame instead.
- Sky is not reflected on a ray miss. A miss is no reflection.
- The light factor is a calibrated approximation, not lighting. Off-screen hits can be too dark
  or too bright against what the game would draw there.
- Reflections of what is behind a flat floor's view are not possible: a ray from a flat surface
  keeps its horizontal direction. The gain is in things above the screen's top edge or beside it.
- Verified on the build machine's GPU: through the real kernels, a floor and a pillar with the
  depth and march metadata the game would give them, hybrid against full with a negative control
  that breaks the rule, a world the depth disagrees with, parts set aside and shown again, and a
  contradicting world asking for the memory to be dropped.
- In Roblox: see `docs/PLAYBOOK.md` for what was observed. Nothing here is verified on hardware
  other than an M2 Pro.
