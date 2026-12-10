# Recording and clip editor plan

Status: T1 to T4 done on 2026-09-29; T5 to T7 and T9 to T15 built and checked on the
host, and one recording from the game has been through the poster, the preview and the
launcher's export, as recorded and through a look; T8 waits for R5, and Checkpoint C waits
for the devs.
Date: 2026-09-30.

PrismShade records gameplay together with its depth from the in-game overlay, and the
launcher gets a simple editor that applies presets and effects to a recording afterwards and
exports it as a video. This document holds the decisions the devs made, what is still
unknown, and the ordered tasks. Decisions become ADRs as each part lands.

## Decisions

Made by the devs on 2026-09-29:

- Recording starts and stops from the in-game overlay.
- Live effects pause while recording. The recording is always the frame without
  PrismShade's effects, so any preset can be applied later, and the GPU time the effects
  used goes to the recording instead.
- Roblox's UI in recordings is a toggle. With it on, the recording is the presented frame.
  With it off, the recording needs a point in Roblox's frame where its final pass is done
  and the UI is not drawn yet; whether that point exists is unknown (R5). Until R5 finds
  one, the toggle stays on and says why.
- Game audio is a toggle.
- The first editor handles one clip: trim, look (preset and effect settings), before and
  after comparison, export.

Derived from the code and `docs/PLAYBOOK.md`:

- **What is recorded.** Effects at the default stage run on Roblox's scene before its final
  pass, which tonemaps and folds in per-place post effects, and that pass cannot be
  reproduced or inverted outside Roblox (PLAYBOOK, ReShade FX in game, 2026-09-24). A
  recording of the scene could never become the finished look. The recording is therefore
  the presented frame, after Roblox's composite and UI and before PrismShade's overlay:
  the point `PSFrameCapture.mm` already reads, the image Windows ReShade works on, and the
  stage ADR 0003 runs effects at. Its depth is the copy taken on the composite's command
  buffer (`ps_fx_snapshot_depth`), which was verified to belong to the presented frame on
  2026-09-25. Each frame also stores the clip planes `ps_fx_render` receives.
- **Pausing.** While recording, the engine bypass and the ReShade FX runtime skip every
  frame with a stated reason, and effects stay built so they return at once when recording
  stops.
- **Offline rendering reuses the game's code.** A helper process, `prismshade-render`, built
  by CMake from the same sources, decodes a clip and calls `ps_fx_render` with the recorded
  color, depth and clip planes at the after-UI stage. Presets therefore look the same as in
  game with Effects over UI on. A separate process keeps a shader compiler crash or GPU
  fault away from the launcher, and the runtime is one global per process.
- **The helper never touches the game's state.** It gets its own support folder, reads the
  Shaders folder and presets without writing them, never autosaves a preset, and keeps its
  own startup guard. "Save as preset" in the editor is the only write, and it is explicit.
- **Effect time is the recording's time.** `timer`, `frametime`, `framecount`, `date` and
  `random` come from recorded timestamps and a seed stored with the clip, so an export
  renders the same way every time. Effects that keep history render in order, starting a
  warm-up span before the in-point.
- **Audio.** The launcher, which runs in the menu bar while Roblox is open, captures
  RobloxPlayer's sound with a Core Audio process tap (`AudioHardwareCreateProcessTap`,
  macOS 14.2 and later per the SDK headers). PrismShade supports macOS 14.0, so the toggle
  is unavailable on 14.0 and 14.1 and says so. Frames and audio carry host-time
  timestamps and are aligned on export.
- **Storage.** A recording is a folder `~/Movies/PrismShade/Recordings/<date time>.prismclip/`:

  ```text
  clip.json     format version, sizes, pixel format, depth code, PrismShade and Roblox
                versions, UI and audio toggles, seed, frames recorded and dropped,
                state and stop reason
  color.mov     the presented frame, ProRes 4444, opaque
  depth.mov     depth as 16-bit log2 codes in the alpha of ProRes 4444, at its own size
  frames.bin    per frame of both movies: host time, clip planes, depth valid, drops
  audio.caf     when audio was on
  audio.json    audio.caf's state and host-time anchors
  game.json     the Roblox place and game it was recorded in, from Roblox's logs
  look.ini      the editor's look for this clip, a ReShade preset
  ```

  Exports go to `~/Movies/PrismShade/Exports/`. Recordings stay on the Mac; nothing is
  uploaded.
