#include <metal_stdlib>
using namespace metal;

struct VertexOut {
   float4 position [[position]];
   float2 uv;
};

struct PSParams {
   float exposure, contrast, saturation, temperature;
   float tint, vignette, vignetteRadius, sharpen;
   float grain, chroma, bloom, time;
   float tonemap, enabled, sqrtEncoded, lut;
   float4 lift;
   float4 gamma;
   float4 gain;
   float bloomThreshold, bloomIntensity, godrays;
   float ssaoIntensity, ssaoRadius, dofFocus, dofRange;
   float dofStrength, depthValid, depthNear, depthFar;
   float reserved0;
   float aoEnabled, aoAmount, aoRadius, aoSamples;
   float aoNormalBias, aoPower, aoThickness, aoFadeStart;
   float aoFadeEnd, aoBlendMode, aoDebugView, aoRenderScale;
   float aoBlurRadius, aoBlurSharpness, aoFov, aoMultiBounce;
   float ilEnabled, ilAmount, ilSaturation, ilFalloff;
   float ssrEnabled, ssrIntensity, ssrSteps, ssrDistance;
   float ssrThickness, ssrRoughness, ssrFresnel, ssrFloorBias;
   float ssrGlossLuma, ssrGlossThresh, ssrEdgeFade, ssrDepthFade;
   float ssrRenderScale, ssrDebugView, ssrSkyMask, ssrJitter;
   float ssrRefineSteps, ssrTint, ssrSaturation, ssrPreset;
   float aeEnabled, aeTargetLuma, aeSpeedUp, aeSpeedDown;
   float aeMinEV, aeMaxEV, aeCompensation, aeMeterMode;
   float aeCurrentEV, aeDebugView, aeLumFloor, aeLumCeil;
   float giEnabled, giAmount, giRadius, giSamples;
   float giFalloff, giSaturation, giSkyAmount, giAlbedoTint;
   float giAoWeight, giFadeStart, giFadeEnd, giRenderScale;
   float giBlurRadius, giBlurSharp, giThickness, giPower;
   float giDebugView, giRings, giLumaProtect, giReserved;
   float lutMix, lutStage, lutPreserveLuma, lutHighlightProtect;
   float lutShadowProtect, lutBlend, lutDebugView, lutSplitPos;
   float lutShaperMin, lutShaperMax, lutSaturation, lutHotReload;
   float lutSizeA, lutSizeB, lutState, lutReserved;
   float sharpEnabled, sharpAmount, sharpRadius, sharpMode;
   float sharpContrastAdapt, sharpThreshold, sharpOvershoot, sharpDetailBias;
   float sharpBlendMode, sharpLumaOnly, sharpHighlightProtect, sharpShadowProtect;
   float sharpSkyMask, sharpDepthStart, sharpDepthEnd, sharpDepthBoost;
   float clarityAmount, clarityRadius, clarityMidtone, clarityScale;
   float sharpDebugView, sharpSplitPos, sharpPreset, sharpReserved;
   float cgEnabled, cgPreset, cgSplitView, cgSplitPos;
   float cgTempK, cgTintDuv, cgWbStrength, cgWbMode;
   float cgOffsetR, cgOffsetG, cgOffsetB, cgOffsetMaster;
   float cgWheelMode, cgWheelStrength, cgRangeShadow, cgRangeHighlight;
   float cgContrast, cgContrastPivot, cgToe, cgShoulder;
   float cgCurveMode, cgHighlightRoll, cgShadowLift, cgFade;
   float cgVibrance, cgSatShadows, cgSatMidtones, cgSatHighlights;
   float cgHueShiftRed, cgHueShiftOrange, cgHueShiftYellow, cgHueShiftGreen;
   float cgHueShiftCyan, cgHueShiftBlue, cgHueShiftViolet, cgHueShiftMagenta;
   float cgHueSatRed, cgHueSatOrange, cgHueSatYellow, cgHueSatGreen;
   float cgHueSatCyan, cgHueSatBlue, cgHueSatViolet, cgHueSatMagenta;
   float cgHueLumRed, cgHueLumOrange, cgHueLumYellow, cgHueLumGreen;
   float cgHueLumCyan, cgHueLumBlue, cgHueLumViolet, cgHueLumMagenta;
   float cgMixRR, cgMixRG, cgMixRB, cgMixGR;
   float cgMixGG, cgMixGB, cgMixBR, cgMixBG;
   float cgMixBB, cgMixEnabled, cgMono, cgMixAmount;
   float cgSplitShadowR, cgSplitShadowG, cgSplitShadowB, cgSplitBalance;
   float cgSplitHighR, cgSplitHighG, cgSplitHighB, cgSplitStrength;
   float cgLevelsBlackIn, cgLevelsWhiteIn, cgLevelsBlackOut, cgLevelsWhiteOut;
   float cgLevelsGamma, cgAmount, cgPreserveLuma, cgDither;
   float cgGamutClip, cgHueRestore, cgHueShiftGlobal, cgLogPivot;
   float cgScopeMode, cgScopeSource, cgDebugView, cgIsolate;
   float4 cgMatrixRow0;
   float4 cgMatrixRow1;
   float4 cgMatrixRow2;
   float cgFlags, cgLutDirty, cgScopeReady, cgPad;
   float dofEnabled, dofAmount, dofFocusMode, dofCurrentFocus;
   float dofFocusDistance, dofFocusRange, dofNearTransition, dofFarTransition;
   float dofNearBlur, dofFarBlur, dofMaxCoC, dofNearFill;
   float dofPhysical, dofFocalLength, dofAperture, dofSensorSize;
   float dofBladeCount, dofBladeRotation, dofBladeCurvature, dofCatEye;
   float dofBokehBoost, dofBokehThreshold, dofFringe, dofAnamorphic;
   float dofAutoSpeed, dofFocusMin, dofFocusMax, dofAutoBias;
   float dofSamples, dofRings, dofRenderScale, dofDebugView;
   float dofFocusPointX, dofFocusPointY, dofMeasuredFocus, dofReserved;
   float ssrTemporalEnabled, ssrHistoryWeight, ssrDepthReject, ssrClampSize;
   float ssrJitterFrames, ssrVarianceBlur, ssrFrameIndex, ssrTemporalPad;
   float ssrTraversalMode, ssrMostDetailedMip, ssrMissFade, ssrThicknessSlope;
   float ssrThicknessMax, ssrOriginBiasBase, ssrOriginBiasScale, ssrHitConfidenceFloor;
   float ssrRadianceReject, ssrNormalReject, ssrHitDepthReject, ssrReactiveStrength;
   float ssrHistoryFrames, ssrSpatialStrength, ssrFireflyClamp, ssrDenoiseDepth;
   float ssrDenoiseNormal, ssrFloorThreshold, ssrFloorSoftness, ssrGlossSoftness;
   float flareEnabled, flareIntensity, flareThreshold, flareClampMax;
   float flareSaturation, flareRenderScale, flareStage, flareDebugView;
   float flareTemporal, flareFrameToken, flareEdgeFade, flareSplitPos;
   float flareDepthMask, flareSkyMask, flareDepthFade, flareLocalization;
   float streakEnabled, streakAmount, streakLength, streakBlades;
   float streakAngle, streakSkew, streakAttenuation, streakQuality;
   float streakColorR, streakColorG, streakColorB, streakDispersion;
   float streakSymmetry, streakSoftness, streakCurve, streakAspect;
   float ghostEnabled, ghostAmount, ghostCount, ghostDispersal;
   float ghostSize, ghostSizeFalloff, ghostSoftness, ghostDistortion;
   float ghostCA, ghostTintInR, ghostTintInG, ghostTintInB;
   float ghostTintOutR, ghostTintOutG, ghostTintOutB, ghostBlades;
   float haloEnabled, haloAmount, haloRadius, haloThickness;
   float haloCA, haloDistortion, haloSoftness, haloTintShift;
   float dirtEnabled, dirtAmount, dirtScale, dirtContrast;
   float dirtBlendMode, dirtSource, dirtRotation, dirtSoftness;
   float debandEnabled, debandStrength, debandRange, debandIterations;
   float debandThresholdY, debandThresholdC, debandSampleMode, debandGradientGuard;
   float debandDitherMode, debandDitherAmount, debandAnimate, debandPrefilter;
   float debandSkyBoost, debandShadowBoost, debandHighlightProtect, debandDepthFade;
   float debandMaxDelta, debandDebugView, debandSplitPos, debandPreset;
   float rimEnabled, rimIntensity, rimMode, rimPower;
   float rimWidth, rimSoftness, rimThreshold, rimTaps;
   float rimColorR, rimColorG, rimColorB, rimBlendMode;
   float rimLightAzimuth, rimLightElevation, rimDirectionality, rimWrap;
   float rimFadeStart, rimFadeEnd, rimNearFade, rimPerspective;
   float rimEnvTint, rimHighlightProtect, rimShadowMask, rimDebugView;
   float rimSplitPos, rimDither, rimEdgeBias, rimContourMix;
   float godrayIntensity, godrayThreshold, godrayDensity, godrayDecay;
   float godrayWeight, godrayExposure, godraySamples, godrayLength;
   float godrayRenderScale, godrayQuality, godrayMipBias, godrayDebugView;
   float godraySourceMode, godrayAnchorX, godrayAnchorY, godrayTrackSpeed;
   float godrayCurrentX, godrayCurrentY, godrayCurrentConf, godrayFrameToken;
   float godrayTintR, godrayTintG, godrayTintB, godraySaturation;
   float godrayBlendMode, godrayDispersion, godrayEdgeFade, godraySkyOnly;
   float godrayTemporal, godrayHistory, godrayJitter, godrayDenoise;
   float godrayDepthClamp, godrayDofFade, godrayMaskSoftness, godrayDiscBoost;
   float godrayAnamorphic, godrayShimmerGuard, godrayMinConfidence, godrayFalloff;
   float godrayPreset, godraySplitPos, godrayDustAmount, godrayDustScale;
   float ssrHoleFill, ssrHoleRadius, ssrContactHardening, ssrContactFalloff;
   float rtMode, rtMaxDistance, rtLighting, rtDebugView;
   float rtSurfaces, rtResolution, rtVisibleTolerance, rtGhostFilter;
   float neuralEnabled, neuralStrength, neuralRenderScale, neuralAdaptive;
   float neuralFrequency, neuralTemporal, neuralHistoryWeight, neuralStrictRange;
   float neuralDebugView, neuralRoughness, neuralMetallic, neuralMaxCorrection;
   float neuralReserved0, neuralReserved1, neuralReserved2, neuralReserved3;
};

vertex VertexOut prismshade_vertex(uint vertex_id [[vertex_id]]) {
   float2 fullscreen_positions[3] = {
      float2(-1.0, -1.0),
      float2( 3.0, -1.0),
      float2(-1.0,  3.0)
   };

   float2 raw_position = fullscreen_positions[vertex_id];

   VertexOut out;
   out.position = float4(raw_position, 0.0, 1.0);
   out.uv = raw_position * 0.5 + 0.5;
   out.uv.y = 1.0 - out.uv.y;

   return out;
}
