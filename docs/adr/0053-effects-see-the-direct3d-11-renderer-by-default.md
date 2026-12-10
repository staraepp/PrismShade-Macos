# ADR 0053: Effects see the Direct3D 11 renderer by default

Status: accepted

Date: 2026-10-14

## Context

`__RENDERER__` tells an effect which graphics API ReShade runs on: the Direct3D feature level
for Direct3D (`0xb000` for 11_0, `0xb100` for 11_1) and `0x20000 + (major << 12 | minor << 8)`
for Vulkan. PrismShade reported `0x21300`, Vulkan 1.3, because its effects compile through the
SPIR-V path ReShade uses for Vulkan. Real ReShade on Windows with Roblox most likely runs
Direct3D 11, and the real-ReShade comparison harness creates an 11_0 device and reports
`0xb000` (its log reads "Using feature level b000").

A sweep on 2026-10-14 compiled and rendered every effect in the devs' library that mentions
`__RENDERER__` directly or through an include (83) on one real Roblox frame at both values.
Seven changed the image by more than rounding: CRTEasymode, Frequency_CS, NGLighting,
NTSCCustom, VHSPro, Lumenite QuantAO and pCamera, and four more by under 0.1 of 255 or on a
few pixels. Everything else, qUINT SSR and MXAO included, does not read the value.

Real ReShade at feature level 11_0 was then run on the first six. CRTEasymode, the one that
branches on the value (`if (__RENDERER__ >= 0x10000 || __RENDERER__ == 0x0B100 || ...)`
for an "OGL and DX10/11 fix"), differs from ReShade by a mean of 4.44 of 255 at `0x21300` and
by 0.00 (maximum 1, SSIM 1.0000) at `0xb000`. The others differ from ReShade by the same amount
at both values (NGLighting 0.31 and 0.31, Lumenite QuantAO 0.64 and 0.53, pCamera 33.8 and 33.7,
VHSPro 15.9 and 16.3, which read the clock and random numbers or differ for other reasons), and
Frequency_CS gave no ReShade frame in the harness. Its Direct3D compile fails for NTSCCustom
(the loop-unroll error X3511), so there is nothing to compare.

## Decision

- By default `__RENDERER__` is `0xb000`, Direct3D 11 at feature level 11_0
  (`kPSFXRendererId`, `engine/reshade/PSFXCompiler.h`).
- `PS_FX_RENDERER_ID`, decimal or `0x` hexadecimal, overrides it for a launch, for comparing the
  branches of an effect that keys on it. A missing, malformed or out-of-range value is ignored.
  The old Vulkan value is `PS_FX_RENDERER_ID=0x21300`.
- `PSFXCompileRequest::renderer_id` carries the value, so a host that knows its API can say so.

## Consequences

- Effects that branch on the renderer take the branch they take on Windows when Roblox's device
  is 11_0. CRTEasymode and the effects of the same kind now match ReShade at the level of
  its other effects.
- Whether Roblox on Windows creates an 11_0, an 11_1 or a Vulkan device is not known. A
  Windows `ReShade.log` ("Using feature level ...") settles it, and the Windows report tool
  collects it. At `0xb100` CRTEasymode would take the branch PrismShade took before.
- An effect that keyed a workaround on Vulkan no longer gets it. No such effect was found
  in the library: of the 83, none that changed image does so in a way that looks broken.
- Not covered: Depth3D (SuperDepth3D) checks for Vulkan and DirectX 12 and gave no frame in the
  headless harness before or after, the Lilium HDR setup and the FXShaders API macros were
  not compared with real ReShade, and VRS_Map and vort Static changed by a few pixels that were not
  traced.