- **Architecture.** The recorder consumes generic frame data (color, depth, clip planes,
  time) and lives in `engine/recording/`; where the presented frame and its depth come
  from stays in the hooking layer. The helper is a second frame source for the same render
  code, which is the PrismBridge and PrismRenderCore boundary `AGENTS.md` asks for.

## Unknowns

Each is measured before the part that depends on it is built.

- **R1 Depth storage.** Depth is 32-bit float; raw at 1920x1080 and 60 frames a second it
  is about 500 MB/s. Candidates: 16-bit depth with lossless compression (Compression
  framework LZ4 or LZFSE); ProRes 4444 with depth in its alpha, which Apple describes as
  lossless up to 16 bits (not verified here); 10-bit HEVC of log depth, which is small but
  lossy, and whose error normals reconstructed from depth amplify. Measure size, in-game
  cost, and depth error, and compare qUINT SSR and MXAO rendered from stored depth against
  the original.
  - Result on the host, 2026-09-29, the devs' M2 Pro: ProRes 4444 keeps a 16-bit alpha
    exactly, so depth is stored as log2 codes in the alpha of `depth.mov` (ADR 0015) and
    reads back within 0.011%. Depth first shared the color movie's alpha, which made
    QuickTime and Quick Look show the clip as transparent, so color and depth are two
    movies. Size in game and the SSR and MXAO comparison are still to do.
- **R2 Recording cost in game** at 1080p, 1440p and native size (4480x2520 on a 24-inch
  iMac), with frame time from the existing fps and pacing logs. Decides a resolution cap.
  Scaling depth down takes one sample per pixel; averaging across edges invents depth.
- **R3 Offline match.** A pass-through export must equal the recording, and DisplayDepth
  rendered offline must match DisplayDepth captured in game at the after-UI stage.
  - Result on the host, 2026-09-30: before encoding, a pass-through export is exactly the
    decoded recording (`prismshade_export_check`). DisplayDepth against the game waits for
    a recording from the game.
- **R4 Audio.** Tap RobloxPlayer from the launcher: permission prompt, drift over ten
  minutes, and how the start and stop signal reaches the launcher (a file the launcher
  watches in the clip folder, or a socket).
  - Chosen 2026-09-29: the recordings folder's `.current` marker and a Darwin notification
    carry start and stop (ADR 0016, ADR 0017). On the host, a tap's `AudioDeviceStart`
    waits while macOS asks for permission and gives up after about three minutes
    unanswered (`docs/PLAYBOOK.md`). Roblox's sound, the question for PrismShade.app and
    drift are still to measure in game.
- **R5 A frame without UI.** Log the render passes and draws around the fmt=80 composite to
  see whether Roblox draws its UI in its own pass after the finished image.

R1, R2, R4 and R5 need Roblox running, so each run is agreed with the devs first.

## Tasks

Sizes: S is one or two files, M three to five. Every
task ends with `PS_PROFILE=strict ./tools/psdev verify`; tasks that touch the launcher also
run its type check and build.

### Phase 0: prerequisite

**T1 Effects keep building when a third frame size appears (S).** `create_permutation_locked`
evicts the entry it just added once a third size arrives, so effects never build for it.
The editor's preview size, the export size and a resized launcher window make three.
- Acceptance: a new size evicts the least recently used other permutation; effects build
  for every size in turn.
- Verification: a unit test that fails before the fix; strict verify.
- Files: `engine/reshade/PSFXRuntime.mm`, a test under `tests/unit/`.

### Phase 1: offline rendering proof (R3)

**T2 Offline runtime mode (M).** The runtime can start with its own support folder, no
preset autosave, its own guard file, and frame inputs set by the caller.
- Acceptance: in offline mode nothing under the game's `PrismShade/reshade` folder is
  written; time inputs come from the caller.
