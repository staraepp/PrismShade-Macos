# ADR 0067: Frame generation uses the Performance build's stage

Status: accepted

Date: 2026-10-18

Supersedes the generator of [ADR 0062](0062-frame-generation-is-one-switch-and-fails-open.md); the switch, its
saved setting and its place in the menu stay.

## Context

The devs judged the MetalFX frame interpolation of ADR 0062 not good enough to ship, and judged
the frame generation of the Performance build (`prism-shader/prism-shade-high-performance`,
`engine/framegen/PSFrameGen.mm` at `32d84e6`) good. That stage needs neither MetalFX nor the
game's camera: it measures the gap between the game's presents, and while the game is at least a
quarter slower than the display it copies each finished frame into a ring of slots, builds a luma
pyramid and block motion against the previous capture, and shows the game on a layer of its own
at the display's rate with frames warped between captures.

## Decision

- The stage is vendored as `engine/framegen/PSFrameGenStage.{h,mm}` and
  `PSFrameGenStageMath.{h,cpp}`. Its local changes are marked `PrismShade:`: the menu's
  Frame generation switch (`ps_framegen_set_wanted`) replaces `PS_FRAMEGEN=1`, and the stage
  takes its layer away when the switch goes off while it shows, and pictures are planned at 60 a
  second at most: on the devs' 165 Hz display the stage planned one every 6.1 ms, about 60 a
  second reached the screen, most late, and the frames waiting behind them added about 100 ms.
- `PSHooking.mm` gives it the layer's own `nextDrawable` and a plain command-buffer present.
  Drawables of the stage's layer are tagged, and every present hook passes a tagged drawable
  straight to the original, so effects and the overlay never run on generated frames.
- The stage runs in each drawable present hook after the overlay is drawn. When it captures a
  frame, the present waits for the copy; when it says to drop, the game's frame is not presented,
  because the stage shows it later. It pauses while a recording runs, the menu is open or the
  window is covered.
- The MetalFX path stays built but does not run (`ps_frame_gen_present_wanted` returns false).
- The menu says frame generation is not recommended below 20 or above 60 frames a second, and
  the Advanced view's Home row carries the Frame generation and Steady effects switches.

## Consequences

- Frame generation no longer needs macOS 26 or the game's camera, and starts without a relaunch.
- The overlay is captured with the frame, so text drawn while the menu is closed (the OSD) is
  warped with the picture.
- Verified on 2026-10-18 only as far as the build, strict verify and a launch; the devs' in-game
  check is recorded in `docs/PLAYBOOK.md` when it happens.
