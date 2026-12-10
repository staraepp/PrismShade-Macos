# Neural lighting model card

## Scope

This is an original 16 -> 64 -> 64 -> 3 residual MLP trained by the standalone
`neural-rendering` lab on one fixed procedural world. It approximates the difference between that
world's cheap direct-light baseline and its richer analytic/ray-traced illumination. It is not a
general Roblox relighter, a semantic scene-understanding system, or an NVIDIA/DLSS component.

The checkpoint uses a deterministic random paired-sample holdout. Separate camera orbits and
elevations of the same world were also measured; unseen geometry, materials and lighting were not.
The model card and metrics do not establish arbitrary-scene or arbitrary-camera quality.

## Provenance

- Source: original procedural fixed-scene renderer generated in the owning workspace.
- External assets: none.
- External weights: none.
- Training steps: 18,000.
- Training samples: 820,020.
- Validation samples: 32,768.
- Dataset summary: [model/dataset.json](model/dataset.json).
- Held-out camera-scope metrics: [model/heldout-metrics.json](model/heldout-metrics.json).
- Full architecture, operator, provenance and limitation manifest: [model/model.json](model/model.json).

The authoritative FP32 checkpoint is [model/model.bin](model/model.bin), SHA-256:

```text
3cdb2030d6c9b7f09484a8e01f79dac43e2130f743cd0ec66068c006093f407b
```

`generate_weights.py` validates the manifest and converts the 5,443 FP32 parameters to the 10,886
FP16 weight bytes consumed by Metal. The packed SHA-256 is:

```text
f85e47d3a66f847d48c9f7e3d95d3fe4863d80ab8a78988de21e50a8b1230ed9
```

## Feature contract

The Metal prepare kernel must preserve the trained order and normalization:

1. Absolute world X, Y and Z divided by 6.
2. World normal X, Y and Z.
3. Surface-to-camera direction X, Y and Z.
4. Albedo R, G and B.
5. Roughness.
6. Metallic.
7. Hard-shadow visibility.
8. N dot L.

PrismShade reconstructs the first nine values from resolved color, reversed-Z depth and the measured
camera. It estimates albedo and N dot L with the training scene's fixed light at `(-3, 6, 3)`. AO
visibility is only an approximation of hard-shadow visibility and is used when the separate
Occlusion effect is active; otherwise visibility is assumed to be one. Roughness and metallic are
global user-visible assumptions, not per-pixel Roblox measurements.

Strict mode rejects reconstructed values outside the trained numeric ranges. It cannot detect an
unsupported place, character, transparent material or missing off-screen caster. The composite also
clamps the final signed correction independently. Metric reconstruction depends on `depthFar`, and
Roblox's far plane is unmeasured; a consistently wrong far plane scales every absolute position
feature without necessarily triggering the range gate.

## Runtime and verification

`PSNeuralEffect.mm` owns the optional Metal lifecycle. Feature preparation, mixed-precision
inference and optional temporal stabilization run in one compute encoder. Temporal history uses the
last inference camera and positive linear view depth; camera cuts, resize, invalid depth and stale
completions reset it. Completed grade command-buffer GPU time adapts resolution first and stationary
cadence second; neural compute time is logged separately. The result is cached once per present token
and applied after GI and before SSR/rim.

A 2026-11-26 live smoke test loaded and timed the checkpoint on the strict build, but the observed
Baseplate/loading views were outside the absolute trained world bounds, so strict mode rejected
every pixel. The native path and range gate were verified; no accepted-pixel visual result or
playable-scene performance claim was obtained.

`tests/render/PSNeuralCheck.mm` exercises the real shader library and embedded checkpoint. It
compares all 4,096 reference samples against the trained CPU output, requiring maximum error below
`0.01` and MSE below `0.000001`. It also requires a finite nonzero correction, a changed composite,
sky preservation, disabled/invalid-camera bypass, strict range separation, moving-camera temporal
history, frequency 2/3 cadence, repeated-token caching, half-resolution inference and binary strict
composite coverage. The feature fixture SHA-256 is
`1064e323824a79eb6ceb7357c625dbabd1dec34f14c47f4ee8ffee2487500ec3`; the reference fixture SHA-256
is `173155382b4a27c2949a768e9ac9fb197cc3864818f2d04a110ec00680a48f8e`. These are host controls,
not live Roblox quality evidence.

See [ADR 0069](../../docs/adr/0069-neural-lighting-is-an-optional-range-gated-metal-effect.md) for the
integration decision and [OPERATIONS](../../docs/OPERATIONS.md#experimental-neural-lighting) for
launch probes and the remaining live-client gate.
