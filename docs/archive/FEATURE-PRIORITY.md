# RoShade Visual Feature Inventory — Ranked by Impact

> Historical document. This records pre-revamp research or an implementation plan and is
> not an authoritative source map. Use `docs/ARCHITECTURE.md` and `docs/PLAYBOOK.md`
> for the current codebase.

Purpose: decide the order in which PrismShade
surfaces and wires features onto the `ps_engine_*` param channel, most impactful first.

**Ranking axis (in priority order):** how much the feature changes the image at a glance ·
how central it is to the "RoShade look" people install RoShade for · how many shipped
presets enable it · cost/benefit on an M2 Pro · whether PrismShade already has the pipeline
for it.

**Status legend:** ✅ = wired end to end — params, shader path and a UI control that binds
through `ps_engine_get_param`/`ps_engine_set_param` · `PARTIAL` = some pipeline exists,
feature does not · `NEW` = needs new render work.

**Audited 2026-08-19** against `engine/params/PSParams.h` (411 lines), the 26 kernels in
`engine/shader/shade.metal`, `engine/renderpass/PSRenderPass.mm` and the nine tabs in
`ui/PSOverlay.mm`.

---

## The short answer

RoShade's identity is **four effects**: SSR, MXAO(+IL), RadiantGI, and HDR bloom with
auto-exposure. Everything else is polish.

**PrismShade has all four, complete and surfaced**, plus depth of field, LUTs, sharpening
and a colour grading suite deeper than anything RoShade bundles. Every Tier S and Tier A
entry is done except lens flares. What remains is Tier B polish and the handful of dead
param slots left over from the prototype contract.

---

## Tier S — the reason people install a shader at all

| # | Feature | RoShade source | PrismShade | Why it ranks here |
|---|---|---|---|---|
| 1 | **Ambient occlusion + indirect lighting** ✅ | `qUINT_mxao.fx` (14 params + 6 defines) | ✅ 20 params, `prismshade_ao_prepare/_ao/_blur_h/_v`, Jimenez multi-bounce, Occlusion tab | In **every** modern preset and every Zeal preset (twice). Contact shadows are the single change that makes flat Roblox geometry read as 3D. The IL half (`MXAO_ENABLE_IL` → colour bleed) is what separates "has AO" from "looks pre-rendered", and roughly doubles cost. Depth is already wired and controlled (`depthValid/Near/Far`). |
| 2 | **Screen-space reflections** ✅ | `qUINT_ssr.fx` (10 params) | ✅ 48 params, Hi-Z pack, hierarchical trace, spatial denoise + temporal resolve, Reflections tab + 4 presets | The whole "Glossy" / "Very Glossy" product line is SSR-forward with nothing else but AO and bloom. Wet-looking floors are the most screenshot-shared RoShade effect. Needs depth + a normals reconstruction from depth; the grade pass already has the scene colour + depth bound. |
| 3 | **HDR bloom + tonemap + auto-exposure** ✅ | `BloomingHDR.fx` (24), `MagicBloom`, `ArcaneBloom`, `NeoBloom`, `AmbientLight` | ✅ bloom pyramid + ACES/AgX/Reinhard/Filmic + 12-param auto exposure (`prismshade_ae_meter`, wall-clock adaptation), Exposure tab | Enabled in every single preset, usually two bloom shaders stacked. PrismShade's bloom is already the better implementation; the gap is **eye adaptation** (`Auto_Exposure`: Eye Adaptation / Eyelids), which is what makes stepping out of a cave feel cinematic. Cheapest big win on this list. |
| 4 | **Screen-space GI ("ray tracing")** ✅ | `RadiantGI.fx` (44 params + 3 defines) | ✅ 20 params, mipmapped pack, multi-ring gather + bilateral blur, additive composite, Global illum tab | The headline marketing claim of the High preset. Genuinely transforms lighting — skybox colour bleeds onto geometry via `Sky_Emissive_Selection`. Ranked 4th only because cost is *Extreme* and #1's IL pass buys ~60% of the look for a fraction of the work. Do this after MXAO+IL, and reuse its sampling kernel. |

## Tier A — strong, visible, cheap relative to Tier S

| # | Feature | RoShade source | PrismShade | Why |
|---|---|---|---|---|
| 5 | **Colour grading suite** ✅ | `qUINT_lightroom.fx`, `PD80_01A/01B`, `LevelsPlus`, `MinimalColorGrading`, `HSLShift`, `SCurve` | ✅ 104 params — fused CAT02 white balance + mixer + offsets, log-space wheels, S-curve, levels, 8-band HSL, split tone, Colour tab + 8 presets | Not flashy alone, but it is the *tone* of a preset. Already fully built in PrismShade; this is a **UI-only** task — surface the existing params and it lands the same day. Highest ratio of visible change to work remaining. |
| 6 | **LUT** ✅ | `LUT.fx`, `PD80_02_Bonus_LUT_pack`, preset define `ZealLut.png` / `WildWest.png` | ✅ `engine/lut`, .cube + ReShade PNG, two 3D-texture slots with crossfade, LUT tab with preview strips | Every modern RoShade preset ships a LUT define. One texture load turns the whole grading section into one-click "looks". Big identity lever, small code. |
| 7 | **Depth of field** ✅ | `qUINT_dof.fx` ADOF (22 + 2 defines), `LightDoF`, `FocalDOF`, `DOF.fx` | ✅ 36 params, CoC pack + MRT near/far gather + near fill + focus meter, DoF tab + 4 presets | In Low/Medium/High and Zeal's stack. Instantly "cinematic" in screenshots, largely invisible while playing. Already implemented; UI-only. |
| 8 | **Sharpening** ✅ | `Smart_Sharp`, `AdaptiveSharpen`, `FineSharp`, `HighPassSharpen`, `DELC_Sharpen`, `Clarity`, `qUINT_sharp` | ✅ 24 params, post-composite `prismshade_sharpen` + two clarity passes, 4 operator modes, Sharpness tab | Six separate sharpeners across the packs and Zeal enables two. Cheap, and it's what stops bloom + AO from reading as mush. Perceived "crispness" of a premium preset. |
| 9 | **Lens flares / anamorphic streaks** | `Flair.fx` (20), `HexLensFlare` | SHIPPED | Enabled from Medium up. Very high showiness per GPU cycle — pure post on the bloom bright-pass you already compute. Effectively free once bloom exists. |

