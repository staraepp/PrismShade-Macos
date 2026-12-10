# LUT — implementation plan

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Colour lookup tables as a first-class PrismShade feature: a loader that turns `.cube` files
and RoShade/ReShade PNG strips (ZealLut.png, WildWest.png and friends) into a hardware-
sampled 3D texture, a composite stage that applies them correctly in the right colour space,
a library/browser UI with live preview and A/B blending, and name-keyed config persistence.

Status when this was written: `PSParams.lut` exists as a dead slot (default 0, never read by
`shade.metal`, no texture path). Everything below is new work.

## 0. Objective and boundaries

Objective: select a LUT from a managed library and see it applied to the graded scene, at
full quality, with sub-0.1 ms cost, persisted by name in configs, and auditionable without
leaving the game.

In scope: `.cube` (3D and 1D), PNG/EXR-free 8-bit strip and grid atlases, two LUT slots with
crossfade, intensity and protection controls, split-screen compare, library management,
hot reload, config persistence, headless verification.

Out of scope: authoring/exporting LUTs, `.3dl`/`.look`/`.icc` formats, per-object LUTs,
fog (excluded project-wide), and any change to the AO/SSR/GI/AE passes.

Invariants this must not break: params is APPEND-ONLY and the MSL mirror stays field-for-
field; every new float gets a row in `PSParamTable.h`; the grade still encodes right before
the fmt=80 composite; grade passes never re-match the scene signature; no named feature
leaks into `PSEngine.h`; the UI only reads/writes slots through `ps_engine_*`.

## 1. Colour-space design (the part that decides whether it looks right)

Three facts drive it:

- The scene texture is RGB10A2Unorm holding sqrt-encoded (gamma-2.0) HDR. The composite
  already decodes to linear, grades, tonemaps, then re-encodes.
- ReShade-style PNG LUTs are authored against a display-referred sRGB backbuffer. Their
  input axis is the encoded value, not linear light.
- `.cube` files come in two flavours in practice: display-referred (input 0-1 sRGB, the
  common "creative look" export) and log/scene-referred (input is a log curve).

So the feature carries an explicit apply stage, defaulting to the one that matches the
assets the user actually has:

**Stage 0 — After tonemap (default).** Immediately after `apply_tonemap`, before vignette
and grain (so camera artefacts stay on top of the look, as on a real camera):

    encoded = pow(saturate(linear_color), 1/2.2)      // display-referred sRGB-ish
    graded  = lut_sample(encoded)
    linear_color = pow(graded, 2.2)

**Stage 1 — Before tonemap (log shaper).** Applied on the linear HDR value just before
`apply_tonemap`, for `.cube` files authored for log input:

    t = saturate((log2(max(linear_color, 1e-5)) - lutShaperMin) / (lutShaperMax - lutShaperMin))
    graded = lut_sample(t)
    linear_color = exp2(mix(lutShaperMin, lutShaperMax, graded))

Defaults `lutShaperMin = -10`, `lutShaperMax = 6.5` (an AgX-like 16.5-stop window).

Both stages sample one `texture3d<float>` through a `linear/linear/clamp_to_edge` sampler, so
the hardware does the trilinear interpolation — one fetch, no manual tetrahedral maths.

**Half-texel correction is mandatory** (the classic LUT bug: washed ends, clipped whites):

    float3 lut_coord(float3 c, float size) {
       float scale = (size - 1.0) / size;
       float offset = 0.5 / size;
       return saturate(c) * scale + offset;
    }

`size` comes from `lut_tex.get_width()`, never from a param, so a 17/33/64 grid is handled
without the CPU telling the shader anything.

## 2. Parameter block (append 16, repurpose one)

`engine/params/PSParams.h` — the existing `lut` slot becomes the feature's master enable.
It has never been read by the shader and defaults to 0, so every config ever written already
carries "off"; nothing can be misinterpreted. Its `PSParamTable.h` row keeps the name `lut`.

