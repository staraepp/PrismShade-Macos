# ADR 0062: Frame generation is one switch and fails open

Status: accepted

Date: 2026-10-17

## Context

Roblox runs at 60 frames a second while the devs' main display refreshes at 165 Hz. The devs
asked for frame generation as one switch, beside Performance mode and Effects over UI, that
turns the whole module on or off.

MetalFX frame interpolation (`MTLFXFrameInterpolator`, macOS 26 and later) makes the frame
between two finished frames from both colors, the newer frame's depth and motion vectors. Roblox
gives no motion vectors, so they are worked out from depth and the two frames' cameras
(`engine/render/PSFrameGen.mm`, `prismshade_frame_gen_check`). The camera is read from the
scene's draws, which needs the geometry capture's device hooks, and those must be installed
before Roblox builds its pipelines, at load time.

## Decision

- One switch, `FrameGeneration` in `ReShade.ini` `[PRISMSHADE]`, off by default, in the simple
  view's switches card and in the Advanced view's Settings. `PS_FRAME_GENERATION=1` or `0`
  overrides it for one launch without saving.
- A saved switch turns on the camera capture at load time (`ps_geometry_capture_request`), in
  its camera-only mode. Turned on during a session that started without it, it says it starts
  the next time Roblox opens.
- At present time, after the effects and the frame capture and before PrismShade's overlay, the
  image about to be presented, the depth copied at the composite and the camera kept with that
  depth go to the generator. The generated image and a copy of the game's frame are copied into
  one of four slots of PrismShade's own textures, and the overlay draws its frame once more onto
  both, so an on-screen display item set to always show, such as the frame rate, stays on every
  image and is never moved by the generator.
- The pair is shown in a borderless child window of PrismShade's own laid over the game's layer
  (`engine/hooking/PSFrameGenLayer.{h,mm}`). It ignores the mouse and never takes the keyboard,
  so all input still reaches the game. A presenter queue of its own waits for the window's
  drawables, copies the slot in and presents the generated image, then the frame, each with
  `presentAfterMinimumDuration:` for whole refreshes of the window's screen, a quarter refresh
  short, so the pair fits in one game frame (`engine/render/PSFrameGenPacing.h`). The game keeps
  presenting its own drawables underneath, so its pacing is unchanged, and hiding the window
  shows them again. A frame that finds the next one already waiting is shown without its
  generated image, so a game frame that came early never leaves the window a frame behind; a
  frame that finds every slot in use is skipped rather than waited for.
- Two other ways were tried in game and failed. A spare drawable of the game's layer waited out
  the one-second drawable timeout each time, because the game's layer has none spare at present
  time. A layer of PrismShade's own inside the game's window was composited, but every drawable
  presented to it was dropped. Taking the window's drawables on the game's present thread
  worked, but waited up to a refresh for each.
- Nothing is generated, the window is hidden and the game's frame shows as before, when: the
  switch is off; the Mac cannot (older macOS, a GPU MetalFX does not support); the menu is open;
  a recording runs; Roblox's window is covered; the game already runs within two refreshes of
  the display; depth or the camera is missing for 30 frames in a row. A camera cut or a stall
  only starts the history again; the window keeps showing the game's frames meanwhile.
- The menu shows one line of state, and `/tmp/prismshade_scene.txt` gets a `FRAMEGEN` line
  every 600 presents with the counts of each reason and when the images reached the screen.

## Consequences

Anything that moves by itself, such as other avatars, is moved by the camera's motion only, so
it can smear between frames. Every frame reaches the screen about half a game frame later. The
interpolator costs about 6.4 to 8.6 ms of GPU time a frame at 1920x1018 on an M2 Pro, and the
four slots hold eight textures of about 8 MB each at that size. The generated image is never recorded
and never has the menu in it.

Measured in game on Baseplate, Roblox capped at 30 frames a second on a 60 Hz display, turning
the camera: of 600 frames, 592 generated images and all 600 frames reached the screen, none
dropped, each about 16.9 ms after the one before; the other 8 were shown without their
generated image to catch up. With the menu opened and closed, the window hid and came back.
Window resizing, full screen, a 120 Hz or faster display and mouse input through the window were
not tried in game.
