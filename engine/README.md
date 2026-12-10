# Shade Engine developer map

The Shade Engine is PrismShade's injected half. It hooks Roblox's Metal command path,
classifies the resolved 3D scene, and grades that scene immediately before Roblox's UI/FX
composite reads it.

Use `docs/ARCHITECTURE.md` for the system design, `docs/PLAYBOOK.md` for measured runtime
invariants, and `docs/OPERATIONS.md` for build, signing, launch, and verification.

## Modules

```text
engine/api/                 seven-symbol generic exported API
engine/runtime/             ps_runtime_start, the stable loader-independent entry
engine/loaders/             in-process loader entries selected by CMake PS_LOADER
engine/hooking/             AGX discovery, layer/drawable/encoder interception, frames
engine/hooks/scheduler/     pure ARM64 scheduler signature matching and decoding
engine/scenedetect/         pure signature predicate plus Metal descriptor adapter
engine/params/              append-only layout, defaults, environment, and synchronized store
engine/config/              named configuration persistence and strict value parsing
engine/lut/                 async catalog/GPU publication plus cube/grid parsers
engine/render/              pipeline set, fullscreen encoder, and target allocation
engine/neural/              embedded trained checkpoint, Metal inference, temporal/adaptive policy
engine/effects/             feature-owned effect lifecycles and pure color resolution
engine/renderpass/          explicit remaining effect coordinator and stable render facade
engine/shader/              modular Metal sources and shared composite binding constants
engine/recording/           recording folder format for the clip editor
```

## Public capability API

`engine/api/PSEngine.h` intentionally exposes no named feature:

```c
void ps_engine_set_enabled(int enabled);
int ps_engine_is_enabled(void);
void ps_engine_set_bypass(int bypass);
int ps_engine_param_count(void);
float ps_engine_get_param(int index);
void ps_engine_set_param(int index, float value);
int ps_engine_set_params(const int *indices, const float *values, int count);
```

Feature panels bind through indices from `engine/params/PSParamIndex.h`. They do not access
the live parameter store. Batch writes validate the full transaction before publishing it.

The dylib exports only these seven symbols. Internal implementation visibility is hidden.

## Parameter contract

`engine/params/PSParams.h` is a 504-float, 2,016-byte append-only ABI. Existing fields may
not be reordered, inserted between, removed, or retyped. New fields append at the end.

When appending a parameter:

1. Append it to `PSParams.h`.
2. Append the identical field to the `PSParams` mirror in
   `engine/shader/PSShaderContract.metal`.
3. Add its stable config row to `PSParamTable.h`.
4. Add any slot alias required by UI code to `PSParamIndex.h`.
5. Define its finite default in `PSParamDefaults.mm`.
6. Update the frozen default hash only after reviewing the intended default change.
7. Run `PS_PROFILE=strict ./tools/psdev verify`.

The contract test enforces size, row coverage, unique slots, finite defaults, and the default
byte image. The shader contract verifier compares the expanded CPU and Metal layouts
field-for-field.

Fog is deliberately absent and must not be introduced.

## Rendering

`engine/renderpass/PSRenderPass.mm` owns explicit pass order. Shared mechanics live under
`engine/render/`; AO, GI, DoF, autofocus, exposure, and color resolution already own their
state under `engine/effects/`. The optional trained lighting pass owns its checkpoint, targets,
history and adaptive policy under `engine/neural/`.

The established order remains:

```text
scene source and meters
   -> bloom and screen-space effects
   -> lighting/composite/creative grade
   -> optional sharpen and clarity handoff
   -> optional deband terminal write
   -> scene
```

Do not replace this with a dynamic graph. Temporal effects advance once per present and
reuse their output across repeated matches of the scene signature.

The active Metal device is explicit. Device replacement resets pipelines, targets,
histories, readback rings, and counters before rebuilding.

## Shaders and bindings

`engine/shader/shade.metal` is only the composition root. Effect and shared shader code
lives in the adjacent `PS*.metal` modules. CMake tracks every module/header, compiles an
offline metallib, and embeds the binary under `out/<profile>/generated/`.

`engine/shader/PSCompositeBindings.h` names all 18 composite textures and is included by
both CPU and Metal. `tools/verify_shader_contract.py` rejects missing, duplicate, reordered,
or unregistered bindings and entry points.

## Configuration and LUTs

Configurations are flat named snapshots under
`~/Library/Application Support/PrismShade/configs/`. Loads begin from defaults, apply known
saved keys, ignore unknown keys, preserve volatile runtime slots, and publish atomically.

LUT parsing and preview construction run away from the render thread. Generation tokens
prevent stale async jobs from replacing a newer selection. GPU textures are scoped to the
active Metal device.

## UI integration

Feature controls live in `ui/panels/`; shared indexed widgets live in `ui/widgets/`.
`ui/PSOverlay.mm` owns only ImGui/Metal lifetime, the overlay window and tabs, the
Statistics page, and the OSD; pages live in `ui/pages/`. Renderer readouts use `engine/renderpass/PSRenderState.h`.

## Build and live verification

```bash
PS_PROFILE=strict ./tools/psdev verify
./tools/psdev run
```

The canonical run command defaults to the strict profile, signs its generated dylib, launches Roblox
through the selected loader (`build/loaders/README.md`), and requires both the load banner
naming that loader and the CAMetalLayer hook-install control. It also verifies sustained process identity and fails on
Metal validation errors. The banner and overlay footer carry the build version, Git
revision/dirty state, and profile.

An ordinary Roblox launch remains vanilla. Runtime conclusions require a positive control
from `/tmp/prismshade_scene.txt`, `/tmp/prismshade_rce.txt`, or a feature-specific diagnostic;
an empty error log alone is not evidence.