Append exactly 16 floats (keeps the multiple-of-4 rule and the MSL mirror aligned):

    float lutMix;              // 0..1 opacity of the LUT result             default 1.0
    float lutStage;            // 0 = after tonemap, 1 = before tonemap      default 0.0
    float lutPreserveLuma;     // 0..1 ratio-restore original luminance      default 0.0
    float lutHighlightProtect; // 0..1 fade the LUT out of the highlights    default 0.0

    float lutShadowProtect;    // 0..1 fade the LUT out of the shadows       default 0.0
    float lutBlend;            // 0 = slot A, 1 = slot B, crossfade between  default 0.0
    float lutDebugView;        // 0 off, 1 split, 2 ramp, 3 difference       default 0.0
    float lutSplitPos;         // 0..1 split-screen divider                  default 0.5

    float lutShaperMin;        // log stage low EV                           default -10.0
    float lutShaperMax;        // log stage high EV                          default 6.5
    float lutSaturation;       // post-LUT saturation trim                   default 1.0
    float lutHotReload;        // 0/1, CPU-side flag, persisted by config    default 1.0

    float lutSizeA;            // VOLATILE, engine-written grid size of A
    float lutSizeB;            // VOLATILE, engine-written grid size of B
    float lutState;            // VOLATILE, 0 idle 1 loading 2 ready 3 error
    float lutReserved;         // VOLATILE, pad to a multiple of 4

`engine/params/PSParamIndex.h` gains `PS_SLOT_LUT_ENABLED` (on the existing `lut` field) plus
one slot macro per appended param. `engine/params/PSParamTable.h` gains one row each, with
`PS_PARAM_ROW_VOLATILE` for the last four — the engine owns them, so a config load must never
stamp a stale grid size or load state over live runtime facts.

Defaults land in `ps_params_defaults`. Env probes in `ps_params_set_defaults`:

    PS_LUT_ENABLED=1        bring the feature up at launch
    PS_LUT_FILE=<name>      select slot A at launch (no extension needed)
    PS_LUT_FILE_B=<name>    select slot B
    PS_LUT_MIX=<0..1>       override the mix
    PS_LUT_STAGE=<0|1>      override the apply stage
    PS_LUT_DEBUG=<0..3>     force a debug view (the headless positive control)

## 3. Engine module — `engine/lut/PSLut.{h,mm}`

New module, disjoint from every existing engine file, so it can be built by one worker
without touching an engine `.mm` anyone else owns.

    #define PS_LUT_NAME_MAX 96
    #define PS_LUT_PATH_MAX 1024
    #define PS_LUT_MAX 256
    #define PS_LUT_SLOTS 2

    typedef enum { PS_LUT_FORMAT_CUBE_3D, PS_LUT_FORMAT_CUBE_1D,
                   PS_LUT_FORMAT_PNG_STRIP, PS_LUT_FORMAT_PNG_GRID } PSLutFormat;
    typedef enum { PS_LUT_IDLE, PS_LUT_LOADING, PS_LUT_READY, PS_LUT_ERROR } PSLutState;

    typedef struct {
       char name[PS_LUT_NAME_MAX];   // file basename, the config key value
       char path[PS_LUT_PATH_MAX];
       int  size;                    // grid size once loaded, 0 before
       int  format;
       long long modified;           // mtime, drives hot reload
       long long bytes;
    } PSLutEntry;

    const char *ps_lut_directory(void);
    int   ps_lut_scan(void);                                   // rescan, returns count
    int   ps_lut_list(PSLutEntry *out, int capacity);
    int   ps_lut_import(const char *source_path);              // copy a file into the library

    int   ps_lut_select(int slot, const char *name);           // async load, returns queued
    const char *ps_lut_selected(int slot);
    int   ps_lut_state(int slot);
    int   ps_lut_size(int slot);
    const char *ps_lut_last_error(void);

    void *ps_lut_texture(int slot, void *device);              // id<MTLTexture>, nil if not ready
    void *ps_lut_identity_texture(void *device);               // 2x2x2 identity, never nil
    const unsigned char *ps_lut_preview(const char *name, int *width, int *height);
    void  ps_lut_tick(void);                                   // mtime check, cheap, rate-limited