## Tier B — supporting polish, add once Tier S/A is wired

| # | Feature | RoShade source | PrismShade | Note |
|---|---|---|---|---|
| 10 | **Vignette** ✅ | `ArtisticVignette` | ✅ in composite | Frames the image; almost every RoShade preset uses it. |
| 11 | **Film grain** ✅ | `FilmGrain2`, `GrainSpread` | ✅ in composite, highlight-masked | Sells "filmic" and hides banding. |
| 12 | **Fake normal-mapped reflections** | `ReflectiveBumpMapping.fx` (14) | NEW | In High, Snow and all Zeal presets. Luminance-derived fake normals — a cheap SSR complement that makes flat walls glint. Do only if real SSR (#2) is too costly. |
| 13 | **Deband** | `qUINT_deband`, `Deband.fx` | NEW | Not "stunning", but the sqrt-encoded RGB10A2 target plus heavy grading *will* band on skies. This is the fix. Cheap insurance. |
| 14 | **Chromatic aberration** ✅ | `FlexibleCA` | ✅ edge-falloff aberration in composite | Subtle lens realism at the frame edges. Overused; keep the default low. |
| 15 | **Rim light** | `RimLight.fx` (RoShade's own) | NEW | One of only two shaders RoShade actually wrote. Edge separation on characters — reads as expensive lighting for very little cost. |
| 16 | **Anti-aliasing** | `NFAA`, `DLAA_Plus`, `Temporal_AA`, `FXAA` (Zeal) | NEW | Roblox already MSAAs; Zeal-era stacks added FXAA on top. Low priority unless aliasing shows after sharpening. |
| 17 | **God rays** | (no dedicated RoShade shader; approximated by AmbientLight/bloom) | **SHIPPED** — the `godrays` slot is now the master enable for the measured-source scattering chain (`docs/PLAN-GODRAYS.md`) | Not actually a RoShade feature, but the slot exists and radial occlusion scatter is high-drama for the cost. |

## Tier C — situational or explicitly excluded

| Feature | RoShade source | Verdict |
|---|---|---|
| **Motion blur / trails** | `MBMB`, `FakeMotionBlur`, `Trails` | Divisive; hurts a fast-moving game. Skip unless requested. |
| **Fog / adaptive fog** | `AdaptiveFog` (Snow preset), `RetroFog` | **Excluded by project invariant.** No fog, no fog params, no fog path. |
| **Snow / weather overlay** | `SnowScape`, `Snow1/2.png`, Snow preset | Novelty, texture-dependent. Low priority. |
| **9:16 TikTok overlay** | `AspectRatioSuite` + `Overlay.fx` | RoShade forces this on in all 10 presets and it is the #1 user complaint. Anti-feature — do not port. |
| **CRT / retro / stylised** | `CRT_Lottes`, `CRT_Yee64`, `Sketch`, `Comic`, `ColorfulPoster` | Off-brand for a "premium realism" shader. |
| **Distortion pack** | TinyPlanet, Swirl, Ripple, ZigZag, BulgePinch, Wave, SlitScan | Joke effects. Skip. |
| **Utility** | `DisplayDepth`, `UIMask`, `Cursor`, `FramerateLimiter`, `Daltonize`, `Dither` | `DisplayDepth` is worth a **debug view** internally — PrismShade already has `prismshade_depth.txt` for the same job. |

---

## Dead and legacy slots found during the audit

These are in the append-only contract and the MSL mirror but nothing reads them. They stay
for old configs; do not repurpose them, and do not surface controls for them.

- `godrays` — repurposed as the god ray master enable; the feature ships with 44 appended params.
- `sharpen` — retired when the operator moved to its own post-composite pass.
- `dofFocus`, `dofRange`, `dofStrength` — superseded by the 36-param `dof*` block.
- `ssaoIntensity` / `ssaoRadius` — still drive a simple `compute_ssao` inside the composite,
  separate from and redundant with the real AO chain. Worth retiring deliberately.

---

## What is actually left

**Nothing in Tier S or Tier A remains except #9, lens flares** — and that one is close to
free, since the bloom bright-pass it needs already runs every frame. It is the single
highest showiness-per-cycle item on the whole list.

After that, in order:

1. **Lens flares / anamorphic streaks (#9)** — cheap, reuses the existing bright-pass.
2. **Deband (#13)** — a fix, not a feature. The sqrt-encoded RGB10A2 target plus 104 params
   of grading will band on skies; `cgDither` already helps, a real deband pass finishes it.
3. **Rim light (#15)** — normals are already reconstructed for AO and SSR, so the cost is
   one composite term. Edge separation on characters reads as expensive lighting.
4. **Retire the dead slots** — remove the redundant composite `compute_ssao` path so there
   is one AO implementation, not two.

Everything below that is Tier C: skip fake normal-mapped reflections (real SSR supersedes
it), skip motion blur, skip the 9:16 overlay, and fog stays excluded by invariant.
