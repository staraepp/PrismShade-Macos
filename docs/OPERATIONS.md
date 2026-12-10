# PrismShade operations

## Build and test

```bash
./tools/psdev build
./tools/psdev test
./tools/psdev verify
PS_PROFILE=strict ./tools/psdev verify
```

Python 3 is required at configure time for the neural checkpoint generator. `verify` builds the
real target, runs host tests, validates repository/source-map consistency, compiles the Metal source
independently, and validates shell syntax. The
repository check also refuses an overlay control bound to a parameter that nothing outside
the parameter and UI code reads. CMake emits the compilation database under
`out/<profile>/` and links the selected profile at the repository root for editor tooling.

The supported profiles are:

| Profile | Purpose | Tests |
| --- | --- | --- |
| `development` | Daily optimized build with debug information | Enabled |
| `release` | Shipping local dylib | Disabled |
| `probe` | Invasive diagnostic experiments | Enabled |
| `strict` | CI-equivalent first-party warnings with `-Werror` | Enabled |
| `universal` | arm64 and x86_64 slices with the strict policy, what the launcher ships | Disabled |
| `x86_64` | Strict build and every host check as x86_64, under Rosetta on Apple silicon | Enabled |
| `tsan` | Thread Sanitizer on every target, for host checks; never launched in Roblox | Enabled |
| `asan` | Address and Undefined Behavior Sanitizers on every target, for host checks; never launched in Roblox | Enabled |

Select a profile with `PS_PROFILE=<profile>`. Builds target the host's architecture
(`PRISMSHADE_ARCHITECTURES`); `universal` sets both. `PS_PROFILE=x86_64 ./tools/psdev verify`
runs the checks as x86_64 where Rosetta is installed (`arch -x86_64 /usr/bin/true` works),
which exercises the x86_64 code on the Apple GPU only, never an Intel or AMD one.

Every built-in effect has an offscreen check: the lens flare, god rays, AO, SSR, GI, depth
of field and its focus metering, auto exposure, bloom, the composite, and the clarity,
sharpening and deband passes. It renders synthetic scenes on the GPU in RGB10A2,
RGBA16Float and BGRA8 (stepped depth, the same colors at Roblox-like distances from 5 to
300 studs, black, the brightest value the format holds, all sky, all near). Bloom, the
composite and the finishing passes run in RGBA16Float, where a non-finite value stays
visible. SSR runs with its defaults (hierarchical traversal, roughness blur, temporal
resolve over eight frames). The flare runs with halo, lens dirt and temporal smoothing on.
God rays hold the sun where the stepped scene's sky is, because the coordinator eases it on
the CPU from a readback the check does not run. History targets start as NaN, so a blend
that reads one before its first write fails. The check fails on:

- any non-finite output, or an effect that ignores the scene;
- an effect output that keeps its old size or turns non-finite after the window doubles
  mid-run and shrinks back;
- sharpening or one stop of exposure that changes nothing;
- a composite at defaults that is not an identity pass, also where it writes an RGB10A2 or
  BGRA8 scene itself, as it does with sharpening and deband off;
- sharpening written to such a scene that differs from the same pass into the RGBA16Float
  handoff by more than a step and a half;
- auto exposure that does not brighten black over bright.

It also checks what each effect is for, on geometry built for it:

- sharpening at 1 has to raise the contrast of a fine gray grating by a quarter;
- deband at its defaults has to leave at most 0.8 of the error of a ramp rounded to 8-bit
  steps and move a hard 0.25 edge by at most 0.01;
- AO has to darken the crease where the distant scene's box meets the floor by 0.02 and
  leave open floor at 0.98 visibility or more;
- depth of field focused on that box has to keep it sharp and leave the floor far behind
  and close in front with at most half its detail;
- SSR has to reflect the box, colored red, in the floor in front of its base and nothing in
  open floor;
- god rays have to fall at least 5% short behind a sky-colored pillar of geometry;
- lens flare ghosts have to land across the screen center from a bright spot;
- bloom has to glow around a bright spot without moving a far corner of the dim scene;
- a red grade offset has to leave the scene as it is at grade amount 0 and redden it at 1.

The trained neural path has its own GPU positive control and runs in `verify`:

```bash
out/strict/tests/prismshade_neural_check
```

It compares 4,096 samples with the trained CPU reference, then requires a finite nonzero correction
from the embedded checkpoint, a changed composite, sky preservation, disabled/invalid-camera bypass,
strict range separation, moving-camera temporal history, stationary cadence, present-token caching,
half-resolution inference and binary strict coverage. It does not measure live Roblox quality.

It renders on the GPU, so it is a host tool rather than part of `verify`:

```bash
out/<profile>/tests/prismshade_effect_check
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
   out/<profile>/tests/prismshade_effect_check
# Also sets every saved parameter, one at a time, to 0, -1, +-1e6, +-1e18 and +-3e38,
# in the stepped scene and the one at Roblox-like distances (about 3.5 minutes):
# the flare, god ray, AO, SSR, GI, DoF and auto exposure ones (and the sun position a
# fixed god ray anchor becomes) against the effect outputs, the clarity, sharpening and
# deband ones against those passes, and all of them through the composite with bloom,
# vignette, grain, both LUT slots, color grading, rim light and indirect light on (depth
# of field off unless its own values are swept, since it fades the depth effects on the
# defocused scene). Configs and Ctrl+click input on a slider accept any finite value.
# Every loop in these shaders is clamped, so no value can stall the GPU.
out/<profile>/tests/prismshade_effect_check --sweep
# Stale history: renders the stepped scene, then moves its box and warms the sky, and
# compares every frame with a run that only saw the moved scene. Prints how many
# frames the flare, god rays, AO, GI and SSR take to match again, and fails when one
# of the first four has not within 48 frames. SSR is reported only (docs/PLAYBOOK.md).
out/<profile>/tests/prismshade_effect_check --history
# GPU time of every built-in effect, bloom with the composite, and the finishing passes
# at 1920x1080 RGB10A2 with everything on, median and max of 64 frames. Each runs alone
# in its own command buffer; fails when one takes no longer than an empty buffer.
out/<profile>/tests/prismshade_effect_check --timing
# The same with saved parameters set by name (repeatable), so the cost of a setting is
# the difference between two runs; a stage a value switches off reads "not run".
out/<profile>/tests/prismshade_effect_check --timing --set rimEnabled=0 --set ssrSteps=32
```

The composite ends with `sqrt(saturate(...))`, and `saturate` turns NaN into 0, so a NaN
inside the grade reaches the screen as black and the sweep cannot tell it from a correctly
black result (on 2026-09-26 the only values that newly blacked out pixels were a vignette
or grain of 1e6 and more and SSR or GI debug views past their list, all expected); through
the composite, the sweep mainly shows that no value causes invalid GPU access when run
under the validation layers. The flare, god ray, SSR, bloom,
composite, clarity, sharpening and deband bindings in the check mirror the render
coordinator, which still encodes those passes itself; a change to their inputs or
resources there needs the same change in `tests/render/PSEffectCheck.mm`.

## Sign and launch

Client preparation belongs to the selected runtime loader (`PS_LOADER`, default
`dyld-insert`). Loaders, their contract, and how to add one are described in
[build/loaders/README.md](../build/loaders/README.md). Preparation may modify
`/Applications/Roblox.app` and is never part of a build or test.

```bash
./tools/psdev loader list
./tools/psdev loader status
./tools/psdev loader prepare
```

For `dyld-insert`, preparation is the ad-hoc re-sign described in
[SIGNING-NOTES.md](../build/loaders/dyld-insert/SIGNING-NOTES.md); repeat it after a Roblox
update.

Persistent mode (ADR 0058) keeps the runtime in a Roblox opened any other way. It adds a weak
load command for the staged runtime to `RobloxPlayer`, so Roblox starts without PrismShade
when the file is missing. The launcher's Settings page switches it; from a terminal:

```bash
./tools/psdev loader persist [dylib]       # defaults to the staged runtime
./tools/psdev loader persistent-status [dylib]
./tools/psdev loader unpersist
```

All three refuse while Roblox is open. A Roblox update replaces the bundle and so removes the
command; persist again, or press Play, which sets it up on the way when the switch is on. The
controls (`tests/loaders/`) run in `tools/psdev verify` and use toy programs and a fake bundle,
never a real client.

Run the canonical verified development launch:

```bash
./tools/psdev run
```

`tools/psdev run`, `tools/psdev dev-run`, and `build/dev-run.sh` reach the same one-shot
stop, prepare-if-required, strict verification, dylib signing, launch, and positive-control
workflow. It defaults to `PS_PROFILE=strict`,
terminates the known Roblox executables gracefully before using a forced stop as fallback,
and clears every known diagnostic before launching. Dylib signing, the load banner
including the loader name, the CAMetalLayer hook control, exact executable identity, an
eight-second stability window, and Metal validation are fatal gates. The runner matches the load banner to the PID
it launched, so an inherited crash-handler banner or unrelated Roblox process cannot satisfy
the control.

The Metal validation gate reads what Metal prints in Roblox's output; the validation layers
themselves are off unless the environment turns them on, which the loader passes through to
Roblox:

```bash
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 ./tools/psdev run
```

The gate ignores the layers' "Validation Enabled" banners. This has not been tried in game:
Roblox's own Metal calls are validated as well, so a report can come from Roblox rather than
PrismShade, and frames run several times slower.

Select a different artifact with `PS_PROFILE=<profile> ./tools/psdev run`. For a deliberately
unchecked launch of an artifact that was already built and signed, invoke `build/launch.sh`
directly with `INJECT_DYLIB=<absolute-path>`; it forwards to the selected loader's `launch`.

## Inspect a game

```bash
./tools/psdev game inspect "/Applications/Some Game.app"
./tools/psdev game inspect --json "/Applications/Some Game.app"
```

The inspector reads a game bundle without launching it or changing it. It reports the code
signature (ad hoc, developer signed, Mac App Store, Apple, or none), whether the hardened
runtime is on, the entitlements that decide loading (`get-task-allow`,
`allow-dyld-environment-variables`, `disable-library-validation`), the architectures, clues
about how the game draws, and a verdict with warnings. Rules and limits are in
[ADR 0036](adr/0036-games-are-inspected-before-the-runtime-loads.md). The launcher exposes the
same report through the `inspect_game` command. Unit tests live in
`launcher/src-tauri/src/game_inspect.rs` and run with `./tools/psdev launcher test`.