- Verification: unit tests on the settings plan; a run that lists file writes.
- Files: `engine/reshade/PSFXRuntime.{h,mm}`, `engine/reshade/PSFXUniforms.cpp`, tests.

**T3 `prismshade-render` renders one frame (M).** A command-line target that loads a color
image, a raw depth file and clip planes, waits until every enabled effect is built, runs a
preset through `ps_fx_render` at the after-UI stage, and writes a PNG.
- Acceptance: pass-through equals the input to the pixel; DisplayDepth shows the depth.
- Verification: both controls on a frame saved with `PS_FRAME_CAPTURE=1` and a depth dump.
- Files: `tools/render/` (new), `CMakeLists.txt`, `tools/psdev`.

### Checkpoint A

- The devs look at the offline DisplayDepth and a preset frame next to the in-game capture.

### Phase 2: recording in game (R1, R2, R5)

**T4 Clip folder writer (S).** Writes and reads `clip.json` and `frames.bin`, marks a clip
complete only after its streams are closed, and treats an incomplete clip as recoverable
up to its last whole frame.
- Acceptance: round trip of every field; an interrupted clip reads back to its last frame.
- Verification: unit tests.
- Files: `engine/recording/PSClipFormat.{h,cpp}`, tests.

**T5 Capture and color encoding (M).** From the present hook, before the overlay, the
presented frame and its depth copy go into a pool of reused GPU-shareable buffers; color
goes to a VideoToolbox hardware encoder on a background queue. Nothing waits on the GPU in
the present path. A frame with no free buffer is dropped and counted. A full disk or an
encoder error stops the recording and logs why. Started with an environment request first,
as frame capture is, so it can be verified before any UI exists.
- Acceptance: a 60-second clip plays in QuickTime; dropped frames are counted; frame time
  with recording on is measured against off (R2).
- Verification: one agreed Roblox session; `/tmp/prismshade_record.txt` with frame counts.
- Files: `engine/recording/PSRecorder.{h,mm}`, `engine/hooking/PSHooking.mm`, `CMakeLists.txt`.
- Built 2026-09-29 (ADR 0016). `prismshade_recorder_check` passes on the host, and the
  overlay preview host recorded 287 frames through the real present hooks with none
  dropped, packing 2560x1600 into 1728x1080 in 0.67 ms of GPU time on average. The Roblox
  session is still to do.
- An encoder idle for a minute took about 0.3 s to start, so a clip lost everything after
  its sixth frame until then; the recorder now wakes it before the clip's first frame
  (`docs/PLAYBOOK.md`). Taking every frame near 90 a second, a clip can still lose a few
  frames from its sixth while its own encoder sessions start, and the check presents its
  first frames at 30 a second for that. Whether six buffers in flight are enough when
  every frame is taken above 60 a second belongs to R2.

**T6 Depth stream (M).** The format R1 chose, written per frame beside the color.
- Acceptance: stored depth matches the depth copy within the bound R1 set; SSR and MXAO
  rendered offline from stored depth pass the devs' side-by-side look.
- Verification: the R1 comparison through `prismshade-render`.
- Files: `engine/recording/PSRecorder.mm`, `engine/recording/PSClipFormat.mm`.
- Built 2026-09-29 with T5: `depth.mov` beside `color.mov`. On the host, stored codes
  match the CPU's within one at the same size, at half size and at the depth's own
  smaller size. The side-by-side look waits for T10.

**T7 Record from the overlay (M).** A Record and Stop control in the simple and advanced
views, a red dot with elapsed time while recording, the Roblox UI and game audio toggles,
and the live-effects pause with the bypass reason "Recording". Not drawn into the
recording, since the overlay comes after the capture.
- Acceptance: effects pause at Record and return at Stop without rebuilding; the dot shows
  only while recording.
- Verification: preview host probe for the controls; one agreed Roblox session.
- Files: `ui/pages/PSRecordingControls.{h,mm}`, `ui/core/PSRecordingOptions.{h,cpp}`,
  `ui/pages/PSSettingsPage.cpp`, `ui/pages/PSSimplePage.mm`, `ui/pages/PSHomePage.mm`,
  `ui/core/PSOverlayPrefs.{h,mm}`, `ui/PSInput.{h,mm}`, `ui/PSOverlay.mm`,
  `engine/recording/PSRecorder.{h,mm}`.
