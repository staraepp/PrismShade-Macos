# ADR 0064: Steady effects smooths what depth effects add

Status: accepted

Date: 2026-10-17

## Context

The devs saw grain and shimmer in SSR reflections and MXAO on close surfaces. qUINT SSR jitters
its rays with an 8x8 Bayer pattern read at the pixel position (`bayer(i.vpos.xy, 3)`) with no
time term, so the grain is fixed to the screen and crawls over surfaces as the camera moves. The
same preset shows it on Windows. qUINT's files are all-rights-reserved and presets belong to
their authors, so neither may be changed to hide it. The devs chose a switch that smooths what
those effects add, opt in, beside the other switches.

## Decision

- One switch, `SteadyEffects` in `ReShade.ini` `[PRISMSHADE]`, off by default, as the fifth
  tile of the simple view's switches card, centred under the other four, and in the Advanced
  view's Settings. `PS_STEADY_EFFECTS=1` or `0` overrides it for one launch without saving.
- It smooths techniques that read the depth texture, of effects whose file or technique name
  marks ambient occlusion, reflections or global illumination (`mxao`, `ssao`, `hbao`, `gtao`,
  `ssdo`, `ssr`, `reflection`, `rtgi`, `illumination`, `ambientocclusion`, or the words `ao`
  and `gi`). Depth-of-field effects never: smoothing their blur would undo it. Neighbouring
  smoothed techniques form one run when their noise repeats as often; any other technique
  between them ends the run, so a colour grade or sharpening is never smoothed.
- Each run is smoothed no wider than its noise repeats: four pixels for effects named `mxao`,
  whose samples are jittered over 4x4 pixels (`vpos % 4` in qUINT MXAO), and eight pixels for
  the rest, as qUINT SSR dithers its rays over 8x8 (`bayer(vpos, 3)`). So MXAO next to SSR is
  two runs.
- Before a run the image is copied; after it, the run's contribution, taken per channel relative
  to the colour underneath, is averaged over a box of the run's width across and then down, with
  half weights at the box's ends so a pattern repeating that often cancels exactly. Each
  neighbour is weighted by how far its distance is from the plane through the centre (2%) and
  how far its colour before the effects is from the centre's (0.25). The effects' noise is not in
  that image, so even surfaces are smoothed fully and edges are not smoothed across. The
  smoothed contribution is put back on the copy (`engine/render/PSSteady.{h,mm}`); alpha stays
  as the effects left it.
- With the game's camera this frame and the last, the result is blended 80% with the last
  frame's, reprojected through both cameras, where the distance found there matches within 5%
  and the value lies within what the 3x3 neighbourhood holds now. Without a camera it is never
  assumed that the same pixel shows the same point: the frame is smoothed in the image only.
  The camera comes from the geometry capture's camera-only mode, as for frame generation (ADR
  0062), which a saved switch turns on at load time; turned on during a session, it smooths over
  time from the next launch. A run whose techniques change, or a frame that was not smoothed,
  starts the history again.
- The kernels build in the background on first use; until they are ready, or when there is no
  depth, the effects' output is left as it is. The menu shows one line of what it smooths and
  how.

## Consequences

Effects and presets are unchanged. Fine detail in what the effects add, such as a sharp
reflection, softens over up to eight pixels (four for MXAO), and history adds a little lag to changes the
neighbourhood clamp lets through. The name list decides which effects are smoothed; an effect
named otherwise is not, and one that matches but adds sharp lines on purpose would be softened.

Measured on an M2 Pro at 1920x1018: 2.3 ms of GPU time a frame for an eight-pixel run, 1.7 ms
for a four-pixel one, and 4.0 ms for MXAO and SSR as two runs, with about 70 MB of textures (the
copy, two scratch textures and two history textures) and two more history textures a run.

Checked headless (`prismshade_steady_check`): an 8x8 Bayer-dithered darkening's error falls from
0.050 to 0.0016 with nothing leaking across a depth edge; random noise over ten frames falls from
0.0071 to 0.0035 with the camera; with the camera moving, reprojected history follows a ramp
(0.0014) where history read at the same pixel lags (0.0064) and leaves no trail. On two real
Roblox frames with paws' rains MXAO and SSR values (`prismshade_fx_reference_render`, no
camera), the average the effects add stayed the same (5.98 and 5.94, 10.49 and 10.49 levels)
while their pixel-to-pixel roughness halved (1.60 to 0.84, 1.32 to 0.68), and the dotted grain on
floors and walls was gone in zoomed crops.

In game on Baseplate (2026-10-17, M2 Pro, star's preset: MXAO, SSR, Blooming_HDR, Clarity, effects
after the UI, the switch saved on for the launch), the menu read "Smoothing MXAO, SSR in the image
and over time", so the camera reached it. With the camera still, switching it off and on showed
MXAO's dark streaks in a cape's folds evened out with the stripes kept sharp, and the
pixel-to-pixel roughness of the parts of the frame that did not move fell from 3.19 to 2.84. The
overlay showed 43 to 47 frames a second either way. Turning the camera, full screen and other
games were not compared.

The devs then found MXAO weaker with the switch on. On three real Roblox frames with star's MXAO
values alone, the eight-pixel box kept the average darkening but lowered its 90th and 99th
percentiles by up to 1.5 levels, spreading thin contact shadows; the four-pixel box keeps them
within 0.3 levels of no smoothing (cr6: 45.0 and 68.0 off, 44.3 and 66.7 at eight, 44.7 and 67.0
at four) with the same fall in roughness. In `prismshade_steady_check`, a two-pixel contact
shadow on a 4x4 jitter keeps 53% of its depth over four pixels against 27% over eight, while
the jitter's error falls from 0.041 to 0.006. With the switch off, MXAO and SSR render exactly
as before Steady effects existed. Not yet seen in game.