### Load into a game

The `game` loader ([build/loaders/game/loader.sh](../build/loaders/game/loader.sh)) runs the
inspector and then loads the way the report's delivery says: `dyldInsert` sets
`DYLD_INSERT_LIBRARIES`, `debuggerAttach` attaches with LLDB after the game's own launcher hands
over. Select it with `PS_LOADER=game` and name the game with `PS_GAME_APP=/path/Game.app`.

```bash
PS_LOADER=game PS_GAME_APP="/Applications/Some Game.app" ./tools/psdev run
```

When the report asks for a re-sign, `prepare` prints the warnings and changes nothing until it
is run again with `PS_CONFIRM_RESIGN=1`. It records the original signature under
`~/Library/Application Support/PrismShade/resign-records/` first. A game the inspector blocks
(anti-cheat, Mac App Store, system apps) is never prepared or launched.

A toy hardened app was re-signed and loaded a test library. The Sims 4 (ad-hoc, `debuggerAttach`,
`PS_HANDOFF_ENV=EALaunchCode`) was launched on 2026-10-09 on an M2 Pro: the runtime attached
after the EA app handed the game over, the load banner read `loader=game`, the drawable and
present hooks installed, and the overlay, the effect compile card and the colour effects of the
active preset drew over the loading screen and the game at 100 to 150 fps. That run had no game
profile, so depth was not available (`withoutDepth` equals the present count).

The loader sets `PS_GAME_PROFILE=game`, which selects the process's own game profile
(`engine/gameprofile/`) or the generic one. A profile names the colour formats a scene pass may
have, the depth convention and the settings folder: Roblox keeps `PrismShade/`, the Sims 4 uses
`PrismShade/games/the-sims-4` and any other game `PrismShade/games/<process name>`. LUTs and the
Shaders folder stay shared. The Sims 4 profile (BGRA8 scene) has unit tests but has not run in
game, and its depth convention is not measured: read it from the DEPTHATT lines in
`/tmp/prismshade_depth.txt` and `/tmp/prismshade_rce.txt` before setting `depth_reversed`. Only
the Sims 4 has gone through this loader, and the `dyldInsert` path has only run on the toy app.

### PrismShade Games app

```bash
./tools/psdev games dev     # tauri dev with the staged runtime
./tools/psdev games test    # typecheck, vitest, a frontend build and cargo test
./tools/psdev games build   # universal app under out/games
```

`games/` is a separate Steam-library-style app for games ([ADR 0037](adr/0037-games-get-their-own-library-app.md)).
It scans the usual game folders, lets the devs add any `.app`, shows each game's inspection and
starts it through the `game` loader, asking before any re-sign. The library lives in
`~/Library/Application Support/PrismShade Games/Library.json`. Its binary also answers
`--json <Game.app>`, which is how the loader finds an inspector when the app runs it. The
interface was checked in a browser preview with mocked commands (`npm run dev` in `games/`, open
the page on port 1421; `?preview=empty` shows the empty library). A real launch from the app has
not been run.

Opened from a mounted disk image, the app becomes an installer ([ADR 0038](adr/0038-games-app-installs-itself-from-its-disk-image.md)):
Install, Update or Reinstall copies it into `/Applications` (or `~/Applications`), stages the
runtime and optionally adds games. Preferences are in `~/Library/Application Support/PrismShade Games/Settings.json`.
The browser preview has a demo bar and these scenes: `?preview=onboarding`, `installer`,
`installer-update`, `installer-reinstall` and `noruntime`. Settings has Restart onboarding. The
real install copy and a notarized games disk image have not been run.

The interface is built on Motion, Paper Shaders, Radix and Geist ([ADR 0039](adr/0039-games-app-uses-shader-and-element-libraries.md)).
`Settings.json` also holds `animatedBackground` and `animations` (`full` or `reduced`). The app
icon is rendered from `games/branding/app-icon.svg` with `node branding/render-icon.mjs` run in
`games/`. The shaders have only been seen in a browser preview, not in the Tauri window. On an
Intel Mac the first run starts with the animated backdrop off and every shader draws smaller and
slower ([ADR 0046](adr/0046-games-app-draws-lighter-shaders-on-intel-macs.md)); `?intel` in the
browser preview shows that path. It has not been timed on Intel hardware.

The games app watches the games it started: a game that stops drawing for 20 seconds and is
waiting on the GPU is quit after about 40 seconds (ADR 0048; Settings toggle, log in
`~/Library/Application Support/PrismShade Games/Watchdog.log`). For a game started through the
loader without the app, run `tools/psdev game guard "<Game.app>/Contents/MacOS/<executable>"` in
another terminal first. It has only been tried against a fake stuck game.

In games other than Roblox the runtime also pings the GPU each second and ends the game after 8
unanswered seconds (ADR 0049; `PS_GPU_WATCHDOG=0` turns it off). The Sims 4 gets colour effects
on the presented image, plus the game's own depth for the depth effects (ADR 0050, `PS_OBSERVE_DEPTH=0`
turns that off); its profile names no scene format, so nothing is graded as a scene.
Quit the EA app before a launch that changes any `PS_` variable: the game takes the EA app's
environment.

Each game page shows a Last session card read from the runtime's journal in
`~/Library/Logs/PrismShade/Sessions` (ADR 0047). The game loader appends to
`DYLD_INSERT_LIBRARIES` and re-signs every Mach-O file it finds. Roblox Studio re-signs as a
scratch copy and reads as ready, but has not been launched; see `docs/CROSS-GAME-RESEARCH.md`.

## Launcher

The launcher app lives in `launcher/`. Building it needs Node.js with npm and Rust through
rustup; `tools/psdev` also looks in `~/.cargo/bin`. Its build products stay under
`out/launcher/`.

```bash
./tools/psdev launcher stage   # strict verify, then copy the runtime, its identity and
                               # prismshade-render
./tools/psdev launcher dev     # stage, then run the app with live reload
./tools/psdev launcher test    # type check, interface logic tests (Vitest), interface
                               # build, Rust unit tests
./tools/psdev launcher build   # stage, then build PrismShade.app and the disk image
```

Only one launcher runs at a time, the installed app and a `launcher dev` copy included: a
second copy closes at startup with a line on its standard error. Quit the one that is
running before starting another.

`PS_PROFILE` selects the profile of the bundled runtime. The default is `strict`, the
profile `tools/psdev run` verifies in game. `launcher test` stages only when nothing is
staged yet.

The launcher declares macOS 14 as its minimum (`minimumSystemVersion` in
`launcher/src-tauri/tauri.conf.json`), and the runtime and its Metal library are built for
the same floor (`CMAKE_OSX_DEPLOYMENT_TARGET` in `CMakeLists.txt`). `launcher stage` reads
the runtime's `LC_BUILD_VERSION` with `xcrun vtool -show-build` and refuses, before
anything staged changes, a runtime that needs a newer macOS than the launcher declares.
Loading on macOS 14 itself has not been tested; the builds only prove that nothing needs a
newer system.

`launcher build` writes
`out/launcher/target/universal-apple-darwin/release/bundle/macos/PrismShade.app` and
`out/launcher/target/universal-apple-darwin/release/bundle/dmg/PrismShade_<version>_universal.dmg`.
Both are ad-hoc signed and not notarized, for local checks; testers get the notarized image
from `launcher release` below. The app, the runtime and the
clip renderer carry arm64 and x86_64 code, so an Apple silicon or an Intel Mac, and either
Roblox, loads them (ADR 0022); it needs both Rust targets (`rustup target add
x86_64-apple-darwin`). A runtime without a slice for the Roblox in use stops Play before
anything changes. On Intel and AMD GPUs recording and clip export refuse with the GPU's name.
On a tester's Mac:

1. Open the disk image and drag PrismShade to Applications.
2. Open PrismShade. A notarized image opens without a warning. An ad-hoc build from
   `launcher build` is refused the first time: open System Settings, Privacy & Security, and
   press Open Anyway beside the PrismShade message. On this first launch PrismShade pulls the
   overlay's Jua font from `google/fonts` into `~/Library/Application Support/PrismShade/fonts`
   (`launcher/src-tauri/src/overlay_fonts.rs`), which needs the network once; offline, the
   overlay draws in Roboto until the next launch finds the font.
3. Press Play. The first Play, and the first after each Roblox update, re-signs Roblox. If
   macOS blocks that, turn PrismShade on under Privacy & Security, App Management, and
   press Play again. The launcher explains this step when it happens.
4. The first Play with anything on the Game settings page asks for an administrator
   password once, so PrismShade can edit Roblox's root-owned `ClientSettings` folder.
5. The first recording with Game sound on makes macOS ask whether PrismShade may record
   system audio. Allow it. Until it is answered the clip's sound waits, for about three
   minutes at most, and the overlay shows "Game sound: starting".

### Backgrounds and motion

Appearance offers Aurora, Glass, Waves, Solid, Picture and Video backgrounds. A first run gets
Aurora, a slow mesh of shades of the accent with film grain, drawn by Paper Shaders. A first run on
an Intel Mac gets Glass instead, and the Appearance page turns Aurora on there; saved settings are
never changed (ADR 0056). The launcher reads the processor name through the `is_intel_mac` command.
On Intel the mesh draws at 40 percent of the pixels and 60 percent of the speed.

Aurora, Waves and the video backgrounds hold still while Roblox runs, while the window is hidden
and under Reduce motion. Without WebGL the Aurora is a still gradient in the same colours. Pointer
motion (game tiles that lean towards the pointer with a faint highlight, a hero card that stays
still and carries only the highlight, the Play button that leans a few pixels towards it, the
sliding highlight in the sidebar and in choices) uses Motion, and it stops moving under Reduce
motion. The setting is read when the window opens, so a change in System Settings applies after the
launcher restarts.

To look at it without Tauri, run `npm run dev` in `launcher/` and open
`http://localhost:1420/?preview=ready`. Add `&lowpower` to preview an Intel Mac. The preview
keeps its settings in the browser's local storage, so clear it to see a first run again.

### Notarized release

`./tools/psdev launcher release` writes the disk image for testers, signed with a Developer
ID, notarized by Apple and stapled, so macOS opens it without the Open Anyway step. It needs:

- a Developer ID Application certificate in the login keychain, found automatically when
  there is exactly one, or named in `PS_SIGN_IDENTITY`;
- notary credentials, made once in the devs' own Terminal with an app-specific password
  from account.apple.com (not the Apple ID password) for the Apple ID of the Developer
  Program membership: `xcrun notarytool store-credentials "prismshade" --apple-id <that Apple
  ID> --team-id <Team ID>`. `PS_NOTARY_PROFILE` names a different profile. The script stores
  and reads no secret, and checks the profile before it builds anything.

It runs `launcher stage` with every binary signed with the identity, the hardened runtime and
a secure timestamp, builds the app with `launcher/src-tauri/Entitlements.plist` (audio input
and camera, matching the usage descriptions in `Info.plist`), refuses to go on unless each
Mach-O file carries that identity, the runtime flag and a timestamp, has Apple accept the app
and staples it, builds the disk image again around the stapled app with Tauri's own script and
the layout in `tauri.conf.json`, then signs, notarizes and staples the image and asks
Gatekeeper about it. `PS_NOTARY_DRY_RUN=1` rehearses everything except Apple's part and names
the image `NOT_NOTARIZED`. The image is
`out/launcher/target/universal-apple-darwin/release/bundle/dmg/PrismShade_<version>_universal.dmg`.

On 2026-10-01 (revision `b7d71d265691`) Apple accepted the app (submission
`2f7e93d0-b0df-43b3-b317-c03e2f12d887`) and the image (`d0aec30e-4146-4336-92d8-52bdf16cec25`).
`spctl` accepted both, the image and the app inside it mounted from it, as Notarized
Developer ID, `stapler validate` passed for both, and the launcher, the runtime and the clip
renderer each held x86_64 and arm64 code. Not verified: running the hardened, notarized app
(Play, the Roblox preparation, game sound capture), installing it on another Mac, and any
Intel Mac.

### Intel tester checklist

The universal build has run only as x86_64 on an Apple GPU, so an Intel Mac is where its
real behavior first shows (ADR 0022). Ask the tester for a Mac on macOS 14 or newer and the
Intel Roblox from roblox.com, then have them:

1. Install and open PrismShade as above, press Check on Home, and press Play with one
   simple effect enabled. A refusal naming the architectures means that copy of the
   launcher is not the universal build.
2. Press F8 in game to open the overlay, turn the effect on and off, and resize or
   fullscreen the Roblox window. Black frames, a frozen game or a macOS restart are the
   failures to report first; ADR 0019's limits should pause effects on a slow GPU, and
   ADR 0024's check keeps them off at a frame size the game has left no GPU memory for (the
   BYPASS line in the journal says so, and the heartbeat's `gpu_allocated` shows how full the
   card was).
3. Try depth effects (AO, depth of field, SSR) separately from color effects. The first
   Intel run may show only color effects working if depth does not survive; the log says
   why. The journal's `DEPTHRESOLVE` line (ADR 0025) says whether the GPU honoured the Max
   depth resolve and what the probe read; `failed` or `unavailable` there is the reason depth
   effects are off.
4. Press Record. Recording and clip export are expected to refuse on an Intel or AMD GPU and
   name it; anything else is worth reporting. The Statistics page shows no GPU time per
   technique on these GPUs (`GPU TIMES unavailable` in the log), by design (ADR 0026).
   A `GPU frame with effects discarded by a GPU reset effects did not cause` line means
   macOS restarted the GPU for another reason; effects stay on.