- Built 2026-09-29. Record, and Stop with the time so far, sit at the end of the tab strip
  in both views, and Record closes the overlay. Settings holds the size (the presented
  size, or 2160, 1440, 1080 or 720 rows), the frame rate (30, 60 or every frame), game
  sound, an optional Record key, unbound at first, and the recordings folder with the last
  recording. While the overlay is closed, a red dot and the time show at the top left, or
  the top right when the OSD is there, and how the recording ended stays for six seconds.
  The Roblox UI toggle shows on and disabled, with R5's reason, until T8. Home in both
  views and the Record tooltip say effects are paused. The FX runtime is not called while
  recording, so `/tmp/prismshade_fx.txt` logs nothing then; `/tmp/prismshade_record.txt`
  has the start and stop.
- Checked in the preview host: `PS_OVERLAY_CLICK` pressed Record, which started a clip with
  the Settings choices and closed the overlay, and pressed Stop, which ended the clip with
  the reason "stopped from the overlay". Screenshots show each state, and recorded frames
  hold only the host's clear colour, so no overlay pixels reach a clip. The preview renders
  no effects, so that they return at Stop without rebuilding waits for the Roblox session.

**T8 UI-free recording, only if R5 finds a point (M).** Otherwise the toggle stays on and
explains why, and this task is dropped.

### Phase 3: audio (R4)

**T9 Launcher audio capture (M).** The launcher taps RobloxPlayer while a recording is
running and the toggle is on, and writes `audio.caf` with host-time anchors into the clip.
- Acceptance: audio stays within one frame of the video across ten minutes.
- Verification: a clap or sound-cue test in one agreed Roblox session.
- Files: `launcher/src-tauri/src/audio_tap.rs` (new), `launcher/src-tauri/src/lib.rs`,
  `launcher/src-tauri/Info.plist` for the permission text.
- Built 2026-09-29 (ADR 0017): `recording_audio.rs` follows the marker and writes
  `audio.json`, `audio_tap.rs` taps the process, and `caf.rs` writes `audio.caf`, with
  anchors to host time. The game reads `audio.json` about once a second and as the clip
  closes (`ps_clip_parse_audio`), and the overlay shows the sound's state and says when a
  clip was saved without it (`ps_recording_sound`). A control request ending in `audio`
  asks for sound, for scripted checks.
- Checked on the host: the launcher's tests, where the watcher answered the recorder's
  notification within a second, waited for a process with no sound, marked its clip as
  without sound when the marker went, and passed over a stale clip whose pid a newer
  process held, with no tap made; `prismshade_recorder_check`, where the marker named the
  clip, the notification came at open and close, and an `audio.json` written as the
  launcher would reached the status within a second and again as the clip closed; and the
  overlay preview, where Home read "Game sound: waiting for the PrismShade app" and then,
  after five seconds without an answer, "No game sound" in red, the indicator added "No
  game sound" or "Game sound: starting", and the saved clip's line ended "without game
  sound".
- Not checked: a tap that heard sound. The one run, a test tapping `afplay` from T3 Code,
  waited on macOS's permission question, which nobody answered (`docs/PLAYBOOK.md`).
  Roblox's sound through the tap, the question for PrismShade.app, and drift over ten
  minutes wait for the agreed Roblox session.

### Checkpoint B

- The devs record a clip in game with audio on and off; the clip folder opens; the
  measured recording cost is written into `docs/PLAYBOOK.md`.

### Phase 4: export end to end

**T10 Export a clip with a preset (M).** `prismshade-render export` decodes the clip, applies
a preset with recorded time and warm-up, trims to a frame range, and writes H.264 or HEVC
with AVAssetWriter, with the audio muxed when present.
- Acceptance: pass-through export matches the recording within codec error; the same
  export twice gives the same frames.
