# ADR 0055: A preset can make effects' field of view follow the measured camera

Status: accepted

Date: 2026-10-14

Builds on [ADR 0010](0010-depth-as-on-windows-unless-a-preset-asks.md), whose pattern it
copies, and on the camera recovery of [ADR 0029](0029-ray-traced-reflections-trace-a-view-space-scene-and-distrust-it-until-the-depth-agrees.md).

## Context

Screen-space effects rebuild view-space positions from depth, so they need the camera's
vertical field of view. qUINT SSR takes it from a slider, `SSR_FIELD_OF_VIEW`, whose tooltip
says it "should match camera FoV". Barbatos SSR, SSR Lite and GI take it from `VERTICAL_FOV`.
Roblox's field of view is about 70 degrees vertical (measured 70.00 in a session) and the
camera recovery of ADR 0029 can read it every frame.

Community presets do not set 70. The devs' presets set qUINT SSR to 13.5 and 28.4, and Maxey's
Visuals presets use 35 to 40, tuned by eye with every other SSR value around that number. On
a real Roblox frame rendered headlessly with the devs' SSR preset, the reflection effect
(mean absolute difference from the unreflected frame) is 7.59 of 255 at the preset's 13.5
and 0.25 at the true 70. The glossy floor nearly disappears
(`out/reshade-parity/images/fov_follow_camera_rA1.png`). Replacing the number by
default would therefore make presets differ from ReShade on Windows for every preset that was
tuned this way, which is the opposite of what PrismShade is asked to do first.

## Decision

- By default an effect's field-of-view uniform keeps the number the preset sets, as it does on
  Windows.
- A preset can ask for the measured angle with `PrismShadeMeasuredFov=1` in its global
  section, switched under Follow the game camera in the overlay's Settings, Depth. Turning it
  off removes the key. Loading a preset applies its choice. ReShade on Windows ignores the key.
- Only float scalars named exactly `SSR_FIELD_OF_VIEW` or `VERTICAL_FOV` follow the camera.
  `fov`, `FoV`, `FEFoV` and `GI_FOV` in the library are fractions, lens settings or horizontal
  angles, so a guess from a name would put the wrong number in them.
- The angle is written into the uniform bytes uploaded to the GPU, after the uniform block is
  copied, held inside the slider range the effect declares. The uniform store, the sliders
  and the saved preset keep the numbers the person set, so the measured angle is never shown
  as a setting or written to a preset.
- Performance Mode compiles preset values into the shaders, so nothing uploaded reaches them
  and the angle is not applied there. Settings says so.
- The bridge reads the camera only while asked. The render coordinator asks each frame while
  a preset follows the camera (`PSRenderPass.mm`), and the collector then reads the first mesh
  or parts draw of each scene encoder for its camera, collecting no geometry. A camera
  older than 500 ms is not offered, so a menu or a loading screen falls back to the preset's
  number. This is the existing capture hook, so the game must be started with it: the
  launcher's Game settings, Display, "Measure the game camera (experimental)" sets
  `PS_GEOMETRY_CAPTURE=1` for the next Play, as the ray traced reflections switch does.
- The render core receives only numbers, through `ps_fx_set_measured_camera` (vertical field of
  view, near plane and aspect, all zero when there is no valid camera), so nothing
  Roblox-specific reaches the effects.
- The overlay's Settings, Depth page also shows that camera, whether or not a preset follows
  it. The page asks every frame it is drawn (`ps_fx_request_camera_readout`, lapsing a second
  after the last call) and the render coordinator reads the camera while a request is live, so
  nothing is read while the page is closed. It also offers Show depth view, which turns on
  ReShade's `DisplayDepth.fx` last in the render order. That is the same depth the effects read,
  so it shows what Real distances does to them; being an ordinary technique, the preset saves it
  while it is on.

## Consequences

- Nobody sees a change unless they turn the launcher switch and the preset's checkbox on.
  Following the camera replaces a tuned number, so a preset made for 13.5 needs its other SSR
  values retuned for 70 before it looks right.
- A preset written to follow the camera should be shared with that stated, since on Windows
  it uses whatever number it carries.
- The switch costs the hooks of ADR 0029's recorder (the hook calls and the journal lines
  of `prismshade_geometry.txt`) and, per scene encoder, one camera check.
- MXAO is not covered: qUINT's live path assumes a fixed 90 degrees with no field-of-view
  uniform, so there is nothing to bind.
- Verified here: the uniform rules and the copy-only write in unit tests with mutations, the
  preset key through the runtime check, the camera-only collector on the machine's GPU with a
  Roblox-shaped scene (reads 70.00 degrees and 0.1 near, collects no geometry, expires,
  forgets), and a headless render on a real frame: with the key and 70 the frame differs from the
  preset's by 7.35 of 255 on average; with the key and the preset's own 13.497, with no measured
  camera, and with no key but 70, the frame is bit-identical to the preset's.
- Verified in game, 2026-10-14 (Roblox 0.743, M2 Pro, public Baseplate, strict build
  `2d7099bc9107`, qUINT SSR alone, the devs' SSR preset): with the launcher switch's hooks on,
  switching to a preset with the key made the runtime log `FOV effects follow the measured
  vertical fov 70.00 degrees` within a moment, and back to the preset's own number logged `FOV
  no camera measured`, five times each over eleven preset switches. Frame time windows stayed at
  60 fps through the switches; the only bypass lines are the start-up compile and resize before
  the first frame, with no GPU fault and no new crash report. The picture changes
  consistently: over four captures each, the mid-distance floor is 13.8 apart from key to base
  against 5.5 between base captures and 3.2 between key captures (noise from moving avatars and
  the SSR jitter), and 10.8 of 255 brighter on average; the haze of the preset's 13.5 degrees
  gives way to a crisper grid at the true angle
  (`out/reshade-parity/images/fov_follow_camera_live_baseplate.png`). Not measured: the cost of
  the hooks as a frame time figure, other places than the Baseplate, and a preset retuned for 70.