Library directory: `~/Library/Application Support/PrismShade/luts/`, created on first use,
alongside the existing `configs/` directory.

### Loading

- Parsing and texture creation happen on a background `dispatch_queue`. The render thread
  never parses, never allocates a LUT, never blocks; it reads the published texture pointer
  under `g_lut_lock` (an `os_unfair_lock`, same pattern as `g_resource_lock`).
- A `.cube` parse reads `LUT_3D_SIZE` / `LUT_1D_SIZE`, optional `DOMAIN_MIN` / `DOMAIN_MAX`,
  and `size^3` (or `size`) RGB triples. A 1D table is baked onto a 33^3 grid at load time so
  the shader only ever knows about 3D textures. Domains other than 0-1 are folded into the
  values at parse time for the same reason.
- A PNG parse uses `CGImageSourceCreateWithURL` + a 32-bit RGBA `CGBitmapContext` draw, which
  gives a known layout regardless of what the file carries. Layout detection:
  `width == height * height` is a horizontal strip (blue tile index left to right, the
  ReShade/RoShade convention); `width == height` with an integer `size` such that
  `size * tiles == width` and `tiles * tiles == size` is a square atlas. Anything else is an
  error with a readable message, not a crash.
- PNG values are used verbatim (display-referred). No linearization at load — that would
  double-apply the transfer function and is exactly what makes ported LUTs look milky.
- Texture: `MTLTextureType3D`, `MTLPixelFormatRGBA16Float`, `usage = ShaderRead`,
  `storageMode = Shared` (unified memory, no staging blit needed). A 33-grid costs 287 KB, a
  64-grid 2 MB — both trivial, both uploaded once with `replaceRegion`.
- Failure leaves the previous texture in place and sets `PS_LUT_ERROR` plus a message the UI
  shows inline. A half-loaded LUT never reaches the composite.

### Identity dummy

`ps_lut_identity_texture` returns a 2x2x2 RGBA16Float identity ramp, built once. The
composite binds it at both LUT indices whenever a slot is not ready, exactly as
`ao_dummy_for` does for AO. Metal requires a valid binding for a declared texture argument;
this is the reason the feature can be toggled mid-frame without validation errors.

### Hot reload

`ps_lut_tick` is called from the grade path once every 300 grades (the existing perf tick
cadence), gated on `lutHotReload`. It stats the two selected files and re-queues a load when
`mtime` moved. Re-saving a LUT in Photoshop or DaVinci updates the game without a relaunch.

### Preview strips

`ps_lut_preview` returns a cached 160x24 RGBA8 buffer per entry: a horizontal ramp of neutral
greys plus saturated hue wedges, pushed through the LUT on the CPU with the same half-texel
trilinear maths as the shader. Cheap (a few thousand lookups), computed on the background
queue at scan time, and the UI turns it into a small `MTLTexture` for `ImGui::Image`. This is
what makes a library browsable instead of a list of filenames.

## 4. Shader — `engine/shader/shade.metal`

1. Mirror the 16 appended params in the MSL `PSParams` struct, in the same order. This is the
   single highest-risk edit in the whole feature: a mismatch makes every param after the
   break read garbage.
2. Add the sampler and helpers near the existing sampler block:

       constexpr sampler g_lut_sampler(mag_filter::linear, min_filter::linear,
                                       address::clamp_to_edge);

       static inline float3 lut_lookup(texture3d<float> lut, float3 value) { ... }   // half-texel
       static inline float3 lut_pair(texture3d<float> a, texture3d<float> b,
                                     float3 value, float blend) { ... }              // A/B crossfade
       static inline float3 lut_apply(float3 graded, float3 original, constant PSParams &p) { ... }

   `lut_apply` carries mix, preserve-luma (ratio restore against the original luminance),
   shadow/highlight protection (smoothstep masks on the *perceptual* luma — the project has
   already paid for this lesson twice with AO and SSR), and the post-LUT saturation trim.