- Verification: both controls, and a comparison of two exports.
- Files: `tools/render/`, `CMakeLists.txt`.
- Built 2026-09-30 (ADR 0018): `PSRenderExport.mm` with `PSExportPlan.cpp`,
  `PSClipReader.mm` and `PSExportWriter.mm`, the runtime's `ps_fx_reset_history` and
  `ps_fx_depth_ready`, and `PSClipSound.cpp` for the sound. Effects prime on the first
  frame rendered with time held still, their history is reset, and every recorded frame
  from a second before the first exported one renders in order with its recorded clock.
  The output has a constant rate, by default the recording's cap, H.264 or HEVC, scaled
  down on request, with the sound placed by its anchors as AAC. Progress, a digest of the
  frames and cancelling are there for T15.
- Checked on the host with `prismshade_export_check` and a synthetic recording: before
  encoding, a pass-through export was exactly the decoded recording, and after it the
  worst frame was 39.0 dB, the loss all at a saturated square's edges; two exports through
  an effect that keeps history gave the same frames, starting from nothing; a trimmed
  export warmed up into the whole export's frames; effects read the recorded depth, frame
  numbers and timer; 60 frames a second showed each recorded frame twice; a scaled export
  lined up with the recording; HEVC came out as `hvc1`; an interrupted recording exported
  the frames its movies held; a cancelled export left nothing; and the sound heard with a
  white frame, on a sound clock 100 ppm slow, played within a millisecond of it. Removing
  the history reset, the recorded clock or 2 ms of sound placement each failed the check.
- Not checked: recordings from the game, and the R3 comparison of DisplayDepth rendered
  from a recording against DisplayDepth captured in game. Both wait for the agreed Roblox
  session, with the side-by-side look T6 left for T10.

### Phase 5: the editor in the launcher

**T11 Clips tab (M).** A library of recordings with a poster frame from the helper, length,
place and date; new clips appear when a recording stops; delete asks first; Show in Finder.
- Files: `launcher/src-tauri/src/clips.rs` (new), `launcher/src/pages/ClipsPage.tsx` (new),
  `launcher/src/App.tsx`, `launcher/src/api.ts`.
- Built 2026-09-30: `prismshade-render poster` (`PSRenderPoster.mm`), staged into the
  launcher by `tools/psdev launcher stage`; `clips.rs` with the listing, the game from
  Roblox's player logs kept as `game.json`, cached posters, Move to Trash and Show in
  Finder; `ClipsPage.tsx` under Play in the sidebar. Each clip shows its poster, length,
  game, date, height and size, a live length while it records, and notes for a clip that
  ended early or was interrupted and for sound that was off or is missing. The recorder's
  notification refreshes the page. Delete became Move to Trash, which asks first and can
  be undone from the Trash, and is refused while the clip records.
- Checked on the host: `prismshade_export_check` makes posters from its synthetic
  recording, at the default and a chosen frame, within the height asked for, and refuses a
  frame past the end; an ignored launcher test made a real poster through the launcher's
  code from that recording, in folders with spaces, and read it again from the cache
  without the renderer. The launcher's unit tests cover the listing, lengths, states, the
  game lookup against log lines in Roblox's format, and the poster cache; the sessions
  found in the Roblox logs on the development Mac were in order and did not overlap. The
  page was reviewed in the browser preview at 1060x700, dark and light, with five clips,
  none, and no renderer, including Move to Trash.
- Not checked: the page in the app window with recordings from the game, and a poster from
  one.

**T12 Preview (M).** The helper runs as a server over stdin and stdout; the editor opens a
clip, plays, pauses and scrubs at reduced size. Frames reach the web view as compressed
images first; if that is too slow, a native Metal layer in the launcher window replaces it.
- Files: `tools/render/`, `launcher/src-tauri/src/render_helper.rs` (new),
  `launcher/src/components/ClipEditor.tsx` (new).
- Built 2026-09-30: `prismshade-render serve` (`PSRenderServe.mm`), JSON lines over stdin
  and stdout; `render_helper.rs`, which keeps it running while a clip is open and starts it
  again if it stopped; `ClipEditor.tsx`, opened from a clip's poster, which plays on the
  recorded clock with the newest frame the renderer has sent, pauses, steps a frame and
  scrubs, with Space and the arrow keys too. Frames reach the web view as JPEG data URLs;
  a native Metal layer was not needed.