5. Open Diagnostics and press Save logs for the devs; send the zip it makes. It holds the
   report (the Mac model, CPU, macOS build, the runtime's load banner and a `GPU name=...`
   line with the GPU, whether its memory is shared with the CPU, and whether the runtime ran
   as x86_64), the newest session journals (ADR 0023: memory, swap, memory pressure and the
   GPU's allocation every 5 seconds, and whether the session ended normally), the launch log
   with how Roblox ended, and Roblox, PrismShade and panic reports from the last four days.
   Copy report gives the report alone. The journals replace asking for
   `/tmp/prismshade_pacing.txt`, where `SCHEDULER unavailable reason=unsupported-cpu
   cpu=x86_64` is the expected line; it is in the journal under the `pacing` tag.

What the devs should look for in the reply: the GPU line (integrated Intel, or AMD
discrete, or both on a MacBook Pro, where Roblox picks one), `Metal validation` messages in
the effects log, X-prefixed shader errors, and the effects log's per-technique GPU times,
which an Intel GPU that cannot sample timestamps reports as unavailable.

The disk image window uses `launcher/src-tauri/dmg/background.tiff`, a 1x and 2x render of
`launcher/branding/dmg-background.svg` in the bundled Jua font. After changing the SVG, run
`npm run branding` in `launcher/` and commit the new TIFF. The 3D logo on Home,
`launcher/src/assets/3d/logo.glb`, comes from `launcher/branding/logo-3d.py`; after changing
it, run `npm run logo` in `launcher/` (Blender 5.1 in `/Applications`, or set `BLENDER` to
its executable) and commit the new file. The export is byte-for-byte repeatable. The Roblox
cursor packs in `launcher/src-tauri/resources/cursors/` come from
`launcher/branding/generate-cursor-presets.swift`.

Play runs the loader contract (status, prepare only when status fails, then launch), waits
for the runtime's load banner and hook control for the launched PID as `tools/psdev run`
does, and then hides to the menu bar. Choices on the Roblox pages (cursor, font, game
settings, mods) go into Roblox just before launch and come out when Roblox exits (ADR 0005),
so Roblox opened from the Dock gets none of them (with persistent mode on it still loads
PrismShade, ADR 0058). Game settings from Roblox's own menu, such as
the frame-rate cap, are set in `~/Library/Roblox/GlobalBasicSettings_<version>.xml` the same
way; one changed in Roblox during the session is kept (ADR 0008). If the launcher quits or the Mac restarts while
Roblox runs, the next launcher start or Play restores Roblox. The saved choices live in
`~/Library/Application Support/PrismShade/Roblox`, and `Roblox/Session/applied.json` exists
only while changes are in Roblox. When a session can't be put back, Play stops with the
reason and keeps `Roblox/Session`; after reinstalling Roblox, Start fresh on the failure
card moves it to `Roblox/Session set aside <seconds>`. Every file the launcher writes into Roblox goes through a
hidden `.<name>.prismshade-partial` sibling renamed over it, so a launcher killed mid-write
leaves the old file or the new one, never a truncated one. What the launcher does goes to the
global log, `~/Library/Logs/PrismShade/global.log` (ADR 0059), and the runtime Roblox loads is
copied to `~/Library/Application Support/PrismShade/Runtime/PrismShade.dylib` before each launch.

Discord presence (ADR 0007) needs a Discord application of the devs' own. Create one at
<https://discord.com/developers/applications>; its name is what Discord shows after
"Playing". Under Rich Presence, Art Assets, upload the logo with the key `prismshade`. Put
the Application ID in `APPLICATION_ID` in `launcher/src-tauri/src/discord_presence.rs` and
rebuild; Settings then shows "Show on Discord", off until turned on.

For interface work without Tauri or Roblox, run `npm run dev` in `launcher/` and open
`http://localhost:1420/?preview=<state>` in a browser. The states are `ready`, `missing`,
`open`, `unprepared`, `readonly`, `noruntime`, `nopresets`, `preparing`, `loading`,
`updating` (Roblox handed the launch to its updater), `persistent` (Keep PrismShade in Roblox is
on and holds), `persistentlost` (on, and an update took it out), `persistentunsupported`, `persistfail`
(turning it on fails), `playing`, `closedCrash`, `fresh` (no Roblox choices or clips yet), `intel` (an Intel-only
Roblox against a runtime built for Apple silicon only, as the overview reports it), `norenderer` (a build without the clip renderer), and
every failure kind in
`launcher/src/api.ts`. Play walks through the launch phases, and file pickers answer with
made-up paths. A painted wallpaper and a CSS blur stand in for the native glass,
so the preview only approximates the window's material.

## Overlay preview

```bash
./tools/psdev preview [home|settings|depth|statistics|log|about] [output.png]
```

Builds the profile, then renders the overlay without Roblox: a small Metal host
(`tests/preview/PSOverlayPreview.mm`) runs with the dylib inserted and
`PS_OVERLAY_VISIBLE=1`, presents a few frames, and writes the last one to
`out/<profile>/preview/<page>.png`. Interface preferences and the ReShade folder come from
a throwaway home directory, so the devs' own settings and presets are never read or
changed. No scene is detected, so no effect ever renders in the preview; the runtime still
discovers and compiles effects for a 1920x1080 frame (`PS_FX_LIST_WITHOUT_FRAMES=1`) so the
effect list and variable editor fill in. Point it at effects with
`PS_FX_EFFECT_PATHS="<folder>/**"` and at a preset with `PS_FX_PRESET=<file>`, and raise
`PS_PREVIEW_FRAMES` (default 40 frames of about 16 ms) to give compiles time: about 2400
for a whole effect library. `PS_OVERLAY_TAB=<N>` shows effect N's section in the variable
editor, counting effects from 1 in discovery order, and `PS_FX_SHOW_ALL_VARIABLES=1` shows
every compiled effect's section and scrolls one page per frame, so one run draws every
widget of the library; `/tmp/prismshade_ui.txt` gets one `effect drawn` line per effect
and `variables probe reached end` when the scroll finished. `PS_PREVIEW_BACKING_SCALE=1`
previews a non-Retina display (the default is 2). `PS_PREVIEW_SUPPORT=<folder>` copies that
folder into the throwaway support folder first, so an `interface.ini` with `backgrounds/`
or `themes/` beside it can be previewed without touching the devs' own, and
`PS_OVERLAY_THEME=<name>` applies a theme from the Theme list for that run without saving
it (`theme applied` in `/tmp/prismshade_ui.txt`). The preview never opens the first-run
walkthrough by itself; `PS_OVERLAY_WALKTHROUGH=<n>` shows step n, counted from 1, and a
preview that should see the walkthrough open on a first launch has to run without
`PS_OVERLAY_VISIBLE`, and with no `walkthrough-seen` file in the support folder (the real one under
`~/Library/Application Support/PrismShade` counts; delete it to see the walkthrough again). An `interface.ini` in that folder can also
set `overlay_width=330` to see the simple view's icon-only rail, `shell_tone=0|1|2`,
`accent_enabled=1` with `accent_color=r,g,b,1`, and `window_opacity`. The Log page shows the
session log and the global log, and the preview writes its own into a throwaway folder.

With `PS_PROFILE=asan` the host and the inserted library are built with Address and
Undefined Behavior Sanitizers, so a preview run is also a sanitizer check of the overlay
code: a report stops the host before the PNG is written.

## Verification controls

A valid run needs positive evidence. A run by `tools/psdev run` or `build/dev-run.sh` writes the
per-channel files named below because it sets `PS_DIAG_CHANNEL_FILES=1`; any other run has the
same lines under their channel tag (`scene`, `rce`, `depth`, ...) in its session log (see
"Session log and global log"):

1. `/tmp/prismshade_scene.txt` contains the load banner and
   `nextDrawable hook installed pid=<pid>`, both naming the launched player's PID.
   Advancing `GRADE` entries require joining a game.
2. `/tmp/prismshade_rce.txt` contains matching render-target signatures.
3. `/tmp/prismshade_depth.txt` contains the depth control when required by the feature.
4. `/tmp/rbx_launch.log` contains no Metal validation failure.
5. The feature-specific diagnostic contains both its active state and expected pass counts.
6. `/tmp/prismshade_run.txt` records the exact build banner, artifact path, profile, loader,
   and SHA-256. The same version/revision/profile tuple is visible in the overlay footer.

The 2026-08-20 post-revamp control run passed the strict build and all three tests, held the
injected player alive through the stability window, captured live fmt=80/90/92/115 render
targets, advanced grading beyond `GRADE #1200`, and reported zero Metal validation errors.

Diagnostics are written through one serial background sink, preserving call order without
opening files on the render thread. Call `ps_diag_flush` only from tests or controlled
shutdown code that requires durable output.

### Session log and global log

PrismShade keeps two logs and nothing else on a person's Mac (ADR 0059). `/tmp` is wiped by a
restart and nothing in it reaches the disk before a kernel panic, so the runtime keeps the
session log, the journal of each Roblox session, in
`~/Library/Logs/PrismShade/Sessions/<UTC time>-RobloxPlayer-<pid>.log`. The newest 30 are
kept; Roblox's crash handler gets none. Every diagnostic channel goes into it, and the
per-channel `/tmp/prismshade_<channel>.txt` files are written only when a run sets
`PS_DIAG_CHANNEL_FILES=1` (as `tools/psdev run` does) or the process has no session log.

The global log, `~/Library/Logs/PrismShade/global.log`, is one file across sessions. Each line
is `<UTC time>Z <source> <text>` with the source `launcher`, `runtime`, `roblox` or `snapshot`.
The runtime adds `SESSION begin` (which names the session log's file), `SESSION end clean`,
and every line that names a failure (`FAULT`, `GUARD`, `QUARANTINE`, `BYPASS`, `GPU`,
`MEMORY`, `THERMAL`, `PERFORMANCE`), at most 96 KiB of failure lines per process; the launcher
adds Play, the launch, the pid, how Roblox ended and Roblox's own output (1 MiB and 4 KiB a
line at most per launch). It rotates at 2 MiB to `global.log.1`. A tester's first question is
answered here: which session to open, and whether it ended.

Neither log holds the account name, the account's full name, the host or computer names, the
home folder (`~`), another user's folder (`/Users/user`), an external volume's name,
e-mail addresses (`EMAIL`), network addresses (`IP`, `MAC`), the Roblox account's name, display
name and id (also as Roblox writes them inside URLs and nested JSON), hardware serial numbers
or identifiers, or login tickets, tokens and cookies (`REDACTED`). The
rules are `launcher/src-tauri/src/log_scrub.rs` and `engine/diagnostics/PSLogScrub.h`; both
run `tests/fixtures/log-scrub-cases.txt`, so change a rule in both and add a case. The
launcher alone also remembers the account's name and id once a field or `Players.<name>.`
tells it, and hides them wherever they appear after. The scrubber knows these shapes and
nothing else: a name a person types into a preset or a Roblox setting is not found, and a
device named after a first name of fewer than 4 letters is not either. To check a change
against real files, run `cargo test` with a temporary ignored test that scrubs the Roblox
logs in `~/Library/Logs/Roblox` and looks for this account's name and id in what comes out;
that is how the Roblox forms were found. Roblox's stdout and stderr, which carry the home folder, go to a private
file in `$TMPDIR` (`prismshade-roblox-output-<pid>-<time>`, mode 0600, removed when the launch
ends) and a launcher thread adds them to the global log scrubbed.

Files written before ADR 0059 (`launcher.log` and journals in Sessions from older runtimes)
stay where they are and are scrubbed whenever the launcher reads them; delete them by hand.

Each line of a session log is `+<seconds since the session began>
<tag> <text>`, where the tag is the channel the line belongs to (`scene`, `fx`,
`depth`, `ui`, `fps`) or `heartbeat`, `memory`, `thermal`, `session`:

- `SESSION begin` names the process, the app version, macOS and its build, the model, CPU,
  core count, memory, whether the process runs translated, and how long the Mac has been up.
- `HEARTBEAT` every 5 seconds: the process footprint and its peak, memory the system could
  give back (free, inactive and speculative), compressed memory, swap in use, the system's
  memory pressure level and thermal state, then `presents`, `grades` (scene passes PrismShade
  recognised; zero while the game shows a menu or when the scene was never recognised),
  `gpu_allocated` and `gpu_budget` (the GPU's current allocation and recommended working
  set) from the hooks, and `fx_*` counts
  from the effects runtime (`fx=busy` when the render thread held the runtime's lock). The
  last heartbeat before a freeze says whether memory, swap, the GPU allocation or a compile
  was growing.
- `MEMORY pressure=` and `THERMAL state=` lines when either changes between heartbeats.
- Lines that name a failure (`FAULT`, `GUARD`, `QUARANTINE`, `BYPASS`, `GPU`, anything with
  `failed`, `error`, `unavailable`, `refused`) and every heartbeat are pushed to the disk
  with `F_FULLFSYNC`, at most once every 2 seconds; other lines are synced about once a
  second. A panic therefore loses at most the last second of ordinary lines.
- `SESSION end clean` is written when Roblox quits normally. A journal without it means
  Roblox crashed, was force-quit, or the Mac restarted: the last heartbeat's time and the
  `last reboot` history tell which.
- A file stops taking ordinary lines at 4 MiB (one `JOURNAL size cap` line says so, failure
  lines still follow) and stops at 8 MiB.

`PS_LOG_DIRECTORY` moves the Sessions folder (the global log goes in its parent folder),
`PS_SESSION_LOG=0` turns the session log off, `PS_DIAG_CHANNEL_FILES=1` writes the plain
per-channel `/tmp` files as well, and
`PS_SESSION_HEARTBEAT_SECONDS`, `PS_SESSION_LOG_SOFT_CAP_BYTES` and
`PS_SESSION_LOG_HARD_CAP_BYTES` exist for the tests (`tests/unit/PSDiagnosticsTests.mm`, which
runs each case in a child process). Host checks that load the runtime write a journal too,
into the home they run with: the overlay preview uses a throwaway one, so its journal never
reaches the real folder. Point `PS_LOG_DIRECTORY` at a scratch folder for any host that does not.

## ReShade FX

Configuration follows ReShade and lives in
`~/Library/Application Support/PrismShade/reshade/`. Effects and their textures go in
`~/Library/Application Support/PrismShade/Shaders/`, loose or as whole packs in their own
folders; every folder inside is searched (ADR 0006). The launcher's Settings opens it.
A pack imported from a link that loses its folder or any `.fx` file is pulled again from
that link when the launcher starts and at Play (ADR 0063); the global log's `Shaders`
section names each pack it pulled or could not. Remove a pack in Settings, not in Finder,
or it comes back.

- `ReShade.ini`: `[GENERAL]` `EffectSearchPaths`, `TextureSearchPaths`, `PresetPath`,
  `PreprocessorDefinitions`, `TechniqueSorting`, `SkipLoadingDisabledEffects`,
  `PerformanceMode`. Windows paths (`.\reshade-shaders\Shaders\**`) are accepted, as are
  `~/...` for the home folder and a path pasted with quotes; the game and the clip renderer
  resolve them through the same function (`ps_fx_resolve_ini_path`). A
  default file is written on first start, searching the Shaders folder for effects and
  textures with `Shaders/reshade-shaders`, where the official pack goes, listed first. An
  `#include` is looked up beside the including file, then in each searched folder in order,
  so a pack that ships a modified `ReShade.fxh` in its own folder only changes its own
  effects while the official pack comes first. The launcher moves a file still on the old
  default,
  `.\reshade-shaders\Shaders\**`, to the Shaders folder before Play and keeps the old
  folder listed after it while it holds any file.
- `[PRISMSHADE]` `FrameGeneration=1`, or the "Frame generation" switch (simple view) or
  section (Advanced view's Settings): shows a generated frame before each of Roblox's (ADR
  0062). Needs macOS 26 and a launch with it saved; `PS_FRAME_GENERATION=1` or `0` overrides it
  for one launch without saving. The menu's status line and the `FRAMEGEN` lines in
  `/tmp/prismshade_scene.txt` say whether it is generating and why not.
- `[PRISMSHADE]` `SteadyEffects=1`, or the "Steady effects" switch (simple view) or section
  (Advanced view's Settings): smooths the grain of ambient occlusion, reflection and
  illumination effects (ADR 0064). Smoothing over time needs a launch with it saved;
  `PS_STEADY_EFFECTS=1` or `0` overrides it for one launch without saving, and also turns it on
  in `prismshade_fx_reference_render`. The menu's status line says what it smooths and how.
- `PerformanceMode=1`, or Home's "Performance Mode" checkbox: as in ReShade, effects compile
  with their preset values as constants and the variable editor is hidden. Switching, and
  loading a preset that changes an effect's values, recompiles the effects concerned. Every
  corpus effect passes the Metal compiler this way; the frame-time effect is unmeasured.
- Settings, General, edits `EffectSearchPaths`, `TextureSearchPaths` and
  `SkipLoadingDisabledEffects` ("Load only enabled effects") as ReShade's settings do.
  A finished edit writes ReShade.ini and reloads the effects. They are read-only until the
  runtime has read ReShade.ini, and while `PS_FX_EFFECT_PATHS` or `PS_FX_PRESET`
  overrides it.
- The launcher's Settings, Effects, "Get qUINT" downloads qUINT from its author's GitHub repo at
  the commit pinned in `launcher/src-tauri/src/effect_catalog.rs` (ADR 0052) and installs it to
  `Shaders/qUINT/` only if every file's SHA-256 matches. The card reads "Repair" when a copy of
  a qUINT file in the Shaders folder differs from that release; Repair keeps the differing
  copies in `~/Library/Application Support/PrismShade/Backups/Shaders/qUINT before repair <time>/`.
  Home and Presets offer the same button when the preset needs a qUINT effect that is missing.
  To move the pin (ADR 0054), run
  `PRISMSHADE_PACK=quint PRISMSHADE_COMMIT=<40-hex commit> cargo test prints_the_pin -- --ignored --nocapture`
  in `launcher/src-tauri`, which prints the link and every file hash to paste into the catalog
  and installs nothing. Read the upstream diff and licence first, then
  `cargo test effect_catalog -- --ignored` installs the new pin from GitHub as a check (both
  need the internet).
- `ReShadePreset.ini` or the file `PresetPath` names: a ReShade preset.
- `ReShade.ini` `[PRISMSHADE]` `ApplyEffectsAfterUI=1`: effects run on the presented image,
  Roblox's UI included, as ReShade does, instead of beneath the UI. Home's "Effects over
  UI" checkbox sets it; its tooltip lists how the image changes. Verified in game on one 4x MSAA scene (ADR 0003, `docs/PLAYBOOK.md`).
- `ReShade.ini` `[PRISMSHADE]` `LastFrameSize` and `LastFrameFormat`: written by the runtime
  with the game frame's size. The next launch compiles every effect, and builds the
  enabled ones, for that size as soon as Roblox presents its first frame, while the game
  loads, with every compiler thread until the game renders. A "Compiling effects"
  banner with a progress bar shows at the top of the screen while effects load, whether
  or not the overlay is open. A new frame size compiles once it has held for 300 ms, so
  a window resize does not compile every step.
- `fx-startup-guard.txt`: effects that had not yet rendered cleanly. It exists only while
  such effects run and is deleted on a normal exit. If it is present at launch, those
  effects start turned off and stay off through preset loads and recompiles, a technique
  that turns itself on with `enabled = true` included, until the menu or a toggle key
  turns one of their techniques on.

Environment: `PS_FX=0` turns the runtime off, `PS_FX_EFFECT_PATHS` and `PS_FX_PRESET`
override the search path and preset, and `PS_FX_STAGE=after-ui|before-ui` overrides
`ApplyEffectsAfterUI` for the launch. `PS_FX_PRECISE_MATH=0|1` forces the function math mode (0 fast,
1 precise) for comparing the two on one GPU; unset, the device decides (ADR 0027).
`PS_FX_RENDERER_ID=<decimal or 0x hex>` sets what `__RENDERER__` reports (default `0xb000`, Direct3D 11
at feature level 11_0; `0x21300` is Vulkan 1.3; ADR 0053) for comparing an effect's branches.
`PS_DEPTH_RESOLVE_FILTER=sample0` makes the hook resolve the game's multisampled depth with the
first-sample filter instead of Max, so a host that reads only sample 0 (the Windows product's
stated behavior) can be compared with PrismShade on the same scene. `PS_DEPTH_RESOLVE_FILTER=file`
starts on Max and follows `/tmp/prismshade_depth_filter` (`echo sample0 >` it, or `echo max >`), checked
a few times a second, so one session can dump the same view under both resolves. Each change is
logged in `/tmp/prismshade_depth.txt`. Edges come out wrong for reversed-Z under sample0, so it is a
comparison aid only.
The runtime logs to
`/tmp/prismshade_fx.txt`
(`START`, `DISCOVER`, `PRECOMPILE`, `COMPILE`, `SOURCES`, `BUILD`, `FRAME`, `RENDER`, `BYPASS`,
`FAULT`, `QUARANTINE`, `PRESET`, `TECHNIQUE`, `RENDERING`, `STAGE`, `PERFORMANCE MODE`,
`GPU TIMES`). `SOURCES` names the uniform sources an effect asks for that only a ReShade
add-on or Windows provides, such as `mat_ViewProj`; they read zero.
Every process that runs effects appends to it, the host checks included; each session opens
with `START pid=<pid> process=<name> time=<local time>`. `RENDERING`
lists the techniques that reached the frame each time that set changes, and `TECHNIQUE`
names the cause of every toggle.

`PS_FX_CONTROL=1` lets a verification script drive the runtime without the overlay: write
one line to `/tmp/prismshade_fx_request` (`preset <path>`, `reload`, `effects on`,
`effects off`, `stage after-ui`, `stage before-ui`, `performance on`, `performance off`,
`steady on` or `steady off`)
and the runtime applies it within 30
frames, deletes the file, and logs `CONTROL applied <request>` or `CONTROL ignored <request>`.
Pair it with `PS_FRAME_CAPTURE=1` to capture what each preset or stage put on screen.

Game looks (ADR 0065) use a narrower request that needs no environment: the launcher writes
`preset <absolute path>` to `look-request` beside `ReShade.ini`, and the runtime loads that
preset within 30 frames, deletes the file and logs `LOOK applied <file>`, `LOOK failed <file>`
or `LOOK ignored <file>`. Nothing but an `.ini` or `.txt` preset load is taken from it. The
launcher keeps the choices in `~/Library/Application Support/PrismShade/Game looks.json`.

`PS_FX_INPUT_DUMP=1` is a verification aid that saves what the effects read. While it is on,
creating `/tmp/prismshade_fx_dump_request` (its text may name the dump: letters, digits, dash and
underscore) makes the next present that runs effects write `<name>.color.rgba8` (the drawable
before the effects, as RGBA8), `<name>.depth.f32` (the depth the effects were given, float32
reversed-Z as the game wrote it, absent when none reached them) and `<name>.json` into
`/tmp/prismshade_fxinput`, and log `DUMP <name> written` in `/tmp/prismshade_fxinput.txt`. It needs
effects after the UI, the stage a session reaches with `ApplyEffectsAfterUI=1`. Creating
`/tmp/prismshade_capture_request` in the same moment saves the processed frame of that same
present, which makes live output comparable with a headless render.

Host checks:

```bash
# Front end and Metal compiler over a corpus. No GPU work is submitted. An effect whose
# Metal source reads or writes a texel without the compiler's bounds-checked helpers
# fails as "unguarded".
out/strict/tests/prismshade_fx_check --library <repos> --manifest <manifest.json> --compile-only
# The same in ReShade's Performance Mode, every initialized uniform a constant.
out/strict/tests/prismshade_fx_check --library <repos> --manifest <manifest.json> --compile-only --performance-mode
# The library as the launcher installs it, searched and deduplicated as the runtime
# searches it: the official reshade-shaders pack first, then every other folder.
out/strict/tests/prismshade_fx_check --library ~/Library/Application\ Support/PrismShade/Shaders --installed --compile-only

# Runtime scenarios on synthetic frames. This renders effects on the GPU. Among them,
# depth holding 1, 12, 150 and 400 studs and sky must reach effects as Roblox wrote it by
# default, and with Real distances come back through ReShade.fxh's linearization to
# within half a percent, with the configuration's definitions, a preset's own far plane
# and multiplier, a logarithmic curve, and after the UI; the choice is saved in and read
# from the preset. The load limit of ADR 0019, lowered for the run, must pause effects
# after a whole window of frames, say why, and lift at the next setting change.
out/strict/tests/prismshade_fx_runtime_check --effects <dir> --technique Name@File.fx

# Small effects of its own through the compiler, the Metal build and the technique
# encoder, compared pixel by pixel with ReShade's semantics: texcoords from the top
# left, the back buffer copy between passes, blend, write-mask and stencil states, render
# targets that persist unless cleared, address modes and filters, tex2Dfetch reading
# zero outside a texture, sRGB reads and writes (on effect textures and on an 8-bit back
# buffer), mipmap generation, MipLODBias, texture sources named with a forward slash or a
# Windows backslash, out parameters a function leaves unwritten, raw depth, compute passes, and
# the uniform layout in both modes. Every scenario has a control that must
# change the result. Needs no corpus; renders on the GPU in about a second.
out/strict/tests/prismshade_fx_semantics_check

# The same under Metal API and GPU shader validation. GPU validation keeps its reports in
# each command buffer's logs, where nothing reads them, unless
# MTL_SHADER_VALIDATION_REPORT_TO_STDERR is set; with it every out-of-bounds access prints
# "Invalid Metal usage:". Frames run several times slower.
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 \
   out/strict/tests/prismshade_fx_runtime_check --effects <dir> --technique Name@File.fx --max-frame-ms 1000

# The same under Thread Sanitizer, after PS_PROFILE=tsan ./tools/psdev test. Frames run
# several times slower, so the frame cap is raised.
out/tsan/tests/prismshade_fx_runtime_check --effects <dir> --technique Name@File.fx --max-frame-ms 1000

# The corpus and runtime checks under Address and Undefined Behavior Sanitizers, after
# PS_PROFILE=asan ./tools/psdev test. The translator parses third-party effects inside
# Roblox, so a memory error here would be one there.
ASAN_OPTIONS=detect_leaks=0 out/asan/tests/prismshade_fx_check --library <repos> --manifest <manifest.json> --compile-only
ASAN_OPTIONS=detect_leaks=0 out/asan/tests/prismshade_fx_runtime_check --effects <dir> --technique Name@File.fx --max-frame-ms 1000

# Randomly corrupted effects, presets and textures through the compiler, the uniform
# store and the texture loader. --inputs is a folder or a list of paths; presets are
# applied to the uniforms of the effects --effects names. The input that stops a run is
# left in the work folder as current.<extension>, with its source in current.txt.
ASAN_OPTIONS=detect_leaks=0 out/asan/tests/prismshade_fx_fuzz --kind effects --inputs <effects> --include <reshade-shaders/Shaders> --seed 1 --iterations 2000
ASAN_OPTIONS=detect_leaks=0 out/asan/tests/prismshade_fx_fuzz --kind presets --inputs <presets> --effects <effects> --seed 1 --iterations 20000
ASAN_OPTIONS=detect_leaks=0 out/asan/tests/prismshade_fx_fuzz --kind textures --inputs <textures> --seed 1 --iterations 20000

# Randomly corrupted fonts through the overlay's font check, and every font it accepts
# through stb_truetype (each character, a window of glyphs) and an ImGui atlas. Each
# input is first read unchanged and the fonts the check refuses are listed with the
# reason. The input that stops a run is left in the work folder as current.<extension>.
find /System/Library/Fonts /Library/Fonts \( -iname '*.ttf' -o -iname '*.otf' -o -iname '*.ttc' \) > out/fonts.txt
ASAN_OPTIONS=detect_leaks=0 out/asan/tests/prismshade_font_fuzz --inputs out/fonts.txt --seed 1 --iterations 2000
```

A Thread Sanitizer report prints `WARNING: ThreadSanitizer` and makes the process exit
with status 66. Under `asan`, a memory error prints `ERROR: AddressSanitizer` and undefined
behavior prints `runtime error:`; either stops the process with status 134.

`prismshade_fx_runtime_check --gpu-fault` hangs the GPU on purpose. Faults from effects have
taken a whole Mac down, so run it alone, once, and only with the devs' agreement. Keep random
toggling to a small set of known effects, not the whole library.

## Clip renderer

`prismshade-render` renders a frame captured in the game, or a recording, with the game's
ReShade FX runtime, outside Roblox. It is built with the rest of the project into
`out/<profile>/artifacts/`.

```bash
# One frame through a preset, with effects where Effects over UI runs them. --depth is
# Roblox's depth for that frame: 32-bit floats, reversed Z, rows from the top, the size of
# the color image. Without it effects get no depth.
out/strict/artifacts/prismshade-render frame --color <frame.png> --preset <preset.ini> \
   --out <out.png> [--depth <depth.f32>] [--near 0.1] [--far 3000] [--seed 0] \
   [--timeout 120] [--max-frame-ms 250]
```

It keeps its own `ReShade.ini`, a copy of the preset (`Work.ini`) and its startup guard in
`~/Library/Application Support/PrismShade/Render`, logs to `/tmp/prismshade_render.txt`, and
reads the game's `ReShade.ini` only for the search paths and depth definitions. It writes a
frame only once every effect the preset turns on has built and drawn in it, and lists each
effect's state. `PS_FX_EFFECT_PATHS=<dir>/**` limits it to test effects. Controls: a
pass-through effect must return the input unchanged, an inverting effect must return 255
minus it, and DisplayDepth must show the depth, with everything far when `--depth` is left
out. A frame the GPU discards, or that runs past `--max-frame-ms`, exits 1 with
`no usable frame` and writes nothing.

```bash
# One recorded frame as a JPEG at most --height rows high, as it was recorded, for the
# launcher's Clips page. Without --frame, the frame a third of the way through.
out/strict/artifacts/prismshade-render poster --clip <recording.prismclip> \
   --out <poster.jpg> [--frame <index>] [--height 360]
```

`poster` prints `poster <path> from frame <index>` and exits 0 once the picture is in place,
1 with the reason on stderr, or 2 for arguments it does not take. It writes a hidden
`.<name>.partial` beside the output and renames it into place.

```bash
# The launcher's clip preview. One JSON request per line on stdin, one answer per line on
# stdout, until stdin closes:
#   {"id": 1, "open": "<recording.prismclip>"}  ->  frames, width, height, times (ms)
#   {"id": 2, "look": "<preset.ini>"}           ->  look, the preset's file name; null for none
#   {"id": 3, "frame": 120, "height": 360}      ->  frame and jpeg (base64), as recorded
#   {"id": 4, "frame": 120, "height": 360, "effects": true, "before": true}
#      ->  jpeg through the look, before as recorded, look ("preparing" or "ready"),
#          failed (effect files), notice
#   {"id": 5, "settings": true}                 ->  effects: the look's techniques, settings
#   {"id": 6, "technique": 3, "enabled": false}
#   {"id": 7, "setting": {"effect": 2, "variable": 0, "value": [0.25]}}, or "reset": true
#   {"id": 8, "save": "<folder>/<name>.ini"}    ->  the look, with its changes, as a preset
out/strict/artifacts/prismshade-render serve
```

Frames are scaled down to at most `height` rows (360 by default). Without `effects` they
are as recorded; with them they go through the look as an export renders them, and
`before` adds the same frame as recorded. Frames asked for in order keep the effects'
history; a jump, a new look, or a frame that did not draw the whole look starts it again.
`look` stays `preparing` while effects compile or wait for the startup guard, and the frame
comes back without them; `ready` means the frame drew every effect that built, or `notice`
says why not.

`settings` lists the look's techniques as the overlay's simple view does (ADR 0013): the
ones on when the look was set and any turned on since, in render order, each with its
label, effect file, whether it is on, and `status` (`ready`, `loading` or `failed`, with
`problem`). The first technique of each effect carries that effect's settings: label,
tooltip, category, units, type, the control the simple view would draw (`slider`,
`number`, `list`, `checkbox`, `switch-list` or `color`), value, default, range, step and
list items; hidden settings, sources such as `timer`, matrices and arrays are left out.
`technique` turns one on or off; `setting` sets a value, unclamped as the overlay's typed
values are, `reset` puts one back, and `reset` without `variable` the whole effect. The next
frame shows the change. `catalog` lists every installed effect by file, with `status`
`ready`, `loading`, `failed` or `skipped` (not loaded: the preview loads only the look's
effects) and the techniques of the loaded ones; `add` with an effect's index turns on its
first technique that is off, loading the effect first when skipped, and the technique joins
`settings` once it has loaded, which needs a frame to have been rendered so the runtime
knows the frame size. The other techniques of a loaded effect are turned on by id with
`technique`, as ReShade's list adds one technique at a time. The launcher's editor offers
"New look, effects added one by one" in its Look menu, which writes an empty `look.ini`
into the clip and sets it (after a confirmation when the clip already keeps a look), and
an "Add an effect" picker in the Adjust panel: one row per technique of a loaded effect
not yet in the look, one row per effect not loaded, over `catalog`, `technique` and `add`. `save` writes the look, with its changes, as a preset at the path
given, whose folder must exist, through a hidden `.<name>.partial` beside it; the preview
keeps working on its own copy.

The preview works on copies of presets in
`~/Library/Application Support/PrismShade/Render/Preview` and logs to
`/tmp/prismshade_preview.txt`, so an export can run beside it. A request that fails is
answered `{"id": ..., "error": "..."}` and the server carries on; stdout carries nothing
else. It ends when stdin closes, or at once on SIGTERM or SIGINT, both as a normal stop:
the startup guard in its folder is removed, so the effects it was still starting are not
turned off the next time. The launcher ends it with SIGTERM when the editor closes or
another clip opens, and kills it only if it has not ended two seconds later. A renderer
killed outright, or one that crashes, leaves the guard behind, and the next preview
starts with those effects off and says so in its `notice`.

```bash
# A recording through a preset into a video; without --preset, as it was recorded.
# --first and --last are recorded frame numbers, both included. --fps defaults to the
# recording's frame-rate cap, --height only scales down, --bitrate is in megabits a
# second, and --warmup is the seconds rendered before --first and not written.
out/strict/artifacts/prismshade-render export --clip <recording.prismclip> \
   --out <video.mp4|.m4v|.mov> [--preset <preset.ini>] [--first 0] [--last <frame>] \
   [--fps <rate>] [--codec h264|hevc] [--height <rows>] [--bitrate <megabits>] \
   [--warmup 1] [--no-sound] [--digest] [--timeout 120] [--max-frame-ms 250]
```

An export renders every recorded frame from the warm-up on, in order, with the recorded
depth, clip planes and clock, at a constant frame rate, and places the game's sound by its
anchors (ADR 0018). stdout has an `export` line with the frames, rate, size and range, a
`sound:` line, each effect's state, any warnings, `progress <written> <frames>` about four
times a second and once at the end, `digest <hash>` with `--digest` (the frames as they
went to the encoder), and `exported <path> in <seconds> s`. It exits 0 when the file is in
place, 1 with the reason on stderr, 2 for arguments it does not take or an output that is
not .mp4, .m4v or .mov, and 130 after SIGINT or SIGTERM. Until it finishes it writes to a
hidden `.<name>.partial` beside the output, removed on failure or cancel. Renaming it into
place publishes the export: a signal before then, while the encoder finishes too, cancels
it and exits 130, and one after it is too late. The log,
`/tmp/prismshade_render.txt`, has a `RESET HISTORY` line when effects are ready and their
history is cleared.

```bash
# One recorded frame as raw files: <prefix>.color.rgba8 (the frame effects read, RGBA rows
# from the top), <prefix>.depth.f32 (its depth unpacked, Roblox's reversed-Z floats; left
# out when the frame has none), with --preset <prefix>.effects.rgba8 (the frame through the
# preset as an export draws it, after --warmup earlier frames in order), and <prefix>.json.
out/strict/artifacts/prismshade-render probe --clip <recording.prismclip> \
   --frame <index> --out <prefix> [--preset <preset.ini>] [--warmup <frames>] \
   [--timeout 120] [--max-frame-ms 250]
```

`probe` exits 0 once the files are in place, 1 with the reason on stderr (a frame the clip
does not hold, a preset whose effects never drew), or 2 for arguments it does not take. The
files have the layout `PS_FX_INPUT_DUMP` writes, so a recorded frame compares directly with
the game's own input to effects. `tools/recording-check/compare.py` compares them:

```bash
# Differences in levels of 255 between two images, two depth files, or the change effects
# made on each side (which separates a different input from a different effect).
tools/recording-check/compare.py image <a> <b> <width>x<height>
tools/recording-check/compare.py depth <a.f32> <b.f32> <width>x<height> --near 0.1
tools/recording-check/compare.py delta <a_in> <a_out> <b_in> <b_out> <width>x<height>
```

See `tools/recording-check/README.md` for the method on a recording from the game.

Host check:

```bash
# A synthetic recording with sound, on a sound clock 100 ppm slow, exported as recorded
# and through test effects that keep history, show depth and show the clock; at 60 frames
# a second, scaled down and as HEVC; without sound; interrupted; cancelled, also through
# the writer while it finishes; and refused.
# Also posters and the preview server's answers, as recorded and through looks: the
# first ready frame drawn from no history, a jump starting it again, the same frame again
# keeping it; a look's settings listed as the simple view lists them, changed, reset and
# saved as a preset. Probes of a frame, of a white frame through an inverting preset and of
# a frame without depth, with no channel of the decoded color leaning darker. PS_KEEP_EXPORTS=1 keeps the exports. Takes a few seconds.
out/strict/tests/prismshade_export_check
```

## Experimental neural lighting

`Neural lighting` is an optional, default-off Metal effect for controlled developer testing. The
embedded model was trained on one fixed procedural scene; it is not a general Roblox relighter.
The [model card](../engine/neural/README.md) records provenance, hashes, feature normalization and
limits. No model download or launcher setup is required.

In the overlay, press F8, switch to Advanced view, then open Legacy > Neural lighting. Join a place
with a measured camera and usable depth; Home and sky stay unchanged. Start with Strength at its
default `0.35`, Strict trained range on, and Debug view set to Correction or Before / neural split.
The split keeps other effects active: left is neural off, right is neural on. Accepted pixels is
coverage, not confidence; all black can also mean no camera, unusable depth or an unavailable model.

A scripted launch can enable and inspect it without the overlay:

```bash
PS_CONFIG=__probe_none__ PS_NEURAL_ENABLED=1 PS_NEURAL_DEBUG=2 ./tools/psdev run
# Manual quality instead of the default adaptive policy:
PS_CONFIG=__probe_none__ PS_NEURAL_ENABLED=1 PS_NEURAL_ADAPTIVE=0 \
   PS_NEURAL_SCALE=0.5 PS_NEURAL_FREQUENCY=1 PS_NEURAL_DEBUG=3 ./tools/psdev run
# Disabled negative control, in a fresh process:
PS_CONFIG=__probe_none__ PS_NEURAL_ENABLED=0 ./tools/psdev run
```

`PS_NEURAL_DEBUG` selects `0` off, `1` signed correction, `2` before/neural split and `3` accepted
pixels. `PS_NEURAL_STRENGTH`, `PS_NEURAL_TEMPORAL` and `PS_NEURAL_STRICT_RANGE` expose the main
controls. Adaptive quality is on by default and chooses both resolution and stationary cadence from
completed grade command-buffer GPU time, so `PS_NEURAL_SCALE` and `PS_NEURAL_FREQUENCY` apply only when
`neuralAdaptive=0`. `PS_CONFIG=__probe_none__` prevents a startup config from replacing the probes.

`tools/psdev run` writes the `scene` channel to `/tmp/prismshade_scene.txt`; otherwise read the same
lines under the `scene` tag in the session log. The enabled positive control must contain:

```text
NEURAL model loaded sha256=3cdb2030d6c9b7f09484a8e01f79dac43e2130f743cd0ec66068c006093f407b hidden=64 weights=5443
NEURAL target <width>x<height>
NEURAL frame=... target=... frequency=... valid=... rejected=... sky=... rejectPos=... rejectAlbedo=... rejectMaterial=... rejectVector=... camera=x,y,z near=... far=... gpu=... gradeGpu=... model=3cdb...
```

The rejection counters overlap and name any pixel whose position, estimated albedo, assumed
material or reconstructed unit vectors fall outside the trained limits. A supported synthetic or
live frame must report `valid > 0`. Strict mode may correctly report zero valid pixels outside the
trained ranges, as the initial live smoke did; `rejectPos` then explains whether the world is
simply outside the fixed training scene. The disabled fresh-process control must emit no
`NEURAL model loaded` or `NEURAL target` line. Missing camera/depth must leave the composite
unchanged; an all-black coverage view alone does not prove that path, so correlate it with the
absence of `NEURAL frame` lines and the camera/depth diagnostics.

Live validation remains a separate gate:

1. Join a known place and confirm `GRADE`, depth and measured-camera controls advance.
2. Compare neural off with Correction and the split view while moving the camera; inspect sky,
   silhouettes, UI boundaries and transparent surfaces.
3. Confirm `valid`, `rejected` and `sky` counts change with the view and that GPU time is finite.
4. Watch present-to-present cadence and thermal/memory journals under sustained use; host inference
   timing is not a frame-time claim.
5. Run with Metal validation enabled and attribute any report before calling the effect clean.
6. Keep the effect off for normal use until the visual and performance evidence supports it.

The checkpoint takes absolute `world/6` and a fixed training-scene light. Roughness/metallic are
assumptions, AO visibility is only an approximation when Occlusion is active, and strict numeric
range checks cannot identify semantically unsupported scenes. Metric positions depend on
`depthFar`; Roblox's far plane is unmeasured, so a consistent scale error can pass the gate.

Live smoke test, 2026-11-26, M2 Pro, strict build, ReShade off: the exact checkpoint loaded, the
target and three inference frames were produced, neural compute measured about 1.0 to 1.5 ms, and
Metal validation reported nothing. The observed Baseplate/loading views had camera positions far
outside the trained world bounds, so strict mode reported `valid=0` with every pixel in
`rejectPos`. No accepted-pixel visual result was obtained. This confirms the native path and the
range gate, not Roblox visual quality; a controlled place aligned with the trained world remains
required before judging the look.

## Ray traced reflections capture

Game settings > Display > Ray traced reflections (experimental) in the launcher sets
`PS_GEOMETRY_CAPTURE=1` for the Roblox the next Play starts, and the launch log says so. The
runtime then writes `/tmp/prismshade_geometry.txt` and the session journal's `geometry`
lines: the hook install lines, snapshots at frames 120, 600, 2400 and 7200, and a `FRAMES`
line every 300 frames. Copy the file out before another run, since a run replaces it. With
the switch off nothing is hooked. `PS_PROFILE=strict ./tools/psdev test` runs
`prismshade_geometry_capture`, which records a synthetic scene on the machine's GPU.

With the switch on and a mode other than Off chosen under Reflections > Ray tracing in the
overlay, the same file also carries `RAYSCENE` lines every 300 presents (what the collector
found: instances, meshes, parts placed, refusals) and `RAYTRACE` lines: the first six traces and
every 300th with the validation counts (`agree`, `nearer`, `farther`, `none`), rays traced, GPU
time, the pixel budget and the structure cache, `RAYTRACE gate open` and `closed` when the traced
world starts or stops agreeing with the game's depth, and `RAYTRACE part set aside` or `shown
again` for single parts. `RAYTRACE turned off` means the circuit breaker fired.
`RAYTRACE measured vertical fov` and `RAYTRACE measured near plane` report the camera the collector
recovered from the game's own view-projection matrix, each beside the setting it replaces or is
compared with (the field of view effects were given, the `depthNear` setting). They appear when
the first valid camera arrives and again when the value moves by more than half a degree or 1%.

Headless probes, none of which needs the overlay: `PS_RT_MODE` (0 off, 1 hybrid, 2 full),
`PS_RT_DEBUG` (1 who answered, 2 ray color, 3 ray distance), `PS_RT_RESOLUTION`, and
`PS_PARAM_SET="name=value,name=value"`, which sets any parameter by its stable name at launch.
`PS_SSR_ENABLED=1` brings the reflections up. A scripted run starts Roblox with
`build/launch.sh` and the probes, then hands it the join link the launcher uses with
`open -g -a /Applications/Roblox.app "roblox://experiences/start?placeId=95206881"`, which is
the Baseplate place; `-g` keeps the app from taking focus. Keys and mouse events can be posted
to the game's process without moving the pointer. `prismshade_ray_reflections` runs the kernels
on a synthetic floor and pillar on the machine's GPU.

## Following the game camera

On Roblox the runtime installs the hooks that read the game's camera when it starts, the same
hooks as the ray traced reflections switch (ADR 0068). `PS_GEOMETRY_CAPTURE=0` in the launch
environment keeps them off, for a diagnosis. qUINT SSR's `SSR_FIELD_OF_VIEW` and Barbatos's
`VERTICAL_FOV` then take the camera's measured vertical field of view, and the effects declaring
them read real distances, unless the preset has `PrismShadeMeasuredFov=0`, which the overlay's
Settings, Depth, Follow the game camera checkbox writes when it is turned off (ADR 0055, ADR
0068). With no camera measured, such as in a menu, those effects keep the preset's number and
depth as on Windows. Settings shows the angle being applied, or says no camera was measured.
`/tmp/prismshade_geometry.txt` gets a `FOV effects follow the measured vertical fov` line when
the angle first arrives and whenever it moves by half a degree, `FOV no camera measured` when it
is missing, and `FOV the preset follows the camera but the game was not started with the camera
measured` once when the hooks are off. Performance Mode applies nothing.

Settings, Depth also shows the camera it measured (vertical field of view, near plane, aspect)
whether or not a preset follows it, and says so when none was measured. The page asks the
bridge for the camera every frame it is drawn, so the reading costs nothing while the page
is closed. Show depth view turns on ReShade's `DisplayDepth.fx` and moves it to the end of the
render order, so it draws what the other effects read over the finished frame: depth, near dark
and far bright, and the normals rebuilt from it (its Present type setting picks which). With Real
distances on the depth is distance in studs over the far plane of 1000, so ground near the camera
is close to black. It is an
ordinary technique, so the preset saves it while it is on. The checkbox is disabled, with the
reason, when the file is not in the effect folders or the runtime blocks it.
`./tools/psdev preview depth` renders the Depth section, and `PS_OVERLAY_CAMERA=<fov>,<near>,<aspect>`
gives the preview a camera to show; a host that renders frames replaces it with what the bridge
measures.

`prismshade_fx_reference_render --measured-fov <degrees>` stands in for the measured camera
in headless renders, so a preset with the key can be rendered without Roblox. A preset with the
key and the angle its own value already holds, a preset with the key and no camera, and a
preset without the key must all equal the plain render bit for bit.

## Recording

The game records into `~/Movies/PrismShade/Recordings/<date time>.prismclip/`, or into
`PS_RECORD_DIR` when set. Record and Stop sit at the end of the overlay's tab strip, and
Settings holds the size, frame rate, game sound, an optional Record key and the recordings
folder. For scripted checks, a launch with `PS_RECORD_CONTROL=1` also takes requests from
`/tmp/prismshade_record_request`: `start`, `start <max height>` or
`start <max height> <frames a second>`, any of them ending in `audio` to ask for game sound,
or `stop`. 0 keeps the presented size or takes every frame; the defaults are 1080 rows and
60 frames a second, and a request without `audio` asks for no sound whatever Settings says. The request applies within 30 presents and is deleted, and
`CONTROL applied <request>` or `CONTROL ignored <request>` is logged. `/tmp/prismshade_record.txt` logs each clip's
`START` line with its sizes, how long the encoders took to start on the first frame, a
`FRAMES` line every 600 frames with the rate, drops and GPU time, and `STOP` with the
reason and file sizes. Live effects pause while recording.

Host check:

```bash
# Synthetic frames through the recorder on the GPU, read back from both movies: color
# within a step of 8-bit and opaque, depth codes as the CPU makes them at the depth's own
# size and at half size, frame times, the frame-rate cap, drops, the marker and
# notification the launcher follows, an audio.json written as the launcher would reaching
# the status while recording and as the clip closes, and a clip whose process died while
# recording. PS_KEEP_CLIPS=1 keeps the clips. Takes about fifteen seconds.
out/strict/tests/prismshade_recorder_check
```

Overlay controls, without Roblox:

```bash
# Presses Record on the fifth overlay frame; at the default font it sits near (190, 11)
# points in the simple view. The overlay closes, the shot shows the REC indicator, and
# the clip closes with the reason "Roblox quit" when the preview host exits.
PS_RECORD_DIR=/tmp/ms-clips PS_OVERLAY_CLICK=190,11,5 PS_PREVIEW_FRAMES=240 \
   ./tools/psdev preview home

# A request starts a clip with the overlay open, and the click on the tab stops it:
# STOP complete reason="stopped from the overlay".
echo start > /tmp/prismshade_record_request
PS_RECORD_CONTROL=1 PS_RECORD_DIR=/tmp/ms-clips PS_OVERLAY_CLICK=190,11,120 \
   PS_PREVIEW_FRAMES=300 ./tools/psdev preview home

# With sound asked for and no launcher answering, Home says "Game sound: waiting for the
# PrismShade app" for five seconds, then "No game sound" in red; 150 frames is 2.5 s.
echo "start 0 60 audio" > /tmp/prismshade_record_request
PS_RECORD_CONTROL=1 PS_RECORD_DIR=/tmp/ms-clips PS_PREVIEW_FRAMES=450 \
   ./tools/psdev preview home
```

### Game sound

The launcher records the game's sound for each clip that asks for it (ADR 0017), from the
moment it opens until it quits, so it must be running while Roblox records; after Play it
stays in the menu bar. It reads `PS_RECORD_DIR` from its own environment, so a game started
with `PS_RECORD_DIR` needs a launcher started with the same value, for example
`PS_RECORD_DIR=/tmp/ms-clips ./tools/psdev launcher dev`; opened from Finder it follows
`~/Movies/PrismShade/Recordings`. The first tap makes macOS ask the app that made it
whether it may record system audio: PrismShade.app when opened normally, or the terminal or
editor that started a development build or test. Nothing is recorded until the question is
answered, and after about three minutes unanswered the clip's sound fails with
`MACH_RCV_TIMED_OUT`. The global log, `~/Library/Logs/PrismShade/global.log`, has lines
starting `Game sound` when a tap starts and when it ends, with the frames and loudest
sample, and when a clip gets no sound or is passed over.

A clip with sound holds `audio.caf` and `audio.json`:

```bash
cat "<clip>.prismclip/audio.json"   # state, problem, sampleRate, channels, frames, peak, anchors
afinfo "<clip>.prismclip/audio.caf" # 32-bit float, little-endian, the tap's rate and channels
```

`tools/psdev launcher test` covers the watcher through the recorder's notification with a
sleeping process in Roblox's place, which has no sound, so no tap is made and macOS asks
nothing. The tap itself is checked by an ignored test that plays a soft 440 Hz tone with
`afplay` and taps it for two seconds; it asks for permission the first time:

```bash
cd launcher/src-tauri && cargo test --lib -- --ignored tap_hears
```

### Clips

The launcher's Clips page lists the recordings folder the launcher reads, as for game
sound, newest first, and follows the recorder's notification and window focus. It keeps
the game each clip was recorded in, found in Roblox's player logs, as `game.json` in the
clip, and caches posters from `prismshade-render poster` in
`~/Library/Caches/PrismShade/Posters`, which can be deleted at any time. The bundled
renderer is `PrismShade.app/Contents/Resources/runtime/prismshade-render`; without it the
page says the build has none. Move to Trash sends a clip to the Finder's Trash, from which
Put Back returns it.

A clip's poster opens it in the editor, which keeps `prismshade-render serve` running while
the clip is open and plays, pauses, steps and scrubs it. The Look menu lists the presets
next to the active one; with a look chosen, Recording, Look and Split show the frame as
recorded, through the look, or both with a divider. The timeline's two handles keep the
part between them, and playback stays inside it. Space plays and pauses, the arrow keys
step a frame, I and O set the start and end at the playhead, and Shift with them goes
there; the handles and the divider move with the arrow keys when focused, ten frames with
Shift. The page opens the preview when a clip is clicked and closes it on Back or when the
page goes; each opening has a session number, and a close names the one it closes. The
kept part lives in the editor until export (T15) takes it.

The Presets page also has a Previews view. It draws the recording as recorded and then every
preset on one moment of the newest recording, as small pictures one after another; the
recording and the moment are chosen above the grid, and Redraw draws them all again. A
picture opens large with the recording on the left of a divider and the preset on the right,
and Use this preset switches to it like the list does. Nothing is drawn while Roblox is
open. A preset that takes more than 45 seconds to compile is marked as not drawn, and three
in a row stop the rest. A recording whose movies are gone says it could not be drawn. To
check it: record a clip, open Presets, choose Previews, and compare a tile with the same
preset chosen in the Clips editor on the same frame.

Adjust opens the look's effects beside the picture: a switch for each technique, and its
effect's settings folded under its name, grouped by category, with a reset for each
changed setting and one for the whole effect. Sliders keep to the effect's range; the
number beside each takes any value, as the overlay does. A failed effect shows the
compiler's reason. Every change shows on the frame, and half a second after changes stop
the clip keeps the look, changes included, as `look.ini` in its `.prismclip` folder;
closing the editor saves one still waiting. A clip with a `look.ini` opens through it, as
"This clip's look" in the Look menu; choosing None deletes it. Save as preset writes the
look as a new preset beside the active one, under a name no preset has, which the overlay
lists too. Keys pressed in the panel stay there, so typing a value never plays the clip.

Export, beside Adjust, runs `prismshade-render export` for the kept part through the look,
which the editor saves into the clip first; without a look the clip exports as recorded.
It offers the recording's height or 1440, 1080, 720 and 480 below it, the recording's
frame-rate cap (60 without one) or 30, H.264 or HEVC, and the game sound when the clip has
some, and estimates the size from the export's own bit rates. Videos go to
`~/Movies/PrismShade/Exports/` as `<game> <when recorded>.mp4`, numbered rather than
replacing one already there or still being written. The panel shows the export preparing,
then each frame written with the time left, and Cancel sends SIGTERM, after which the export
removes what it wrote. One export runs at a time. It carries on when the editor closes, any
clip's Export panel shows it while it runs, and quitting the app stops it and waits up to
3 s for it to clean up. A finished export offers Play and Show in Finder and lists what the
renderer warned of; a failed one shows the renderer's reason. In narrower windows the Adjust,
Export and Clips buttons keep their icons and drop their words.

`tools/psdev launcher test` covers the listing, the game lookup, the poster cache, the
preview's requests, settings, clip look and new preset names, and exports (arguments,
progress, reasons, cancelling, names) with made-up clips and stand-in renderers. An ignored test makes a real poster through the launcher's code from the
recording the export check keeps:

```bash
PS_KEEP_EXPORTS=1 out/development/tests/prismshade_export_check   # prints the kept folder
cd launcher/src-tauri && PS_TEST_CLIP=<kept folder>/Recording.prismclip \
   PS_TEST_RENDERER=../../out/development/artifacts/prismshade-render \
   cargo test --lib -- --ignored a_recording_gets_its_poster
```

Another opens a real recording through the launcher's preview and reads its last frame,
and with `PS_TEST_PRESET` puts its first frame through that preset until the look is
ready. It renders effects on the GPU, so a light preset suits it:

```bash
cd launcher/src-tauri && PS_TEST_CLIP=<recording.prismclip> \
   PS_TEST_RENDERER=../../out/development/artifacts/prismshade-render \
   [PS_TEST_PRESET=<preset.ini>] cargo test --lib -- --ignored --nocapture a_real_recording_previews
```

A third exports the first 30 frames of a real recording at 360 rows through the launcher's
export code, as recorded or through `PS_TEST_PRESET`, and checks the progress, the finished
video and that no partial file is left:

```bash
cd launcher/src-tauri && PS_TEST_CLIP=<recording.prismclip> \
   PS_TEST_RENDERER=../../out/development/artifacts/prismshade-render \
   [PS_TEST_PRESET=<preset.ini>] cargo test --lib -- --ignored --nocapture a_real_recording_exports
```

## Attribution line

Every surface a person uses names who makes PrismShade: "Created and maintained by the people at
discord.gg/prismshade."

- The overlay shows it muted under the page in the simple and advanced layouts, on every page
  (`ui/core/PSAttribution.cpp`). The layout reserves its height, so it wraps on a narrow window and
  never covers a control.
- The launcher and the games app show it at the bottom of their sidebars, which stay on screen on every
  page. Both open the invite through a typed link or command, never a URL the page supplies.
- The macOS bundles carry it in their copyright text (`tauri.conf.json`).
- It is visible text only. Nothing is hidden in builds, presets or recordings, and recorded clips are
  not marked.

`tools/verify_repository.py` fails when one of these places loses the wording or the address, so
changing the line means changing `ui/core/PSAttribution.h`, `launcher/src/attribution.ts`,
`games/src/attribution.ts` and the README together.

## Generated output

All generated output lives under `out/`. A no-op build must compile and link nothing. Header
dependency files are generated by CMake, and `shade.metal` is an explicit dependency of the
offline metallib, embedded binary payload, renderer object, and dylib.
