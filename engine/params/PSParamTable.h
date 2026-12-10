#pragma once

#include "PSParamIndex.h"

// Name registry for the flat float view of PSParams. Configs are keyed by these
// names rather than by slot index, so a file written before a parameter existed
// still loads every parameter that does, and a file written after one was
// retired simply drops the key it no longer recognises.
//
// One row per float in PSParams, in declaration order. The static assert at the
// bottom fails the build when the two drift, which is the whole point: a new
// appended parameter cannot ship without a name.
//
// VOLATILE marks a slot the engine owns at runtime (time, measured depth range,
// the adapted exposure). Those are never written to a config and never reset by
// a load, so restoring a config cannot stamp stale runtime state over live
// measurements.

#define PS_PARAM_SAVED    0
#define PS_PARAM_VOLATILE 1

#define PS_PARAM_ROW(X, field)          X(#field, PS_PARAM_SLOT(field), PS_PARAM_SAVED)
#define PS_PARAM_ROW_VOLATILE(X, field) X(#field, PS_PARAM_SLOT(field), PS_PARAM_VOLATILE)
#define PS_PARAM_ROW_VEC(X, name, field, component) \
   X(name, PS_PARAM_SLOT(field) + (component), PS_PARAM_SAVED)
#define PS_PARAM_ROW_VEC_VOLATILE(X, name, field, component) \
   X(name, PS_PARAM_SLOT(field) + (component), PS_PARAM_VOLATILE)