- Checked on the host: the export check drives `serve` through its synthetic recording
  (frame times, the white frame at the rows asked for, the moving square, refusals), and
  it failed when the server sent the next frame instead. The launcher's tests drive a
  stand-in renderer (answers, reasons passed on, a renderer that stopped starting again,
  an answer out of turn, a late close); an ignored test opened the first recording from
  the game through the real renderer and read its last frame. On that recording, 1920x1018,
  a 360-row frame takes about 38 ms, about 25 a second. The editor was reviewed in the
  browser preview at 1060x700, dark and light, with a mocked renderer at that speed:
  playback kept to the clock, and pause, steps, scrubbing, the end and Home behaved; clips
  can't be opened while recording or without the renderer.
- Not checked: the editor in the app window.

**T13 Trim, preset and before and after (M).** In and out handles, the preset picker over
the devs' presets, and a split view between the recording and the look.
- Files: `launcher/src/components/ClipEditor.tsx`, `launcher/src/components/` (new parts).
- Built 2026-09-30: `serve` takes a `look` and frames with `effects` and `before`, on the
  export's GPU path, now `PSClipFrames.mm`; `render_helper.rs` sets the look and sets it
  again when the renderer starts over; `ClipEditor.tsx` has the Look menu, Recording,
  Look and Split with a divider, a preparing chip and a line for effects that did not
  build, and `ClipTimeline.tsx` keeps the part between two handles, with I and O, and
  playback inside it. Two runtime fixes came with it: loading a preset now queues the
  effects it lists when `SkipLoadingDisabledEffects` held them back, which left a second
  look drawing nothing, and the summary counts techniques waiting for the startup guard,
  without which the preview called a look ready a few frames before it drew.
- Checked on the host: the export check drives looks through `serve` (Invert drawn on the
  first ready frame; Trail from no history, reset by a jump and kept by the same frame
  again; a null look turning effects off), and it failed without the reset on jumps and
  without the wait for the guard. The runtime check sees the guard count while the guard
  can't be written and none once it can. The launcher's tests drive a stand-in renderer
  through looks, progress, a refused look and a restart that sets the look again, and
  failed without that restart. The ignored test put the first recording from the game
  through Vibrance: ready in 0.32 s. The editor was reviewed in the browser preview at
  1060x700, dark and light, with a mocked renderer: the look prepares and then shows, the
  split drags and moves with the keys, handles drag with a real pointer to the frame under
  it, I and O set the kept part, playback starts in it and stops at its end, and nothing
  scrolls.
- Not checked: the editor in the app window, and heavy presets (SSR, MXAO) on a recording.
  The kept part is not saved with the clip; T15 hands it to the export.

**T14 Effect settings (M).** The helper sends each effect's uniforms with their annotations
(`ui_type`, range, step, items, label, tooltip); the editor draws switches, sliders, lists
and colors as the simple view does; the look saves to the clip's `look.ini`; "Save as
preset" writes a new preset.
- Files: `tools/render/`, `launcher/src/components/ClipEditor.tsx`, `launcher/src/components/`.
- Built 2026-09-30: `serve` takes `settings`, `technique`, `setting` and `save`, through
  `PSLookSettings.mm`, which lists techniques with the simple view's `PSSimpleEffectList`
  and derives each setting's control as the simple view draws it; `render_helper.rs` has
  the requests, the clip's `look.ini` (`CLIP_LOOK`), which the renderer then takes when it
  starts over, and `presets::new_preset_path` for Save as preset; the editor's Adjust
  button opens `LookPanel.tsx` beside the picture, with switches, sliders with unclamped
  numbers, lists, switches, colours, categories and resets. The clip keeps its look half a
  second after changes stop and on close, opens through it as "This clip's look", and loses
  it when None is chosen.
