# ADR 0069: Neural lighting is an optional range-gated Metal effect

Status: accepted

Date: 2026-11-26

## Context

The standalone neural-rendering lab trained an original 16->64->64->3 residual MLP to approximate a
procedural scene's soft shadows, ambient occlusion and broad reflections. PrismShade already has
the scene color, reversed-Z depth, AO visibility and a measured camera, but Roblox does not expose
the model's true roughness, metallic or shadow map. Applying the checkpoint as an authoritative
arbitrary-scene relighter would be unjustified.

## Decision

- Add an optional `Neural lighting` built-in effect, off by default. It reconstructs world position,
  normal and surface-to-camera direction from the current frame and measured camera, estimates
  albedo and N dot L from scene color, and uses AO visibility when the Occlusion effect is active.
  Roughness and metallic are explicit global assumptions. Without AO, visibility is assumed to be
  one. World position follows the checkpoint's absolute `world/6` normalization and its fixed
  procedural-scene light; neither is exposed as a user adjustment.
- Embed the exact trained checkpoint as a versioned model asset. A build-time generator validates
  the source hash and converts FP32 parameters to the FP16 buffer the Metal kernel consumes; the
  runtime verifies the packed hash before uploading weights.
- Run feature preparation, mixed-precision inference and optional temporal stabilization in one
  compute pass. The composite reads the signed correction through a dedicated binding and applies
  it after GI and before SSR/rim.
- Keep the existing append-only parameter ABI. The new controls cover strength, scale, adaptive
  quality, stationary frequency, temporal weight, strict range, debug views, maximum correction
  and the assumed roughness/metallic inputs.
- Request the measured camera while the effect is enabled. Without a valid camera, usable depth,
  pipelines or checkpoint, the effect produces no correction and the composite remains unchanged.
- Clamp features to the training ranges. Strict mode rejects pixels whose reconstructed position,
  estimated albedo or assumed material values fall outside the trained numeric ranges. It cannot
  identify semantically unsupported places or materials. The correction is bounded by a separate
  maximum.
- Temporal history stores the camera pose and positive linear view depth that produced the last
  inference. Reprojection compares previous view-space Z, not radial camera distance. Resolution
  changes, camera cuts, invalid depth and GPU errors reset history. Completed grade command-buffer GPU time
  drives the same bounded adaptive policy as the standalone demo; counter-sampled neural compute
   time is logged separately.
- Cache the correction per present token. The effect never changes render order, reversed-Z
  handling, MSAA resolve behavior or the terminal handoff.

## Consequences

- This is a real trained-model inference path, not a color-grade preset, but it remains a
  scene-specific approximation. The reconstructed Roblox inputs are estimates, not ground truth.
- Terrain, characters, transparent materials and unseen geometry are not magically understood by
  the network. Strict range checking and the correction ceiling limit unsupported output; they do
  not prove semantic correctness.
- Metric world reconstruction depends on `depthFar`, and Roblox's far plane has not been measured.
  A consistently wrong far plane scales every absolute position feature; strict range checking
  cannot detect that consistent error. Live camera/depth calibration is therefore a release gate.
- The model is small (5,443 parameters, 10,886 FP16 weight bytes), but the feature and temporal
  targets scale with the chosen render resolution. Adaptive mode lowers resolution or stationary
  frequency after repeated over-budget inferred frames.
- Debug views show the signed correction, a before/neural split, and accepted-pixel coverage. The
  `NEURAL` log records target size, frequency, valid/rejected/sky and rejection-reason counts, the
  camera and clip planes, neural and grade GPU time, and the model hash.
- Verification uses the real Metal kernels and embedded checkpoint: a synthetic frame must produce
  a finite nonzero correction, change the composite, preserve sky, bypass when disabled or without
  a camera, reject out-of-range pixels in strict mode, and retain history at a valid off-center
  reprojection. A first live smoke test loaded and timed the model but observed only views outside
  the trained absolute world bounds, so strict mode rejected every pixel. This is not a claim of
  Roblox visual quality; live-client evaluation in an aligned scene remains a separate gate.
