#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSParams.h"
#include "PSParamTable.h"
#include "PSEngine.h"
void ps_params_defaults(PSParams *out) {
   memset(out, 0, sizeof(*out));

   out->exposure = 0.0f;
   out->contrast = 1.0f;
   out->saturation = 1.0f;
   out->temperature = 0.0f;
   out->tint = 0.0f;
   out->vignette = 0.0f;
   out->vignetteRadius = 0.75f;
   out->sharpen = 0.0f;
   out->grain = 0.0f;
   out->chroma = 0.0f;
   out->bloom = 0.0f;
   out->tonemap = 0.0f;
   out->enabled = 1.0f;
   out->sqrtEncoded = 1.0f;
   out->lut = 0.0f;

   out->lift[0] = out->lift[1] = out->lift[2] = 0.0f;
   out->gamma[0] = out->gamma[1] = out->gamma[2] = 1.0f;
   out->gain[0] = out->gain[1] = out->gain[2] = 1.0f;

   out->bloomThreshold = 1.0f;
   out->bloomIntensity = 0.0f;
   out->godrays = 0.0f;

   out->ssaoIntensity = 0.0f;
   out->ssaoRadius = 0.006f;
   out->dofFocus = 40.0f;
   out->dofRange = 120.0f;

   out->dofStrength = 0.0f;
   out->depthValid = 0.0f;
   out->depthNear = 0.1f;
   out->depthFar = 3000.0f;

   out->reserved0 = 0.0f;

   out->aoEnabled = 0.0f;
   out->aoAmount = 1.0f;
   out->aoRadius = 2.5f;
   out->aoSamples = 16.0f;

   out->aoNormalBias = 0.15f;
   out->aoPower = 1.4f;
   out->aoThickness = 1.0f;
   out->aoFadeStart = 0.25f;

   out->aoFadeEnd = 0.7f;
   out->aoBlendMode = 1.0f;
   out->aoDebugView = 0.0f;
   out->aoRenderScale = 0.25f;

   out->aoBlurRadius = 2.0f;
   out->aoBlurSharpness = 1.0f;
   out->aoFov = 70.0f;
   out->aoMultiBounce = 1.0f;

   out->ilEnabled = 0.0f;
   out->ilAmount = 1.0f;
   out->ilSaturation = 1.2f;
   out->ilFalloff = 1.0f;

   out->ssrEnabled = 0.0f;
   out->ssrIntensity = 0.65f;
   out->ssrSteps = 40.0f;
   out->ssrDistance = 140.0f;

   out->ssrThickness = 0.65f;
   out->ssrRoughness = 0.30f;
   out->ssrFresnel = 1.0f;
   out->ssrFloorBias = 2.5f;

   out->ssrGlossLuma = 0.65f;
   out->ssrGlossThresh = 0.50f;
   out->ssrEdgeFade = 0.08f;
   out->ssrDepthFade = 0.75f;

   out->ssrRenderScale = 0.50f;
   out->ssrDebugView = 0.0f;
   out->ssrSkyMask = 1.0f;
   out->ssrJitter = 0.0f;

   out->ssrRefineSteps = 5.0f;
   out->ssrTint = 0.0f;
   out->ssrSaturation = 1.0f;
   out->ssrPreset = 0.0f;

   out->aeEnabled = 0.0f;
   out->aeTargetLuma = 0.18f;
   out->aeSpeedUp = 3.0f;
   out->aeSpeedDown = 1.0f;

   out->aeMinEV = -2.5f;
   out->aeMaxEV = 2.5f;
   out->aeCompensation = 0.0f;
   out->aeMeterMode = 1.0f;

   out->aeCurrentEV = 0.0f;
   out->aeDebugView = 0.0f;
   out->aeLumFloor = 0.001f;
   out->aeLumCeil = 8.0f;

   out->giEnabled = 0.0f;
   out->giAmount = 1.0f;
   out->giRadius = 24.0f;
   out->giSamples = 16.0f;

   out->giFalloff = 1.5f;
   out->giSaturation = 1.3f;
   out->giSkyAmount = 1.0f;
   out->giAlbedoTint = 0.35f;

   out->giAoWeight = 0.7f;
   out->giFadeStart = 0.25f;
   out->giFadeEnd = 0.7f;
   out->giRenderScale = 0.25f;

   out->giBlurRadius = 3.0f;
   out->giBlurSharp = 1.0f;
   out->giThickness = 1.0f;
   out->giPower = 1.0f;

   out->giDebugView = 0.0f;
   out->giRings = 3.0f;
   out->giLumaProtect = 0.6f;
   out->giReserved = 0.0f;

   out->lutMix = 1.0f;
   out->lutStage = 0.0f;
   out->lutPreserveLuma = 0.0f;
   out->lutHighlightProtect = 0.0f;

   out->lutShadowProtect = 0.0f;
   out->lutBlend = 0.0f;
   out->lutDebugView = 0.0f;
   out->lutSplitPos = 0.5f;

   out->lutShaperMin = -10.0f;
   out->lutShaperMax = 6.5f;
   out->lutSaturation = 1.0f;
   out->lutHotReload = 1.0f;

   out->lutSizeA = 0.0f;
   out->lutSizeB = 0.0f;
   out->lutState = 0.0f;
   out->lutReserved = 0.0f;

   out->sharpEnabled = 0.0f;
   out->sharpAmount = 0.5f;
   out->sharpRadius = 1.0f;
   out->sharpMode = 0.0f;

   out->sharpContrastAdapt = 0.5f;
   out->sharpThreshold = 0.02f;
   out->sharpOvershoot = 0.3f;
   out->sharpDetailBias = 0.5f;

   out->sharpBlendMode = 0.0f;
   out->sharpLumaOnly = 1.0f;
   out->sharpHighlightProtect = 0.5f;
   out->sharpShadowProtect = 0.3f;

   out->sharpSkyMask = 1.0f;
   out->sharpDepthStart = 0.0f;
   out->sharpDepthEnd = 1.0f;
   out->sharpDepthBoost = 0.0f;

   out->clarityAmount = 0.0f;
   out->clarityRadius = 3.0f;
   out->clarityMidtone = 0.5f;
   out->clarityScale = 0.25f;

   out->sharpDebugView = 0.0f;
   out->sharpSplitPos = 0.5f;
   out->sharpPreset = 0.0f;
   out->sharpReserved = 0.0f;

   out->cgEnabled = 0.0f;
   out->cgPreset = 0.0f;
   out->cgSplitView = 0.0f;
   out->cgSplitPos = 0.5f;

   out->cgTempK = 6500.0f;
   out->cgTintDuv = 0.0f;
   out->cgWbStrength = 1.0f;
   out->cgWbMode = 1.0f;

   out->cgOffsetR = 0.0f;
   out->cgOffsetG = 0.0f;
   out->cgOffsetB = 0.0f;
   out->cgOffsetMaster = 0.0f;

   out->cgWheelMode = 1.0f;
   out->cgWheelStrength = 1.0f;
   out->cgRangeShadow = 0.35f;
   out->cgRangeHighlight = 0.65f;

   out->cgContrast = 1.0f;
   out->cgContrastPivot = 0.18f;
   out->cgToe = 0.0f;
   out->cgShoulder = 0.0f;

   out->cgCurveMode = 1.0f;
   out->cgHighlightRoll = 0.0f;
   out->cgShadowLift = 0.0f;
   out->cgFade = 0.0f;

   out->cgVibrance = 0.0f;
   out->cgSatShadows = 1.0f;
   out->cgSatMidtones = 1.0f;
   out->cgSatHighlights = 1.0f;

   out->cgHueShiftRed = 0.0f;
   out->cgHueShiftOrange = 0.0f;
   out->cgHueShiftYellow = 0.0f;
   out->cgHueShiftGreen = 0.0f;

   out->cgHueShiftCyan = 0.0f;
   out->cgHueShiftBlue = 0.0f;
   out->cgHueShiftViolet = 0.0f;
   out->cgHueShiftMagenta = 0.0f;

   out->cgHueSatRed = 1.0f;
   out->cgHueSatOrange = 1.0f;
   out->cgHueSatYellow = 1.0f;
   out->cgHueSatGreen = 1.0f;

   out->cgHueSatCyan = 1.0f;
   out->cgHueSatBlue = 1.0f;
   out->cgHueSatViolet = 1.0f;
   out->cgHueSatMagenta = 1.0f;

   out->cgHueLumRed = 0.0f;
   out->cgHueLumOrange = 0.0f;
   out->cgHueLumYellow = 0.0f;
   out->cgHueLumGreen = 0.0f;

   out->cgHueLumCyan = 0.0f;
   out->cgHueLumBlue = 0.0f;
   out->cgHueLumViolet = 0.0f;
   out->cgHueLumMagenta = 0.0f;

   out->cgMixRR = 1.0f;
   out->cgMixRG = 0.0f;
   out->cgMixRB = 0.0f;
   out->cgMixGR = 0.0f;

   out->cgMixGG = 1.0f;
   out->cgMixGB = 0.0f;
   out->cgMixBR = 0.0f;
   out->cgMixBG = 0.0f;

   out->cgMixBB = 1.0f;
   out->cgMixEnabled = 0.0f;
   out->cgMono = 0.0f;
   out->cgMixAmount = 1.0f;

   out->cgSplitShadowR = 0.5f;
   out->cgSplitShadowG = 0.5f;
   out->cgSplitShadowB = 0.5f;
   out->cgSplitBalance = 0.0f;

   out->cgSplitHighR = 0.5f;
   out->cgSplitHighG = 0.5f;
   out->cgSplitHighB = 0.5f;
   out->cgSplitStrength = 0.0f;

   out->cgLevelsBlackIn = 0.0f;
   out->cgLevelsWhiteIn = 1.0f;
   out->cgLevelsBlackOut = 0.0f;
   out->cgLevelsWhiteOut = 1.0f;

   out->cgLevelsGamma = 1.0f;
   out->cgAmount = 1.0f;
   out->cgPreserveLuma = 0.0f;
   out->cgDither = 0.0f;

   out->cgGamutClip = 0.0f;
   out->cgHueRestore = 0.0f;
   out->cgHueShiftGlobal = 0.0f;
   out->cgLogPivot = 0.18f;

   out->cgScopeMode = 0.0f;
   out->cgScopeSource = 0.0f;
   out->cgDebugView = 0.0f;
   out->cgIsolate = 0.0f;

   out->cgMatrixRow0[0] = 1.0f;
   out->cgMatrixRow0[1] = 0.0f;
   out->cgMatrixRow0[2] = 0.0f;
   out->cgMatrixRow0[3] = 0.0f;
   out->cgMatrixRow1[0] = 0.0f;
   out->cgMatrixRow1[1] = 1.0f;
   out->cgMatrixRow1[2] = 0.0f;
   out->cgMatrixRow1[3] = 0.0f;
   out->cgMatrixRow2[0] = 0.0f;
   out->cgMatrixRow2[1] = 0.0f;
   out->cgMatrixRow2[2] = 1.0f;
   out->cgMatrixRow2[3] = 0.0f;

   out->cgFlags = 0.0f;
   out->cgLutDirty = 1.0f;
   out->cgScopeReady = 0.0f;
   out->cgPad = 0.0f;

   out->dofEnabled = 0.0f;
   out->dofAmount = 1.0f;
   out->dofFocusMode = 1.0f;
   out->dofCurrentFocus = 40.0f;

   out->dofFocusDistance = 40.0f;
   out->dofFocusRange = 8.0f;
   out->dofNearTransition = 12.0f;
   out->dofFarTransition = 60.0f;

   out->dofNearBlur = 0.020f;
   out->dofFarBlur = 0.026f;
   out->dofMaxCoC = 0.035f;
   out->dofNearFill = 1.0f;

   out->dofPhysical = 0.0f;
   out->dofFocalLength = 50.0f;
   out->dofAperture = 2.8f;
   out->dofSensorSize = 36.0f;

   out->dofBladeCount = 6.0f;
   out->dofBladeRotation = 0.0f;
   out->dofBladeCurvature = 0.35f;
   out->dofCatEye = 0.4f;

   out->dofBokehBoost = 2.0f;
   out->dofBokehThreshold = 0.55f;
   out->dofFringe = 0.0f;
   out->dofAnamorphic = 1.0f;

   out->dofAutoSpeed = 4.0f;
   out->dofFocusMin = 2.0f;
   out->dofFocusMax = 400.0f;
   out->dofAutoBias = 1.0f;

   out->dofSamples = 8.0f;
   out->dofRings = 3.0f;
   out->dofRenderScale = 0.5f;
   out->dofDebugView = 0.0f;

   out->dofFocusPointX = 0.5f;
   out->dofFocusPointY = 0.5f;
   out->dofMeasuredFocus = 40.0f;
   out->dofReserved = 0.0f;

   out->ssrTemporalEnabled = 1.0f;
   out->ssrHistoryWeight = 0.68f;
   out->ssrDepthReject = 8.0f;
   out->ssrClampSize = 0.75f;

   out->ssrJitterFrames = 8.0f;
   out->ssrVarianceBlur = 0.75f;
   out->ssrFrameIndex = 0.0f;
   out->ssrTemporalPad = 0.0f;

   out->ssrTraversalMode = 1.0f;
   out->ssrMostDetailedMip = 0.0f;
   out->ssrMissFade = 1.0f;
   out->ssrThicknessSlope = 0.008f;

   out->ssrThicknessMax = 1.5f;
   out->ssrOriginBiasBase = 0.04f;
   out->ssrOriginBiasScale = 0.003f;
   out->ssrHitConfidenceFloor = 0.03f;

   out->ssrRadianceReject = 0.18f;
   out->ssrNormalReject = 0.12f;
   out->ssrHitDepthReject = 0.12f;
   out->ssrReactiveStrength = 1.0f;

   out->ssrHistoryFrames = 12.0f;
   out->ssrSpatialStrength = 1.0f;
   out->ssrFireflyClamp = 4.0f;
   out->ssrDenoiseDepth = 8.0f;

   out->ssrDenoiseNormal = 24.0f;
   out->ssrFloorThreshold = 0.45f;
   out->ssrFloorSoftness = 0.15f;
   out->ssrGlossSoftness = 0.20f;

   out->flareEnabled = 0.0f;
   out->flareIntensity = 1.0f;
   out->flareThreshold = 0.78f;
   out->flareClampMax = 8.0f;

   out->flareSaturation = 1.4f;
   out->flareRenderScale = 0.25f;
   out->flareStage = 0.0f;
   out->flareDebugView = 0.0f;

   out->flareTemporal = 0.0f;
   out->flareFrameToken = 0.0f;
   out->flareEdgeFade = 0.35f;
   out->flareSplitPos = 0.5f;

   out->flareDepthMask = 0.0f;
   out->flareSkyMask = 0.0f;
   out->flareDepthFade = 0.0f;
   out->flareLocalization = 0.0f;

   out->streakEnabled = 1.0f;
   out->streakAmount = 1.0f;
   out->streakLength = 0.35f;
   out->streakBlades = 1.0f;

   out->streakAngle = 0.0f;
   out->streakSkew = 0.0f;
   out->streakAttenuation = 0.92f;
   out->streakQuality = 3.0f;

   out->streakColorR = 0.10f;
   out->streakColorG = 0.42f;
   out->streakColorB = 1.0f;
   out->streakDispersion = 0.15f;

   out->streakSymmetry = 0.0f;
   out->streakSoftness = 0.35f;
   out->streakCurve = 1.2f;
   out->streakAspect = 1.0f;

   out->ghostEnabled = 1.0f;
   out->ghostAmount = 0.6f;
   out->ghostCount = 6.0f;
   out->ghostDispersal = 0.32f;

   out->ghostSize = 0.45f;
   out->ghostSizeFalloff = 0.5f;
   out->ghostSoftness = 0.5f;
   out->ghostDistortion = 0.15f;

   out->ghostCA = 0.012f;
   out->ghostTintInR = 1.0f;
   out->ghostTintInG = 0.85f;
   out->ghostTintInB = 0.65f;

   out->ghostTintOutR = 0.35f;
   out->ghostTintOutG = 0.55f;
   out->ghostTintOutB = 1.0f;
   out->ghostBlades = 6.0f;

   out->haloEnabled = 0.0f;
   out->haloAmount = 0.4f;
   out->haloRadius = 0.42f;
   out->haloThickness = 0.16f;

   out->haloCA = 0.02f;
   out->haloDistortion = 0.25f;
   out->haloSoftness = 0.5f;
   out->haloTintShift = 0.0f;

   out->dirtEnabled = 0.0f;
   out->dirtAmount = 0.5f;
   out->dirtScale = 3.0f;
   out->dirtContrast = 1.4f;

   out->dirtBlendMode = 0.0f;
   out->dirtSource = 0.0f;
   out->dirtRotation = 0.0f;
   out->dirtSoftness = 0.4f;

   out->debandEnabled = 0.0f;
   out->debandStrength = 0.85f;
   out->debandRange = 24.0f;
   out->debandIterations = 2.0f;

   out->debandThresholdY = 3.5f;
   out->debandThresholdC = 3.0f;
   out->debandSampleMode = 1.0f;
   out->debandGradientGuard = 0.35f;

   out->debandDitherMode = 3.0f;
   out->debandDitherAmount = 1.0f;
   out->debandAnimate = 1.0f;
   out->debandPrefilter = 0.5f;

   out->debandSkyBoost = 0.6f;
   out->debandShadowBoost = 0.5f;
   out->debandHighlightProtect = 0.4f;
   out->debandDepthFade = 0.0f;

   out->debandMaxDelta = 8.0f;
   out->debandDebugView = 0.0f;
   out->debandSplitPos = 0.5f;
   out->debandPreset = 0.0f;

   out->rimEnabled = 0.0f;
   out->rimIntensity = 1.0f;
   out->rimMode = 2.0f;
   out->rimPower = 3.0f;

   out->rimWidth = 0.0035f;
   out->rimSoftness = 0.4f;
   out->rimThreshold = 0.035f;
   out->rimTaps = 8.0f;

   out->rimColorR = 1.0f;
   out->rimColorG = 1.0f;
   out->rimColorB = 1.0f;
   out->rimBlendMode = 0.0f;

   out->rimLightAzimuth = -35.0f;
   out->rimLightElevation = 25.0f;
   out->rimDirectionality = 0.7f;
   out->rimWrap = 0.25f;

   out->rimFadeStart = 0.10f;
   out->rimFadeEnd = 0.45f;
   out->rimNearFade = 0.004f;
   out->rimPerspective = 0.6f;

   out->rimEnvTint = 0.0f;
   out->rimHighlightProtect = 0.5f;
   out->rimShadowMask = 0.3f;
   out->rimDebugView = 0.0f;

   out->rimSplitPos = 0.5f;
   out->rimDither = 1.0f;
   out->rimEdgeBias = 0.0f;
   out->rimContourMix = 0.6f;

   out->godrayIntensity = 1.0f;
   out->godrayThreshold = 0.55f;
   out->godrayDensity = 0.85f;
   out->godrayDecay = 0.965f;

   out->godrayWeight = 0.55f;
   out->godrayExposure = 0.25f;
   out->godraySamples = 24.0f;
   out->godrayLength = 1.0f;

   out->godrayRenderScale = 0.5f;
   out->godrayQuality = 1.0f;
   out->godrayMipBias = 1.0f;
   out->godrayDebugView = 0.0f;

   out->godraySourceMode = 0.0f;
   out->godrayAnchorX = 0.5f;
   out->godrayAnchorY = 0.28f;
   out->godrayTrackSpeed = 3.0f;

   out->godrayCurrentX = 0.5f;
   out->godrayCurrentY = 0.28f;
   out->godrayCurrentConf = 0.0f;
   out->godrayFrameToken = 0.0f;

   out->godrayTintR = 1.0f;
   out->godrayTintG = 0.87f;
   out->godrayTintB = 0.66f;
   out->godraySaturation = 1.15f;

   out->godrayBlendMode = 0.0f;
   out->godrayDispersion = 0.0f;
   out->godrayEdgeFade = 0.25f;
   out->godraySkyOnly = 1.0f;

   out->godrayTemporal = 1.0f;
   out->godrayHistory = 0.82f;
   out->godrayJitter = 1.0f;
   out->godrayDenoise = 1.0f;

   out->godrayDepthClamp = 0.0f;
   out->godrayDofFade = 0.0f;
   out->godrayMaskSoftness = 0.35f;
   out->godrayDiscBoost = 0.35f;

   out->godrayAnamorphic = 0.0f;
   out->godrayShimmerGuard = 0.6f;
   out->godrayMinConfidence = 0.05f;
   out->godrayFalloff = 1.0f;

   out->godrayPreset = 0.0f;
   out->godraySplitPos = 0.5f;
   out->godrayDustAmount = 0.0f;
   out->godrayDustScale = 3.0f;

   out->ssrHoleFill = 1.0f;
   out->ssrHoleRadius = 6.0f;
   out->ssrContactHardening = 1.0f;
   out->ssrContactFalloff = 6.0f;

   out->rtMode = 1.0f;
   out->rtMaxDistance = 200.0f;
   out->rtLighting = 1.0f;
   out->rtDebugView = 0.0f;

   out->rtSurfaces = 0.0f;
   out->rtResolution = 0.0f;
   out->rtVisibleTolerance = 0.04f;
   out->rtGhostFilter = 1.0f;

   out->neuralEnabled = 0.0f;
   out->neuralStrength = 0.35f;
   out->neuralRenderScale = 0.5f;
   out->neuralAdaptive = 1.0f;
   out->neuralFrequency = 1.0f;
   out->neuralTemporal = 1.0f;
   out->neuralHistoryWeight = 0.65f;
   out->neuralStrictRange = 1.0f;
   out->neuralDebugView = 0.0f;
   out->neuralRoughness = 0.35f;
   out->neuralMetallic = 0.2f;
   out->neuralMaxCorrection = 0.25f;
   out->neuralReserved0 = 0.0f;
   out->neuralReserved1 = 0.0f;
   out->neuralReserved2 = 0.0f;
   out->neuralReserved3 = 0.0f;
}

float ps_params_default_slot(int slot) {
   static PSParams defaults;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      ps_params_defaults(&defaults);
   });

   int count = (int)(sizeof(PSParams) / sizeof(float));

   if (slot < 0 || slot >= count) {
      return 0.0f;
   }

   return ((const float *)&defaults)[slot];
}

typedef struct {
   const char *name;
   int slot;
} PSVerifyRow;

#define PS_VERIFY_ROW(name, slot, flags) {name, slot},

// The static assert in PSParamTable.h only proves the row COUNT matches the
// struct, so a duplicate row plus an omitted one passes it. This catches that