- Checked on the host: the export check lists a test effect's settings (a slider in a
  category with a tooltip, a list, a hidden setting and a timer left out, the technique's
  label), changes one and sees the frame and the saved preset follow, switches the
  technique off and on, and is refused a missing folder and an unknown setting; it failed
  when a change wrote nothing and when hidden settings were listed. The launcher's tests
  drive a stand-in renderer through the settings, the change requests, a saved look taken
  by a renderer starting over, and removing it, and check new preset names (taken names in
  any case, ReShade's settings file, unusable names, 120 characters counted as
  characters); the character count failed with bytes. The panel was reviewed in the
  browser preview at 1060x700 and 900x620, dark and light, with a mocked renderer: a
  dragged slider redraws the frame at each step and the look is kept once, after the last;
  resets, typed values past a slider's end, switches, a loading effect, a failed effect's
  reason, the colour control, Save as preset with a new and a taken name, None, reopening
  a clip through its look, and keys typed in the panel not reaching playback. Nothing
  scrolls.
- Not checked: the panel in the app window, and heavy presets (SSR, MXAO) adjusted on a
  recording from the game.

**T15 Export dialog (M).** Codec, resolution, frame rate, audio, progress and cancel.
- Files: `launcher/src/components/ClipEditor.tsx`, `launcher/src-tauri/src/render_helper.rs`.
- Built 2026-09-30: `clip_export.rs` runs `export` for the preview's clip and look with the
  kept frames, reports its steps as `clip-export` events, cancels with SIGTERM, holds one
  export at a time and stops it when the app quits; videos go to
  `~/Movies/PrismShade/Exports/` named after the game and never replace one. The editor's
  Export panel, `ExportPanel.tsx`, shares the column beside the picture with Adjust: the
  part and look, size, frame rate, H.264 or HEVC, game sound, a size estimate, progress with
  the time left, Cancel, and Play and Show in Finder when done. The look is saved into the
  clip before the export reads it, and a failed save stops the export. An export carries
  on when the editor closes and shows in any clip's panel while it runs.
- Checked on the host: the launcher's tests drive stand-in renderers through an export's
  progress, warnings and time, the arguments for each choice, a failure's reason, a cancel,
  a second export refused until the first ends, names that never replace a video or a
  partial one, and the folder shown; sending SIGKILL instead of SIGTERM, or keeping the
  running export after it ended, failed them. The ignored test exported 30 frames of the
  first recording from the game at 360 rows through the real renderer, as recorded (35
  frames at 60 a second, 3.8 s) and through Vibrance (1.4 s), with no partial file left.
  The panel was reviewed in the browser preview at 1060x700 and 900x620, dark and light,
  with a mocked export: choices and the estimate, preparing, frames with the time left,
  done, cancel, a failure's reason, leaving and reopening the editor during an export,
  another clip during it, a trimmed part, and a clip without sound or a frame-rate cap.
  Nothing scrolls.
- Not checked: the panel in the app window, an export of a whole recording from the game
  through a heavy preset (SSR, MXAO), and the video in other players.

### Checkpoint C

- The devs record, open, trim, apply a preset, adjust an effect and export, all from the
  overlay and the launcher.

### Documentation

- ADRs as each lands: the capture point and the live-effects pause (T5, T7), the clip
  format (T4), the render helper (T3), audio capture (T9).
- `docs/ARCHITECTURE.md` for the recorder and the helper, `docs/PLAYBOOK.md` for measured
  costs and verified behaviour, `docs/OPERATIONS.md` for building the helper,
  `docs/REFERENCES.md` for the Apple frameworks used.

## Risks

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Depth is too large to store losslessly at high sizes | High | R1 before T6; a resolution cap from R2 |
| Recording slows the game | High | Reused buffers, hardware encoder, drop instead of wait, effects paused |
| Offline effects differ from in game | High | Same code, after-UI stage, R3 controls before any editor work |
| No frame without UI exists | Medium | The toggle stays on and says why |
| Audio drift or no permission | Medium | Host-time anchors; recording continues without audio and says so |
| A heavy effect hangs the GPU during export, as in the 2026-09-28 panic | Medium | One command buffer per frame; the helper's own guard turns the effect off next time |
| Clips fill the disk | Medium | Free-space check before and during recording; size shown in the library |

## Open questions

- Microphone commentary as a second audio track: not chosen for now.
- A maximum recording length or size, and the default resolution cap, after R2.