#define PS_PARAM_TABLE(X) \
   PS_PARAM_ROW(X, exposure) \
   PS_PARAM_ROW(X, contrast) \
   PS_PARAM_ROW(X, saturation) \
   PS_PARAM_ROW(X, temperature) \
   PS_PARAM_ROW(X, tint) \
   PS_PARAM_ROW(X, vignette) \
   PS_PARAM_ROW(X, vignetteRadius) \
   PS_PARAM_ROW(X, sharpen) \
   PS_PARAM_ROW(X, grain) \
   PS_PARAM_ROW(X, chroma) \
   PS_PARAM_ROW(X, bloom) \
   PS_PARAM_ROW_VOLATILE(X, time) \
   PS_PARAM_ROW(X, tonemap) \
   PS_PARAM_ROW(X, enabled) \
   PS_PARAM_ROW_VOLATILE(X, sqrtEncoded) \
   PS_PARAM_ROW(X, lut) \
   PS_PARAM_ROW_VEC(X, "liftR", lift, 0) \
   PS_PARAM_ROW_VEC(X, "liftG", lift, 1) \
   PS_PARAM_ROW_VEC(X, "liftB", lift, 2) \
   PS_PARAM_ROW_VEC(X, "liftW", lift, 3) \
   PS_PARAM_ROW_VEC(X, "gammaR", gamma, 0) \
   PS_PARAM_ROW_VEC(X, "gammaG", gamma, 1) \
   PS_PARAM_ROW_VEC(X, "gammaB", gamma, 2) \
   PS_PARAM_ROW_VEC(X, "gammaW", gamma, 3) \
   PS_PARAM_ROW_VEC(X, "gainR", gain, 0) \
   PS_PARAM_ROW_VEC(X, "gainG", gain, 1) \
   PS_PARAM_ROW_VEC(X, "gainB", gain, 2) \
   PS_PARAM_ROW_VEC(X, "gainW", gain, 3) \
   PS_PARAM_ROW(X, bloomThreshold) \
   PS_PARAM_ROW(X, bloomIntensity) \
   PS_PARAM_ROW(X, godrays) \
   PS_PARAM_ROW(X, ssaoIntensity) \
   PS_PARAM_ROW(X, ssaoRadius) \
   PS_PARAM_ROW(X, dofFocus) \
   PS_PARAM_ROW(X, dofRange) \
   PS_PARAM_ROW(X, dofStrength) \
   PS_PARAM_ROW_VOLATILE(X, depthValid) \
   PS_PARAM_ROW_VOLATILE(X, depthNear) \
   PS_PARAM_ROW_VOLATILE(X, depthFar) \
   PS_PARAM_ROW_VOLATILE(X, reserved0) \
   PS_PARAM_ROW(X, aoEnabled) \
   PS_PARAM_ROW(X, aoAmount) \
   PS_PARAM_ROW(X, aoRadius) \
   PS_PARAM_ROW(X, aoSamples) \
   PS_PARAM_ROW(X, aoNormalBias) \
   PS_PARAM_ROW(X, aoPower) \
   PS_PARAM_ROW(X, aoThickness) \
   PS_PARAM_ROW(X, aoFadeStart) \
   PS_PARAM_ROW(X, aoFadeEnd) \
   PS_PARAM_ROW(X, aoBlendMode) \
   PS_PARAM_ROW(X, aoDebugView) \
   PS_PARAM_ROW(X, aoRenderScale) \
   PS_PARAM_ROW(X, aoBlurRadius) \
   PS_PARAM_ROW(X, aoBlurSharpness) \
   PS_PARAM_ROW(X, aoFov) \
   PS_PARAM_ROW(X, aoMultiBounce) \
   PS_PARAM_ROW(X, ilEnabled) \
   PS_PARAM_ROW(X, ilAmount) \
   PS_PARAM_ROW(X, ilSaturation) \
   PS_PARAM_ROW(X, ilFalloff) \
   PS_PARAM_ROW(X, ssrEnabled) \
   PS_PARAM_ROW(X, ssrIntensity) \
   PS_PARAM_ROW(X, ssrSteps) \
   PS_PARAM_ROW(X, ssrDistance) \
   PS_PARAM_ROW(X, ssrThickness) \
   PS_PARAM_ROW(X, ssrRoughness) \
   PS_PARAM_ROW(X, ssrFresnel) \
   PS_PARAM_ROW(X, ssrFloorBias) \
   PS_PARAM_ROW(X, ssrGlossLuma) \
   PS_PARAM_ROW(X, ssrGlossThresh) \
   PS_PARAM_ROW(X, ssrEdgeFade) \
   PS_PARAM_ROW(X, ssrDepthFade) \
   PS_PARAM_ROW(X, ssrRenderScale) \
   PS_PARAM_ROW(X, ssrDebugView) \
   PS_PARAM_ROW(X, ssrSkyMask) \
   PS_PARAM_ROW(X, ssrJitter) \
   PS_PARAM_ROW(X, ssrRefineSteps) \
   PS_PARAM_ROW(X, ssrTint) \
   PS_PARAM_ROW(X, ssrSaturation) \
   PS_PARAM_ROW(X, ssrPreset) \
   PS_PARAM_ROW(X, aeEnabled) \
   PS_PARAM_ROW(X, aeTargetLuma) \
   PS_PARAM_ROW(X, aeSpeedUp) \
   PS_PARAM_ROW(X, aeSpeedDown) \
   PS_PARAM_ROW(X, aeMinEV) \
   PS_PARAM_ROW(X, aeMaxEV) \
   PS_PARAM_ROW(X, aeCompensation) \
   PS_PARAM_ROW(X, aeMeterMode) \
   PS_PARAM_ROW_VOLATILE(X, aeCurrentEV) \
   PS_PARAM_ROW(X, aeDebugView) \
   PS_PARAM_ROW(X, aeLumFloor) \
   PS_PARAM_ROW(X, aeLumCeil) \
   PS_PARAM_ROW(X, giEnabled) \
   PS_PARAM_ROW(X, giAmount) \
   PS_PARAM_ROW(X, giRadius) \
   PS_PARAM_ROW(X, giSamples) \
   PS_PARAM_ROW(X, giFalloff) \
   PS_PARAM_ROW(X, giSaturation) \
   PS_PARAM_ROW(X, giSkyAmount) \
   PS_PARAM_ROW(X, giAlbedoTint) \
   PS_PARAM_ROW(X, giAoWeight) \
   PS_PARAM_ROW(X, giFadeStart) \
   PS_PARAM_ROW(X, giFadeEnd) \
   PS_PARAM_ROW(X, giRenderScale) \
   PS_PARAM_ROW(X, giBlurRadius) \
   PS_PARAM_ROW(X, giBlurSharp) \
   PS_PARAM_ROW(X, giThickness) \
   PS_PARAM_ROW(X, giPower) \
   PS_PARAM_ROW(X, giDebugView) \
   PS_PARAM_ROW(X, giRings) \
   PS_PARAM_ROW(X, giLumaProtect) \
   PS_PARAM_ROW_VOLATILE(X, giReserved) \
   PS_PARAM_ROW(X, lutMix) \
   PS_PARAM_ROW(X, lutStage) \
   PS_PARAM_ROW(X, lutPreserveLuma) \
   PS_PARAM_ROW(X, lutHighlightProtect) \
   PS_PARAM_ROW(X, lutShadowProtect) \
   PS_PARAM_ROW(X, lutBlend) \
   PS_PARAM_ROW(X, lutDebugView) \
   PS_PARAM_ROW(X, lutSplitPos) \
   PS_PARAM_ROW(X, lutShaperMin) \
   PS_PARAM_ROW(X, lutShaperMax) \
   PS_PARAM_ROW(X, lutSaturation) \
   PS_PARAM_ROW(X, lutHotReload) \
   PS_PARAM_ROW_VOLATILE(X, lutSizeA) \
   PS_PARAM_ROW_VOLATILE(X, lutSizeB) \
   PS_PARAM_ROW_VOLATILE(X, lutState) \
   PS_PARAM_ROW_VOLATILE(X, lutReserved) \
   PS_PARAM_ROW(X, sharpEnabled) \
   PS_PARAM_ROW(X, sharpAmount) \
   PS_PARAM_ROW(X, sharpRadius) \
   PS_PARAM_ROW(X, sharpMode) \
   PS_PARAM_ROW(X, sharpContrastAdapt) \
   PS_PARAM_ROW(X, sharpThreshold) \
   PS_PARAM_ROW(X, sharpOvershoot) \
   PS_PARAM_ROW(X, sharpDetailBias) \
   PS_PARAM_ROW(X, sharpBlendMode) \
   PS_PARAM_ROW(X, sharpLumaOnly) \
   PS_PARAM_ROW(X, sharpHighlightProtect) \
   PS_PARAM_ROW(X, sharpShadowProtect) \
   PS_PARAM_ROW(X, sharpSkyMask) \
   PS_PARAM_ROW(X, sharpDepthStart) \
   PS_PARAM_ROW(X, sharpDepthEnd) \
   PS_PARAM_ROW(X, sharpDepthBoost) \
   PS_PARAM_ROW(X, clarityAmount) \
   PS_PARAM_ROW(X, clarityRadius) \
   PS_PARAM_ROW(X, clarityMidtone) \
   PS_PARAM_ROW(X, clarityScale) \
   PS_PARAM_ROW(X, sharpDebugView) \
   PS_PARAM_ROW(X, sharpSplitPos) \
   PS_PARAM_ROW(X, sharpPreset) \
   PS_PARAM_ROW_VOLATILE(X, sharpReserved) \
   PS_PARAM_ROW(X, cgEnabled) \
   PS_PARAM_ROW(X, cgPreset) \
   PS_PARAM_ROW(X, cgSplitView) \
   PS_PARAM_ROW(X, cgSplitPos) \
   PS_PARAM_ROW(X, cgTempK) \
   PS_PARAM_ROW(X, cgTintDuv) \
   PS_PARAM_ROW(X, cgWbStrength) \
   PS_PARAM_ROW(X, cgWbMode) \
   PS_PARAM_ROW(X, cgOffsetR) \
   PS_PARAM_ROW(X, cgOffsetG) \
   PS_PARAM_ROW(X, cgOffsetB) \
   PS_PARAM_ROW(X, cgOffsetMaster) \
   PS_PARAM_ROW(X, cgWheelMode) \
   PS_PARAM_ROW(X, cgWheelStrength) \
   PS_PARAM_ROW(X, cgRangeShadow) \
   PS_PARAM_ROW(X, cgRangeHighlight) \
   PS_PARAM_ROW(X, cgContrast) \
   PS_PARAM_ROW(X, cgContrastPivot) \
   PS_PARAM_ROW(X, cgToe) \
   PS_PARAM_ROW(X, cgShoulder) \
   PS_PARAM_ROW(X, cgCurveMode) \
   PS_PARAM_ROW(X, cgHighlightRoll) \
   PS_PARAM_ROW(X, cgShadowLift) \
   PS_PARAM_ROW(X, cgFade) \
   PS_PARAM_ROW(X, cgVibrance) \
   PS_PARAM_ROW(X, cgSatShadows) \
   PS_PARAM_ROW(X, cgSatMidtones) \
   PS_PARAM_ROW(X, cgSatHighlights) \
   PS_PARAM_ROW(X, cgHueShiftRed) \
   PS_PARAM_ROW(X, cgHueShiftOrange) \
   PS_PARAM_ROW(X, cgHueShiftYellow) \
   PS_PARAM_ROW(X, cgHueShiftGreen) \
   PS_PARAM_ROW(X, cgHueShiftCyan) \
   PS_PARAM_ROW(X, cgHueShiftBlue) \
   PS_PARAM_ROW(X, cgHueShiftViolet) \
   PS_PARAM_ROW(X, cgHueShiftMagenta) \
   PS_PARAM_ROW(X, cgHueSatRed) \
   PS_PARAM_ROW(X, cgHueSatOrange) \
   PS_PARAM_ROW(X, cgHueSatYellow) \
   PS_PARAM_ROW(X, cgHueSatGreen) \
   PS_PARAM_ROW(X, cgHueSatCyan) \
   PS_PARAM_ROW(X, cgHueSatBlue) \
   PS_PARAM_ROW(X, cgHueSatViolet) \
   PS_PARAM_ROW(X, cgHueSatMagenta) \
   PS_PARAM_ROW(X, cgHueLumRed) \
   PS_PARAM_ROW(X, cgHueLumOrange) \
   PS_PARAM_ROW(X, cgHueLumYellow) \
   PS_PARAM_ROW(X, cgHueLumGreen) \
   PS_PARAM_ROW(X, cgHueLumCyan) \
   PS_PARAM_ROW(X, cgHueLumBlue) \
   PS_PARAM_ROW(X, cgHueLumViolet) \
   PS_PARAM_ROW(X, cgHueLumMagenta) \
   PS_PARAM_ROW(X, cgMixRR) \
   PS_PARAM_ROW(X, cgMixRG) \
   PS_PARAM_ROW(X, cgMixRB) \
   PS_PARAM_ROW(X, cgMixGR) \
   PS_PARAM_ROW(X, cgMixGG) \
   PS_PARAM_ROW(X, cgMixGB) \
   PS_PARAM_ROW(X, cgMixBR) \
   PS_PARAM_ROW(X, cgMixBG) \
   PS_PARAM_ROW(X, cgMixBB) \
   PS_PARAM_ROW(X, cgMixEnabled) \
   PS_PARAM_ROW(X, cgMono) \
   PS_PARAM_ROW(X, cgMixAmount) \
   PS_PARAM_ROW(X, cgSplitShadowR) \
   PS_PARAM_ROW(X, cgSplitShadowG) \
   PS_PARAM_ROW(X, cgSplitShadowB) \
   PS_PARAM_ROW(X, cgSplitBalance) \
   PS_PARAM_ROW(X, cgSplitHighR) \
   PS_PARAM_ROW(X, cgSplitHighG) \
   PS_PARAM_ROW(X, cgSplitHighB) \
   PS_PARAM_ROW(X, cgSplitStrength) \
   PS_PARAM_ROW(X, cgLevelsBlackIn) \
   PS_PARAM_ROW(X, cgLevelsWhiteIn) \
   PS_PARAM_ROW(X, cgLevelsBlackOut) \
   PS_PARAM_ROW(X, cgLevelsWhiteOut) \
   PS_PARAM_ROW(X, cgLevelsGamma) \
   PS_PARAM_ROW(X, cgAmount) \
   PS_PARAM_ROW(X, cgPreserveLuma) \
   PS_PARAM_ROW(X, cgDither) \
   PS_PARAM_ROW(X, cgGamutClip) \
   PS_PARAM_ROW(X, cgHueRestore) \
   PS_PARAM_ROW(X, cgHueShiftGlobal) \
   PS_PARAM_ROW(X, cgLogPivot) \
   PS_PARAM_ROW(X, cgScopeMode) \
   PS_PARAM_ROW(X, cgScopeSource) \
   PS_PARAM_ROW(X, cgDebugView) \
   PS_PARAM_ROW(X, cgIsolate) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow00", cgMatrixRow0, 0) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow01", cgMatrixRow0, 1) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow02", cgMatrixRow0, 2) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow03", cgMatrixRow0, 3) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow10", cgMatrixRow1, 0) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow11", cgMatrixRow1, 1) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow12", cgMatrixRow1, 2) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow13", cgMatrixRow1, 3) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow20", cgMatrixRow2, 0) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow21", cgMatrixRow2, 1) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow22", cgMatrixRow2, 2) \
   PS_PARAM_ROW_VEC_VOLATILE(X, "cgMatrixRow23", cgMatrixRow2, 3) \
   PS_PARAM_ROW_VOLATILE(X, cgFlags) \
   PS_PARAM_ROW_VOLATILE(X, cgLutDirty) \
   PS_PARAM_ROW_VOLATILE(X, cgScopeReady) \
   PS_PARAM_ROW_VOLATILE(X, cgPad) \
   PS_PARAM_ROW(X, dofEnabled) \
   PS_PARAM_ROW(X, dofAmount) \
   PS_PARAM_ROW(X, dofFocusMode) \
   PS_PARAM_ROW_VOLATILE(X, dofCurrentFocus) \
   PS_PARAM_ROW(X, dofFocusDistance) \
   PS_PARAM_ROW(X, dofFocusRange) \
   PS_PARAM_ROW(X, dofNearTransition) \
   PS_PARAM_ROW(X, dofFarTransition) \
   PS_PARAM_ROW(X, dofNearBlur) \
   PS_PARAM_ROW(X, dofFarBlur) \
   PS_PARAM_ROW(X, dofMaxCoC) \
   PS_PARAM_ROW(X, dofNearFill) \
   PS_PARAM_ROW(X, dofPhysical) \
   PS_PARAM_ROW(X, dofFocalLength) \
   PS_PARAM_ROW(X, dofAperture) \
   PS_PARAM_ROW(X, dofSensorSize) \
   PS_PARAM_ROW(X, dofBladeCount) \
   PS_PARAM_ROW(X, dofBladeRotation) \
   PS_PARAM_ROW(X, dofBladeCurvature) \
   PS_PARAM_ROW(X, dofCatEye) \
   PS_PARAM_ROW(X, dofBokehBoost) \
   PS_PARAM_ROW(X, dofBokehThreshold) \
   PS_PARAM_ROW(X, dofFringe) \
   PS_PARAM_ROW(X, dofAnamorphic) \
   PS_PARAM_ROW(X, dofAutoSpeed) \
   PS_PARAM_ROW(X, dofFocusMin) \
   PS_PARAM_ROW(X, dofFocusMax) \
   PS_PARAM_ROW(X, dofAutoBias) \
   PS_PARAM_ROW(X, dofSamples) \
   PS_PARAM_ROW(X, dofRings) \
   PS_PARAM_ROW(X, dofRenderScale) \
   PS_PARAM_ROW(X, dofDebugView) \
   PS_PARAM_ROW(X, dofFocusPointX) \
   PS_PARAM_ROW(X, dofFocusPointY) \
   PS_PARAM_ROW_VOLATILE(X, dofMeasuredFocus) \
   PS_PARAM_ROW_VOLATILE(X, dofReserved) \
   PS_PARAM_ROW(X, ssrTemporalEnabled) \
   PS_PARAM_ROW(X, ssrHistoryWeight) \
   PS_PARAM_ROW(X, ssrDepthReject) \
   PS_PARAM_ROW(X, ssrClampSize) \
   PS_PARAM_ROW(X, ssrJitterFrames) \
   PS_PARAM_ROW(X, ssrVarianceBlur) \
   PS_PARAM_ROW_VOLATILE(X, ssrFrameIndex) \
   PS_PARAM_ROW_VOLATILE(X, ssrTemporalPad) \
   PS_PARAM_ROW(X, ssrTraversalMode) \
   PS_PARAM_ROW(X, ssrMostDetailedMip) \
   PS_PARAM_ROW(X, ssrMissFade) \
   PS_PARAM_ROW(X, ssrThicknessSlope) \
   PS_PARAM_ROW(X, ssrThicknessMax) \
   PS_PARAM_ROW(X, ssrOriginBiasBase) \
   PS_PARAM_ROW(X, ssrOriginBiasScale) \
   PS_PARAM_ROW(X, ssrHitConfidenceFloor) \
   PS_PARAM_ROW(X, ssrRadianceReject) \
   PS_PARAM_ROW(X, ssrNormalReject) \
   PS_PARAM_ROW(X, ssrHitDepthReject) \
   PS_PARAM_ROW(X, ssrReactiveStrength) \
   PS_PARAM_ROW(X, ssrHistoryFrames) \
   PS_PARAM_ROW(X, ssrSpatialStrength) \
   PS_PARAM_ROW(X, ssrFireflyClamp) \
   PS_PARAM_ROW(X, ssrDenoiseDepth) \
   PS_PARAM_ROW(X, ssrDenoiseNormal) \
   PS_PARAM_ROW(X, ssrFloorThreshold) \
   PS_PARAM_ROW(X, ssrFloorSoftness) \
   PS_PARAM_ROW(X, ssrGlossSoftness) \
   PS_PARAM_ROW(X, flareEnabled) \
   PS_PARAM_ROW(X, flareIntensity) \
   PS_PARAM_ROW(X, flareThreshold) \
   PS_PARAM_ROW(X, flareClampMax) \
   PS_PARAM_ROW(X, flareSaturation) \
   PS_PARAM_ROW(X, flareRenderScale) \
   PS_PARAM_ROW(X, flareStage) \
   PS_PARAM_ROW(X, flareDebugView) \
   PS_PARAM_ROW(X, flareTemporal) \
   PS_PARAM_ROW_VOLATILE(X, flareFrameToken) \
   PS_PARAM_ROW(X, flareEdgeFade) \
   PS_PARAM_ROW(X, flareSplitPos) \
   PS_PARAM_ROW(X, flareDepthMask) \
   PS_PARAM_ROW(X, flareSkyMask) \
   PS_PARAM_ROW(X, flareDepthFade) \
   PS_PARAM_ROW(X, flareLocalization) \
   PS_PARAM_ROW(X, streakEnabled) \
   PS_PARAM_ROW(X, streakAmount) \
   PS_PARAM_ROW(X, streakLength) \
   PS_PARAM_ROW(X, streakBlades) \
   PS_PARAM_ROW(X, streakAngle) \
   PS_PARAM_ROW(X, streakSkew) \
   PS_PARAM_ROW(X, streakAttenuation) \
   PS_PARAM_ROW(X, streakQuality) \
   PS_PARAM_ROW(X, streakColorR) \
   PS_PARAM_ROW(X, streakColorG) \
   PS_PARAM_ROW(X, streakColorB) \
   PS_PARAM_ROW(X, streakDispersion) \
   PS_PARAM_ROW(X, streakSymmetry) \
   PS_PARAM_ROW(X, streakSoftness) \
   PS_PARAM_ROW(X, streakCurve) \
   PS_PARAM_ROW(X, streakAspect) \
   PS_PARAM_ROW(X, ghostEnabled) \
   PS_PARAM_ROW(X, ghostAmount) \
   PS_PARAM_ROW(X, ghostCount) \
   PS_PARAM_ROW(X, ghostDispersal) \
   PS_PARAM_ROW(X, ghostSize) \
   PS_PARAM_ROW(X, ghostSizeFalloff) \
   PS_PARAM_ROW(X, ghostSoftness) \
   PS_PARAM_ROW(X, ghostDistortion) \
   PS_PARAM_ROW(X, ghostCA) \
   PS_PARAM_ROW(X, ghostTintInR) \
   PS_PARAM_ROW(X, ghostTintInG) \
   PS_PARAM_ROW(X, ghostTintInB) \
   PS_PARAM_ROW(X, ghostTintOutR) \
   PS_PARAM_ROW(X, ghostTintOutG) \
   PS_PARAM_ROW(X, ghostTintOutB) \
   PS_PARAM_ROW(X, ghostBlades) \
   PS_PARAM_ROW(X, haloEnabled) \
   PS_PARAM_ROW(X, haloAmount) \
   PS_PARAM_ROW(X, haloRadius) \
   PS_PARAM_ROW(X, haloThickness) \
   PS_PARAM_ROW(X, haloCA) \
   PS_PARAM_ROW(X, haloDistortion) \
   PS_PARAM_ROW(X, haloSoftness) \
   PS_PARAM_ROW(X, haloTintShift) \
   PS_PARAM_ROW(X, dirtEnabled) \
   PS_PARAM_ROW(X, dirtAmount) \
   PS_PARAM_ROW(X, dirtScale) \
   PS_PARAM_ROW(X, dirtContrast) \
   PS_PARAM_ROW(X, dirtBlendMode) \
   PS_PARAM_ROW(X, dirtSource) \
   PS_PARAM_ROW(X, dirtRotation) \
   PS_PARAM_ROW(X, dirtSoftness) \
   PS_PARAM_ROW(X, debandEnabled) \
   PS_PARAM_ROW(X, debandStrength) \
   PS_PARAM_ROW(X, debandRange) \
   PS_PARAM_ROW(X, debandIterations) \
   PS_PARAM_ROW(X, debandThresholdY) \
   PS_PARAM_ROW(X, debandThresholdC) \
   PS_PARAM_ROW(X, debandSampleMode) \
   PS_PARAM_ROW(X, debandGradientGuard) \
   PS_PARAM_ROW(X, debandDitherMode) \
   PS_PARAM_ROW(X, debandDitherAmount) \
   PS_PARAM_ROW(X, debandAnimate) \
   PS_PARAM_ROW(X, debandPrefilter) \
   PS_PARAM_ROW(X, debandSkyBoost) \
   PS_PARAM_ROW(X, debandShadowBoost) \
   PS_PARAM_ROW(X, debandHighlightProtect) \
   PS_PARAM_ROW(X, debandDepthFade) \
   PS_PARAM_ROW(X, debandMaxDelta) \
   PS_PARAM_ROW(X, debandDebugView) \
   PS_PARAM_ROW(X, debandSplitPos) \
   PS_PARAM_ROW(X, debandPreset) \
   PS_PARAM_ROW(X, rimEnabled) \
   PS_PARAM_ROW(X, rimIntensity) \
   PS_PARAM_ROW(X, rimMode) \
   PS_PARAM_ROW(X, rimPower) \
   PS_PARAM_ROW(X, rimWidth) \
   PS_PARAM_ROW(X, rimSoftness) \
   PS_PARAM_ROW(X, rimThreshold) \
   PS_PARAM_ROW(X, rimTaps) \
   PS_PARAM_ROW(X, rimColorR) \
   PS_PARAM_ROW(X, rimColorG) \
   PS_PARAM_ROW(X, rimColorB) \
   PS_PARAM_ROW(X, rimBlendMode) \
   PS_PARAM_ROW(X, rimLightAzimuth) \
   PS_PARAM_ROW(X, rimLightElevation) \
   PS_PARAM_ROW(X, rimDirectionality) \
   PS_PARAM_ROW(X, rimWrap) \
   PS_PARAM_ROW(X, rimFadeStart) \
   PS_PARAM_ROW(X, rimFadeEnd) \
   PS_PARAM_ROW(X, rimNearFade) \
   PS_PARAM_ROW(X, rimPerspective) \
   PS_PARAM_ROW(X, rimEnvTint) \
   PS_PARAM_ROW(X, rimHighlightProtect) \
   PS_PARAM_ROW(X, rimShadowMask) \
   PS_PARAM_ROW(X, rimDebugView) \
   PS_PARAM_ROW(X, rimSplitPos) \
   PS_PARAM_ROW(X, rimDither) \
   PS_PARAM_ROW(X, rimEdgeBias) \
   PS_PARAM_ROW(X, rimContourMix) \
   PS_PARAM_ROW(X, godrayIntensity) \
   PS_PARAM_ROW(X, godrayThreshold) \
   PS_PARAM_ROW(X, godrayDensity) \
   PS_PARAM_ROW(X, godrayDecay) \
   PS_PARAM_ROW(X, godrayWeight) \
   PS_PARAM_ROW(X, godrayExposure) \
   PS_PARAM_ROW(X, godraySamples) \
   PS_PARAM_ROW(X, godrayLength) \
   PS_PARAM_ROW(X, godrayRenderScale) \
   PS_PARAM_ROW(X, godrayQuality) \
   PS_PARAM_ROW(X, godrayMipBias) \
   PS_PARAM_ROW(X, godrayDebugView) \
   PS_PARAM_ROW(X, godraySourceMode) \
   PS_PARAM_ROW(X, godrayAnchorX) \
   PS_PARAM_ROW(X, godrayAnchorY) \
   PS_PARAM_ROW(X, godrayTrackSpeed) \
   PS_PARAM_ROW_VOLATILE(X, godrayCurrentX) \
   PS_PARAM_ROW_VOLATILE(X, godrayCurrentY) \
   PS_PARAM_ROW_VOLATILE(X, godrayCurrentConf) \
   PS_PARAM_ROW_VOLATILE(X, godrayFrameToken) \
   PS_PARAM_ROW(X, godrayTintR) \
   PS_PARAM_ROW(X, godrayTintG) \
   PS_PARAM_ROW(X, godrayTintB) \
   PS_PARAM_ROW(X, godraySaturation) \
   PS_PARAM_ROW(X, godrayBlendMode) \
   PS_PARAM_ROW(X, godrayDispersion) \
   PS_PARAM_ROW(X, godrayEdgeFade) \
   PS_PARAM_ROW(X, godraySkyOnly) \
   PS_PARAM_ROW(X, godrayTemporal) \
   PS_PARAM_ROW(X, godrayHistory) \
   PS_PARAM_ROW(X, godrayJitter) \
   PS_PARAM_ROW(X, godrayDenoise) \
   PS_PARAM_ROW(X, godrayDepthClamp) \
   PS_PARAM_ROW(X, godrayDofFade) \
   PS_PARAM_ROW(X, godrayMaskSoftness) \
   PS_PARAM_ROW(X, godrayDiscBoost) \
   PS_PARAM_ROW(X, godrayAnamorphic) \
   PS_PARAM_ROW(X, godrayShimmerGuard) \
   PS_PARAM_ROW(X, godrayMinConfidence) \
   PS_PARAM_ROW(X, godrayFalloff) \
   PS_PARAM_ROW(X, godrayPreset) \
   PS_PARAM_ROW(X, godraySplitPos) \
   PS_PARAM_ROW(X, godrayDustAmount) \
   PS_PARAM_ROW(X, godrayDustScale) \
   PS_PARAM_ROW(X, ssrHoleFill) \
   PS_PARAM_ROW(X, ssrHoleRadius) \
   PS_PARAM_ROW(X, ssrContactHardening) \
   PS_PARAM_ROW(X, ssrContactFalloff) \
   PS_PARAM_ROW(X, rtMode) \
   PS_PARAM_ROW(X, rtMaxDistance) \
   PS_PARAM_ROW(X, rtLighting) \
   PS_PARAM_ROW(X, rtDebugView) \
   PS_PARAM_ROW(X, rtSurfaces) \
   PS_PARAM_ROW(X, rtResolution) \
   PS_PARAM_ROW(X, rtVisibleTolerance) \
   PS_PARAM_ROW(X, rtGhostFilter) \
   PS_PARAM_ROW(X, neuralEnabled) \
   PS_PARAM_ROW(X, neuralStrength) \
   PS_PARAM_ROW(X, neuralRenderScale) \
   PS_PARAM_ROW(X, neuralAdaptive) \
   PS_PARAM_ROW(X, neuralFrequency) \
   PS_PARAM_ROW(X, neuralTemporal) \
   PS_PARAM_ROW(X, neuralHistoryWeight) \
   PS_PARAM_ROW(X, neuralStrictRange) \
   PS_PARAM_ROW(X, neuralDebugView) \
   PS_PARAM_ROW(X, neuralRoughness) \
   PS_PARAM_ROW(X, neuralMetallic) \
   PS_PARAM_ROW(X, neuralMaxCorrection) \
   PS_PARAM_ROW_VOLATILE(X, neuralReserved0) \
   PS_PARAM_ROW_VOLATILE(X, neuralReserved1) \
   PS_PARAM_ROW_VOLATILE(X, neuralReserved2) \
   PS_PARAM_ROW_VOLATILE(X, neuralReserved3)

#define PS_PARAM_COUNT_ROW(name, slot, flags) + 1

#define PS_PARAM_TABLE_COUNT (0 PS_PARAM_TABLE(PS_PARAM_COUNT_ROW))

#ifdef __cplusplus
static_assert(PS_PARAM_TABLE_COUNT == (int)(sizeof(PSParams) / sizeof(float)),
              "every float in PSParams needs a row in PS_PARAM_TABLE so configs can name it");
#else
_Static_assert(PS_PARAM_TABLE_COUNT == (int)(sizeof(PSParams) / sizeof(float)),
               "every float in PSParams needs a row in PS_PARAM_TABLE so configs can name it");
#endif