3. Extend `prismshade_fragment` with `texture3d<float> lut_a [[texture(9)]]` and
   `lut_b [[texture(10)]]`.
4. Two call sites, both guarded by `p.lut > 0.5 && p.lutMix > 0.0`:
   - log stage, immediately before `apply_tonemap`;
   - display stage, immediately after `apply_tonemap` and before the vignette block.
5. Debug views, returning early exactly like the AO/SSR/GI debug blocks:
   - 1 split screen: LUT applied only where `in.uv.x > lutSplitPos`, with a one-pixel divider;
   - 2 ramp: draw the LUT's own response curve over a synthesized gradient, which reads the
     table rather than the scene and is therefore valid on HOME;
   - 3 difference: `abs(graded - original) * 4`, for judging how much a LUT is actually doing.
6. No other pass changes. AO, SSR, GI, AE and the bloom chain are untouched.

## 5. Render pass — `engine/renderpass/PSRenderPass.mm`

- `blit_fullscreen` gains `src9` and `src10` parameters, following the existing explicit-
  argument style (all fifteen call sites pass `nil, nil`). A refactor to an array was
  considered and rejected: it touches every call site with no behavioural gain, and ARC
  qualifier fiddliness on `id` arrays is a real trap.
- Before the composite, under `g_resource_lock`:

      id<MTLTexture> lut_a = (__bridge id<MTLTexture>)ps_lut_texture(0, (__bridge void *)device);
      id<MTLTexture> lut_b = (__bridge id<MTLTexture>)ps_lut_texture(1, (__bridge void *)device);
      id<MTLTexture> identity = (__bridge id<MTLTexture>)ps_lut_identity_texture(...);
      if (lut_a == nil) { lut_a = identity; }
      if (lut_b == nil) { lut_b = lut_a; }          // one loaded slot means no crossfade cliff

- The composite call passes them at 9 and 10.
- `ps_render_post_process` (the drawable-space path) binds only texture 0, so it must set
  `params.lut = 0.0f` next to the existing `params.aoEnabled = 0.0f` line. Missing this is an
  unbound-texture validation error, not a visual bug — it would show up in
  `/tmp/rbx_launch.log`, not on screen.
- The perf line gains `lut=%d lutsize=%d stage=%.0f` so a timing sample proves which LUT state
  produced it.
- `ps_lut_tick()` is called on the existing 300-tick boundary, off the hot path.

## 6. Config persistence — `engine/config/PSConfig.{h,mm}`

A LUT's identity is a name, not a float, and the store is float-only today. Extending it is
the right call: a config is meant to snapshot the whole look, and a look without its LUT is
not the look.

- Add a text-key registry beside the param table:

      #define PS_CONFIG_TEXT_TABLE(X) \
         X("lutFileA", ps_lut_selected_a, ps_lut_select_a) \
         X("lutFileB", ps_lut_selected_b, ps_lut_select_b)

  Getter returns `const char *`, setter takes one. The registry keeps `PSConfig` ignorant of
  what a LUT is, exactly as the param table keeps it ignorant of what exposure is.
- File format: text keys are written as `lutFileA = <name>` in a `[text]` block after the
  numeric block. The parser routes a line to the text registry when the key matches a text
  row, so text keys never inflate the `unknown` count. `PS_CONFIG_FORMAT` bumps to 2; a
  format-1 file loads unchanged and simply carries no LUT.
- `PS_CONFIG_FIELD_TEXT` joins the field-state enum so the inspect table can show
  `lutFileA  ->  WildWest` in the same grid as the numeric rows.
- `ps_config_reset_defaults` clears both slots through the setters, so "reset to defaults"
  actually removes the LUT rather than leaving the last one hanging on a neutral param block.
- Every load logs the text keys it applied into `/tmp/prismshade_config.txt` alongside the
  existing applied/unknown/missing counts.

## 7. UI — `ui/PSOverlay.mm`, new "Colour" tab

