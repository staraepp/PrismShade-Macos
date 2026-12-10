# Cross-game reach: research

> Research record, 2026-10-10. It is not an authoritative source map; `docs/ARCHITECTURE.md`
> and `docs/PLAYBOOK.md` remain the sources of truth. Every claim carries a label:
> **verified** (read in the repository or reproduced on this machine), **researched** (reported
> by a delegated research agent from the web or from a read-only look at an installed bundle,
> and not repeated here) or **unverified** (not tested). Five research agents wrote the
> "researched" claims; none of them launched a game.

## Purpose

PrismShade Games ([ADR 0037](adr/0037-games-get-their-own-library-app.md)) loads the Metal
runtime into single-player Mac games. This record answers what else it could reach, and what has
to be true for a game to work.

## What is installed here, and what the inspector says (verified)

- The Sims 4 (`/Applications/EA Games`): Metal, ad hoc signed, debugger attach through the EA app.
- Roblox Studio: arm64 only, Developer ID, hardened runtime, no `allow-dyld-environment-variables`,
  Metal and OpenGL listed. A scratch copy outside `/Applications` re-signed in about ten seconds
  through the game loader's `prepare`, passed `codesign --verify --deep --strict`, and the
  inspector then read it as ready with insertion. Nothing was launched.
- Geometry Dash (Steam): OpenGL only, so the inspector warns that PrismShade most likely cannot
  process it. The Hollow Knight and Stardew Valley entries in Steam are not valid app bundles, and
  the other `~/Applications` entries are shortcuts, so none could be inspected.

## Metal games (the supported scope)

- **Depth encoding.** Researched: Unity states that Metal uses a reversed Z buffer (range 1 to 0),
  and Godot 4.3 adopted reversed Z. Unreal, Source ports and MoltenVK games could not be
  confirmed. The clear value alone is a heuristic; the depth compare function (greater or
  greater-equal for reversed, less or less-equal for standard) is the stronger signal, and a
  disagreement between the two should lower confidence, not pick a side.
- **Unreadable depth.** Researched, from forum summaries: memoryless depth cannot be sampled,
  depth stored as DontCare is discarded after the pass, and multisampled depth needs a resolve.
  The runtime already treats these cases as in the PLAYBOOK; the same rules apply to any game.
- **Built so far (ADR 0047).** A tally of depth clears, logged in the heartbeat. The compare
  function is not observed yet, because that needs a hook on the encoder.

## Roblox Studio

- Researched, from a read-only look at the bundle: one 216 MB arm64 executable with the engine
  inside, Qt 5.15.9 widgets, no renderer library of its own. The Metal and GLSL3 shader packs
  are byte-identical to the player's, so Studio runs the same renderer.
- Researched: the viewport is probably an NSView with its own CAMetalLayer inside a Qt window,
  and floating panes may be separate windows. A hook may therefore see several Metal layers and
  must pick the viewport, or Qt's own surfaces get graded too.
- Researched: Studio has a graphics API setting with Metal, OpenGL and Vulkan entries. Whether
  this Mac's Studio uses Metal, the depth format and the reversed-Z convention need a launch.
- Researched: updates probably replace `/Applications/RobloxStudio.app` in place, which would undo
  a re-sign. How the updater checks signatures is unverified.
- Multi-client tests (Server and Clients, Team Test) start more Studio processes, and each needs
  the runtime. Unverified.

## Launcher hand-over and signing

- Verified in the loader: the game loader replaced `DYLD_INSERT_LIBRARIES` instead of adding to it,
  and its re-sign pass only signed files by extension and folder. Both are fixed in ADR 0047.
- Researched: a Steam game that calls `SteamAPI_RestartAppIfNecessary` is relaunched through Steam
  when started directly, which drops the insertion. A `steam_appid.txt` next to the executable
  makes the call return false; its placement in a signed bundle is unverified. The inspector does
  not look for the call yet.
- Researched: `codesign --deep` is deprecated for signing; sign each code item inside out and
  verify with `--deep --strict`.
- Researched: other stores' hand-over behavior (Epic, GOG, Battle.net, Ubisoft Connect) is
  unverified, and Unity and Unreal default entitlements need a real build to check.
- Anti-cheat: the inspector now also names PunkBuster, FACEIT, Ricochet and GameGuard, and treats
  any other file that calls itself an anti-cheat as one. VAC lives in the Steam client and cannot
  be seen from the bundle.

## OpenGL

- Researched verdict: partly realistic, a spike and not a commitment. The flush call
  (`CGLFlushDrawable`) is the natural interception point, injection is the easy part for an ad hoc
  signed game, and the hard parts are reading the final image and a depth buffer cheaply. Reading
  the frame with `glReadPixels` through a ring of pixel buffer objects is the first thing to
  measure. Depth effects are a large effort and may not be possible per game.
- Researched prior art: StarShade (github.com/Cahardy77/StarShade) captures a game window with
  ScreenCaptureKit and draws Metal shaders in a transparent overlay without injecting. It reads
  ReShade presets and has no depth. RenderDoc's early GL hooking used dyld interposing.
- Unverified: whether Apple's OpenGL is implemented on Metal, which would matter for hooking.
- Size for a colour-only version: medium for the hook and overlay, medium again for any GLSL port.

## Vulkan (MoltenVK) and Wine, CrossOver, Game Porting Toolkit

- Researched verdict for MoltenVK games: partly realistic, medium for colour only. MoltenVK ends
  in Metal, so the existing Metal hook should see its drawables, but how presentation maps to
  `presentDrawable`, the depth formats and the pass structure are unverified. A Vulkan layer would
  see real images and formats but a game that links MoltenVK directly can bypass the loader, so the
  Metal hook is the more universal point.
- Researched verdict for Wine, CrossOver and the Game Porting Toolkit (D3DMetal): partly realistic
  and large. The process to enter is the one running the game executable, it is usually x86_64
  under Rosetta so it needs the runtime's x86_64 slice, and its binaries are hardened, so entering
  it means re-signing a Wine or CrossOver binary. That is the path that always needs the devs' OK.
- Researched prior art: vkBasalt runs a subset of ReShade effects as a Vulkan layer on Linux and
  has no macOS support. No macOS Metal or Vulkan post-processor was found.

## Decisions this record supports

1. Metal first. OpenGL, MoltenVK and Wine stay research until a spike is asked for.
2. Studio is the nearest new target: same renderer, same signing situation as the Roblox client.
   The first launch should only log the layers and drawable sizes, before any effect is drawn.
3. The depth convention is observed first, then used, then given a compare-function signal.

## What this record does not establish

No game was launched for it. The depth conventions of Unreal, Source ports and MoltenVK games, the
Studio pass layout, store hand-over beyond Steam and EA, and the cost of reading frames from
OpenGL are all open.
