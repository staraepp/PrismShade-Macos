# ADR 0022: The runtime ships for Apple silicon and Intel

Status: accepted

Date: 2026-10-01

## Context

The runtime, the clip renderer and the launcher were built for arm64 only. Testers whose
`RobloxPlayer` is Intel (x86_64) could not load PrismShade, and the launcher refused Play
for them (PLAYBOOK, 2026-09-25). The devs now have a tester with an Intel Mac and accept
that PrismShade may run slowly there.

Three things in the code were written for Apple silicon without saying so:

- The frame-scheduler patch matches fixed 32-bit ARM instruction words in Roblox's text
  section. On an x86_64 image those words are bytes of unrelated instructions, so a match
  would patch code that is not the scheduler.
- Several textures the CPU writes were made with `MTLStorageModeShared`. Apple's Metal
  documentation says shared storage is not available for textures on non-Apple-family
  GPUs, which includes Intel and AMD GPUs; buffers are unaffected.
- Recording and clip rendering hand textures between the CPU and the GPU through shared
  storage and IOSurface-backed buffers, which could not be checked without an Intel or AMD
  GPU.

## Decision

- `PRISMSHADE_ARCHITECTURES` sets the architectures a build targets. It defaults to the
  host's, so a Mac builds and tests for itself. The `universal` preset builds arm64 and
  x86_64 slices, and `tools/psdev launcher stage` and `launcher build` ship that build: a
  universal runtime, universal `prismshade-render` and a universal launcher. Staging refuses
  a runtime or renderer missing either slice, or whose minimum macOS in any slice is newer
  than the launcher's. The `x86_64` preset runs every host check as x86_64, which on Apple
  silicon is Rosetta.
- The scheduler patch runs only when the Roblox image's Mach-O CPU type is arm64
  (`ps_scheduler_cpu_type_supported`). Otherwise the runtime logs
  `SCHEDULER unavailable reason=unsupported-cpu cpu=<name>` and leaves frame pacing alone.
- Textures the CPU writes use shared storage when the device is in the Apple GPU family and
  managed storage otherwise (`engine/render/PSGpuCaps.h`).
- Recording and clip rendering stop with a stated reason on a GPU outside the Apple family
  instead of running untested readback paths. This is a limit of the first Intel build, not
  a design goal; lifting it needs a run on Intel or AMD hardware.
- The launcher's Play check is unchanged: it refuses a Roblox whose architectures share none
  with the runtime's. A universal runtime shares one with either Roblox, so it only
  triggers for an Apple-silicon-only build, and its message says so.
- The runtime logs the GPU's name, family, unified memory, power class and the process's
  architecture when the present hooks install, to `/tmp/prismshade_scene.txt`.

## Consequences

- Effects, depth, camera and render ordering are shared by every architecture. Nothing in
  `PrismRenderCore` branches on the GPU vendor.
- The depth-resolve filter stays `Max`: Apple lists the filters from macOS 10.14 with no GPU
  family restriction. That is the documentation's statement, not something observed on an
  Intel or AMD GPU.
- Performance on Intel is unmeasured. The ReShade effects, AO, SSR, GI and depth of field
  were written against Apple GPU timings, and the hard GPU limits of ADR 0019 are what keeps
  a slow GPU from stalling a Mac.
- A host cannot show the managed storage path or an Intel or AMD GPU. Those need a tester.

## Verification

On 2026-10-01, M2 Pro, macOS 27.0, Rosetta present:

- `PS_PROFILE=strict ./tools/psdev verify` (arm64): 11 of 11 suites and the repository
  check. `PS_PROFILE=x86_64 ./tools/psdev verify`: the same 11 of 11 as x86_64 binaries.
  That run found a test (`prismshade_lut`) that held only when the build directory had no
  `x` in its name; it was fixed and fails with the lock removed.
- `prismshade_effect_check`, `prismshade_fx_runtime_check` (185 checks), `prismshade_export_check`
  and `prismshade_recorder_check` pass as x86_64 on the Apple GPU. The export check's clock
  view shows up to 2.0 grey levels of video error as x86_64 and 1.0 to 1.3 as arm64; the
  frames given to the encoder are bit-identical, and the x86_64 build allows 2.5. The
  cause was not isolated further than the encoder side of the x86_64 renderer.
- The launcher's 221 Rust tests pass compiled for `x86_64-apple-darwin` and run under
  Rosetta.
- The overlay preview host loaded the x86_64 runtime, installed all four hooks on the Apple
  GPU's command-buffer class, and drew the same Home page as arm64.
- `launcher stage` produced an x86_64 and arm64 runtime and renderer.

Not verified: any Intel or AMD GPU; Roblox's Intel build; the managed texture path (Apple
silicon does not offer managed storage, so it cannot run here); the recording refusal
(it needs a non-Apple GPU to trigger); the universal launcher bundle on an Intel Mac; the
scheduler gate against a real x86_64 `RobloxPlayer` (its test is a pure function on CPU
type values).