Placed after "Exposure" in the main tab bar, behind the same `engine_on` disable as the other
feature tabs, and built from the existing `feature_header_row` / `section_header` /
`slot_slider` / `slot_combo` / `preset_row` vocabulary so it looks native to the panel.

Main tab, top to bottom:

1. **Header row** — `feature_header_row("LUT", PS_SLOT_LUT_ENABLED, ..., lut_reset_defaults)`
   with the standard Advanced and Reset buttons.
2. **Presets** — `Off look / Subtle / Standard / Full`, setting mix and the protection pair
   (0.25 / 0.6 / 1.0 mix, protection easing off as mix rises).
3. **Library** — the centrepiece:
   - a search `InputTextWithHint("Filter", ...)` that filters by substring, case-insensitive;
   - a scrolling list of rows, each `[preview strip] name  33^3  .cube`, selectable;
   - single click assigns to the active slot and loads immediately (auditioning is the whole
     point — no Apply button);
   - up/down arrows move the selection and apply live while the list has focus, so a user can
     flip through twenty looks in the scene in a few seconds;
   - right-click context menu: `Assign to slot A`, `Assign to slot B`, `Reveal in Finder`,
     `Copy name`;
   - an empty state that names the directory and offers `Open folder` when the scan is empty,
     rather than an inexplicably blank box.
4. **Slots** — two rows, A and B, each showing the selected name, grid size, format badge, a
   state chip (`Ready` green / `Loading` amber / `Error` red with the message on hover) and a
   `Clear` button. Below them the `Blend A -> B` slider (`PS_SLOT_LUT_BLEND`), disabled when
   fewer than two slots are ready.
5. **Look** — `Intensity` (lutMix), `Preserve luminance`, `Shadow protect`,
   `Highlight protect`, `Saturation`.
6. **Buttons row** — `Rescan`, `Open folder`, and an `Import` field taking a path (the file is
   copied into the library, so a config referring to it keeps working).

Advanced window ("LUT advanced"), tabbed like the AO/SSR/GI ones:

- **Apply** — stage combo (`After tonemap` / `Before tonemap (log)`), shaper min/max sliders
  (disabled unless the log stage is selected), `Hot reload` checkbox.
- **Debug** — view combo (`Off` / `Split screen` / `Ramp` / `Difference`) and the split
  position slider.
- **Info** — directory path, entry count, bytes resident, last error, and the load time of the
  current slot, which is where a "why does this look wrong" session starts.

Home/Performance tab gains one stat row: `LUT  33^3 . 287 KB . +0.03 ms`, so the cost is
visible next to every other cost rather than taken on trust.

Threading note for the UI: the browser only ever calls `ps_lut_*`, which is lock-guarded and
non-blocking. Preview textures are created lazily for visible rows only and cached in a small
map keyed by name, so scrolling a 200-LUT library does not allocate 200 textures.

## 8. Build — `build/build.sh`

- `-Iengine/lut` in `INCLUDES`.
- `engine/lut/PSLut.mm` in `PROJECT_SOURCES`, before `PSRenderPass.mm`.
- `-framework ImageIO` on the link line (PNG decode; CoreGraphics alone is not enough).

## 9. Verification — headless, with controls

Nothing here is judged by eye. New diagnostic file `/tmp/prismshade_lut.txt`:

    lut dir=<path> entries=<n>
    SCAN entries=<n> ms=<t>
    LOAD slot=A name=<name> format=cube3d size=33 ms=<t>
    LOAD failed slot=A name=<name> error=<message>
    RELOAD slot=A name=<name> mtime=<t>

Controls, in the order they should be run:

1. **Fixtures.** Generate two `.cube` files into the library with a short script:
   `ps_identity.cube` (exact identity, 33 grid) and `ps_invert.cube` (`1 - c`). Generate one
   PNG strip fixture the same way (`ps_invert_strip.png`, 64-grid, 4096x64) so both loaders
   are exercised.
2. **Negative/positive pair on the pixel probe.** Launch with everything neutral:
   - `PS_LUT_ENABLED=1 PS_LUT_FILE=ps_identity` must give `changed=0` in
     `/tmp/prismshade_pixels.txt`. This is the half-texel test — an identity LUT that changes
     a pixel means the coordinate maths is wrong, and it is the single most common LUT bug.
   - `PS_LUT_ENABLED=1 PS_LUT_FILE=ps_invert` must give `changed=1`, and the after-pixel must
     be near the complement of the before-pixel.
   - `PS_LUT_FILE=ps_invert_strip` must produce the same result as `ps_invert`, which proves
     the PNG path agrees with the cube path.
3. **Prove the test can fail.** Break `lut_coord` (drop the half-texel offset), confirm the
   identity run flips to `changed=1`, restore, confirm it returns to `changed=0`. Report both
   states.
4. **Positive control for the measurement itself.** Quote the `SCAN entries=` line and the pid
   from `/tmp/prismshade_perf.txt` next to any "no change" result, so an absence is never
   reported without proof the path ran.
5. **Cost.** Compare `/tmp/prismshade_perf.txt` grade GPU ms with `lut=0` and `lut=1` over 300-
   frame samples at the same resolution, with AO/SSR/GI off so the LUT is the only variable.
   Expectation is under 0.05 ms; anything above 0.2 ms means the sampler or the format is
   wrong and the plan is not met.
6. **Config round trip.** Save a config with a LUT selected, `ps_config_reset_defaults`, load
   it back, and read `/tmp/prismshade_config.txt` for the `lutFileA` text key being applied
   and the LOAD line's counts. Then load a format-1 config written before this feature and
   confirm it still loads with zero unknowns.
7. **Validation errors.** `/tmp/rbx_launch.log` must stay clean across the toggle, the slot
   clear, and the mid-run reload — the three moments an unbound 3D texture would surface.

## 10. Sequencing

The whole feature spans params + shader + engine + config + UI, which under the playbook's
ownership rule is one worker, not a fan-out. Order matters because each step's inputs come
from the previous one:

1. Params: append the block, index macros, table rows, defaults, env probes. Build. The
   static assert in `PSParamTable.h` is the gate — it fails if a row is missing.
2. `engine/lut` module with both parsers, the identity dummy, and the diagnostics, plus the
   build.sh wiring. Verified standalone by the SCAN/LOAD lines before any pixel moves.
3. Shader: MSL mirror first, then the helpers, then the two call sites, then the debug views.
   Build (the offline `metal -c` in build.sh catches mirror mistakes early).
4. Render pass: bindings, dummies, `post_process` guard, perf line, tick.
5. Verification round 1: fixtures, identity/invert pair, break-and-restore.
6. Config text keys and the round-trip control.
7. UI: tab, library browser, slots, advanced window, Home stat row.
8. Verification round 2: cost comparison, validation log, config round trip through the panel.
9. Docs: `CLAUDE.md` (state, layout, shader chain, env probes, lessons), `docs/PLAYBOOK.md`
   §3/§5/§9, `docs/ARCHITECTURE.md`, `engine/README.md`. Code and docs move together.

## 11. Failure modes this plan pre-empts

- Missing half-texel scale/offset — washed-out ends and clipped whites. Caught by the identity
  fixture.
- Linearizing PNG LUT values at load — milky, low-contrast looks. The values are used verbatim.
- Applying a display-referred LUT to linear HDR — everything crushes to the bottom of the
  table. The stage selector exists precisely so this is a choice, not an accident.
- An unbound `texture3d` when no LUT is loaded — Metal validation error rather than a visual
  bug, so it must be found in `/tmp/rbx_launch.log`. The identity dummy prevents it, and
  `ps_render_post_process` needs the same guard.
- Parsing on the render thread — a frame-long stall on every selection. All loads are async.
- A luma-keyed protection mask written against linear HDR — it never engages, because most
  geometry sits below luma 0.3. Masks key on `sqrt(luminance)`, the lesson AO and SSR already
  paid for.
- Config keyed by a library index instead of a name — the selection silently changes when a
  file is added. Text keys carry the name.
