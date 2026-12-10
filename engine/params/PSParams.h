#pragma once

#include <os/lock.h>

// Shared C / MSL parameter contract for PrismShade. APPEND-ONLY: never reorder
// or remove a field, never change a type. New parameters go on the end, before
// reserved0 is repurposed. The MSL mirror of this struct in shade.metal must
// stay field-for-field identical so setFragmentBytes stays a straight copy.
typedef struct {
   float exposure;
   float contrast;
   float saturation;
   float temperature;

   float tint;
   float vignette;
   float vignetteRadius;
   float sharpen;

   float grain;
   float chroma;
   float bloom;
   float time;

   float tonemap;
   float enabled;
   float sqrtEncoded;
   float lut;

   float lift[4];
   float gamma[4];
   float gain[4];

   float bloomThreshold;
   float bloomIntensity;
   float godrays;

   float ssaoIntensity;
   float ssaoRadius;
   float dofFocus;
   float dofRange;

   float dofStrength;
   float depthValid;
   float depthNear;
   float depthFar;

   float reserved0;

   float aoEnabled;
   float aoAmount;
   float aoRadius;
   float aoSamples;

   float aoNormalBias;
   float aoPower;
   float aoThickness;
   float aoFadeStart;

   float aoFadeEnd;
   float aoBlendMode;
   float aoDebugView;
   float aoRenderScale;

   float aoBlurRadius;
   float aoBlurSharpness;
   float aoFov;
   float aoMultiBounce;

   float ilEnabled;
   float ilAmount;
   float ilSaturation;
   float ilFalloff;

   float ssrEnabled;
   float ssrIntensity;
   float ssrSteps;
   float ssrDistance;

   float ssrThickness;
   float ssrRoughness;
   float ssrFresnel;
   float ssrFloorBias;

   float ssrGlossLuma;
   float ssrGlossThresh;
   float ssrEdgeFade;
   float ssrDepthFade;

   float ssrRenderScale;
   float ssrDebugView;
   float ssrSkyMask;
   float ssrJitter;

   float ssrRefineSteps;
   float ssrTint;
   float ssrSaturation;
   float ssrPreset;

   float aeEnabled;
   float aeTargetLuma;
   float aeSpeedUp;
   float aeSpeedDown;

   float aeMinEV;
   float aeMaxEV;
   float aeCompensation;
   float aeMeterMode;

   float aeCurrentEV;
   float aeDebugView;
   float aeLumFloor;
   float aeLumCeil;

   float giEnabled;
   float giAmount;
   float giRadius;
   float giSamples;

   float giFalloff;
   float giSaturation;
   float giSkyAmount;
   float giAlbedoTint;

   float giAoWeight;
   float giFadeStart;
   float giFadeEnd;
   float giRenderScale;

   float giBlurRadius;
   float giBlurSharp;
   float giThickness;
   float giPower;

   float giDebugView;
   float giRings;
   float giLumaProtect;
   float giReserved;

   float lutMix;
   float lutStage;
   float lutPreserveLuma;
   float lutHighlightProtect;

   float lutShadowProtect;
   float lutBlend;
   float lutDebugView;
   float lutSplitPos;

   float lutShaperMin;
   float lutShaperMax;
   float lutSaturation;
   float lutHotReload;

   float lutSizeA;
   float lutSizeB;
   float lutState;
   float lutReserved;

   float sharpEnabled;
   float sharpAmount;
   float sharpRadius;
   float sharpMode;

   float sharpContrastAdapt;
   float sharpThreshold;
   float sharpOvershoot;
   float sharpDetailBias;

   float sharpBlendMode;
   float sharpLumaOnly;
   float sharpHighlightProtect;
   float sharpShadowProtect;

   float sharpSkyMask;
   float sharpDepthStart;
   float sharpDepthEnd;
   float sharpDepthBoost;

   float clarityAmount;
   float clarityRadius;
   float clarityMidtone;
   float clarityScale;

   float sharpDebugView;
   float sharpSplitPos;
   float sharpPreset;
   float sharpReserved;

   float cgEnabled;
   float cgPreset;
   float cgSplitView;
   float cgSplitPos;

   float cgTempK;
   float cgTintDuv;
   float cgWbStrength;
   float cgWbMode;

   float cgOffsetR;
   float cgOffsetG;
   float cgOffsetB;
   float cgOffsetMaster;

   float cgWheelMode;
   float cgWheelStrength;
   float cgRangeShadow;
   float cgRangeHighlight;

   float cgContrast;
   float cgContrastPivot;
   float cgToe;
   float cgShoulder;

   float cgCurveMode;
   float cgHighlightRoll;
   float cgShadowLift;
   float cgFade;

   float cgVibrance;
   float cgSatShadows;
   float cgSatMidtones;
   float cgSatHighlights;

   float cgHueShiftRed;
   float cgHueShiftOrange;
   float cgHueShiftYellow;
   float cgHueShiftGreen;

   float cgHueShiftCyan;
   float cgHueShiftBlue;
   float cgHueShiftViolet;
   float cgHueShiftMagenta;

   float cgHueSatRed;
   float cgHueSatOrange;
   float cgHueSatYellow;
   float cgHueSatGreen;

   float cgHueSatCyan;
   float cgHueSatBlue;
   float cgHueSatViolet;
   float cgHueSatMagenta;

   float cgHueLumRed;
   float cgHueLumOrange;
   float cgHueLumYellow;
   float cgHueLumGreen;

   float cgHueLumCyan;
   float cgHueLumBlue;
   float cgHueLumViolet;
   float cgHueLumMagenta;

   float cgMixRR;
   float cgMixRG;
   float cgMixRB;
   float cgMixGR;

   float cgMixGG;
   float cgMixGB;
   float cgMixBR;
   float cgMixBG;

   float cgMixBB;
   float cgMixEnabled;
   float cgMono;
   float cgMixAmount;

   float cgSplitShadowR;
   float cgSplitShadowG;
   float cgSplitShadowB;
   float cgSplitBalance;

   float cgSplitHighR;
   float cgSplitHighG;
   float cgSplitHighB;
   float cgSplitStrength;

   float cgLevelsBlackIn;
   float cgLevelsWhiteIn;
   float cgLevelsBlackOut;
   float cgLevelsWhiteOut;

   float cgLevelsGamma;
   float cgAmount;
   float cgPreserveLuma;
   float cgDither;

   float cgGamutClip;
   float cgHueRestore;
   float cgHueShiftGlobal;
   float cgLogPivot;

   float cgScopeMode;
   float cgScopeSource;
   float cgDebugView;
   float cgIsolate;

   // Engine-owned derived state: rows of the fused color matrix, each
   // xyz = linear transform and w = additive offset, rebuilt every frame.
   float cgMatrixRow0[4];
   float cgMatrixRow1[4];
   float cgMatrixRow2[4];

   float cgFlags;
   float cgLutDirty;
   float cgScopeReady;
   float cgPad;

   float dofEnabled;
   float dofAmount;
   float dofFocusMode;
   float dofCurrentFocus;

   float dofFocusDistance;
   float dofFocusRange;
   float dofNearTransition;
   float dofFarTransition;

   float dofNearBlur;
   float dofFarBlur;
   float dofMaxCoC;
   float dofNearFill;

   float dofPhysical;
   float dofFocalLength;
   float dofAperture;
   float dofSensorSize;

   float dofBladeCount;
   float dofBladeRotation;
   float dofBladeCurvature;
   float dofCatEye;

   float dofBokehBoost;
   float dofBokehThreshold;
   float dofFringe;
   float dofAnamorphic;

   float dofAutoSpeed;
   float dofFocusMin;
   float dofFocusMax;
   float dofAutoBias;

   float dofSamples;
   float dofRings;
   float dofRenderScale;
   float dofDebugView;

   float dofFocusPointX;
   float dofFocusPointY;
   float dofMeasuredFocus;
   float dofReserved;

   float ssrTemporalEnabled;
   float ssrHistoryWeight;
   float ssrDepthReject;
   float ssrClampSize;

   float ssrJitterFrames;
   float ssrVarianceBlur;
   float ssrFrameIndex;
   float ssrTemporalPad;

   float ssrTraversalMode;
   float ssrMostDetailedMip;
   float ssrMissFade;
   float ssrThicknessSlope;

   float ssrThicknessMax;
   float ssrOriginBiasBase;
   float ssrOriginBiasScale;
   float ssrHitConfidenceFloor;

   float ssrRadianceReject;
   float ssrNormalReject;
   float ssrHitDepthReject;
   float ssrReactiveStrength;

   float ssrHistoryFrames;
   float ssrSpatialStrength;
   float ssrFireflyClamp;
   float ssrDenoiseDepth;

   float ssrDenoiseNormal;
   float ssrFloorThreshold;
   float ssrFloorSoftness;
   float ssrGlossSoftness;

   float flareEnabled;
   float flareIntensity;
   float flareThreshold;
   float flareClampMax;

   float flareSaturation;
   float flareRenderScale;
   float flareStage;
   float flareDebugView;

   float flareTemporal;
   float flareFrameToken;
   float flareEdgeFade;
   float flareSplitPos;

   float flareDepthMask;
   float flareSkyMask;
   float flareDepthFade;
   float flareLocalization;

   float streakEnabled;
   float streakAmount;
   float streakLength;
   float streakBlades;

   float streakAngle;
   float streakSkew;
   float streakAttenuation;
   float streakQuality;

   float streakColorR;
   float streakColorG;
   float streakColorB;
   float streakDispersion;

   float streakSymmetry;
   float streakSoftness;
   float streakCurve;
   float streakAspect;

   float ghostEnabled;
   float ghostAmount;
   float ghostCount;
   float ghostDispersal;

   float ghostSize;
   float ghostSizeFalloff;
   float ghostSoftness;
   float ghostDistortion;

   float ghostCA;
   float ghostTintInR;
   float ghostTintInG;
   float ghostTintInB;

   float ghostTintOutR;
   float ghostTintOutG;
   float ghostTintOutB;
   float ghostBlades;

   float haloEnabled;
   float haloAmount;
   float haloRadius;
   float haloThickness;

   float haloCA;
   float haloDistortion;
   float haloSoftness;
   float haloTintShift;

   float dirtEnabled;
   float dirtAmount;
   float dirtScale;
   float dirtContrast;

   float dirtBlendMode;
   float dirtSource;
   float dirtRotation;
   float dirtSoftness;

   float debandEnabled;
   float debandStrength;
   float debandRange;
   float debandIterations;

   float debandThresholdY;
   float debandThresholdC;
   float debandSampleMode;
   float debandGradientGuard;

   float debandDitherMode;
   float debandDitherAmount;
   float debandAnimate;
   float debandPrefilter;

   float debandSkyBoost;
   float debandShadowBoost;
   float debandHighlightProtect;
   float debandDepthFade;

   float debandMaxDelta;
   float debandDebugView;
   float debandSplitPos;
   float debandPreset;
   float rimEnabled;
   float rimIntensity;
   float rimMode;
   float rimPower;

   float rimWidth;
   float rimSoftness;
   float rimThreshold;
   float rimTaps;

   float rimColorR;
   float rimColorG;
   float rimColorB;
   float rimBlendMode;

   float rimLightAzimuth;
   float rimLightElevation;
   float rimDirectionality;
   float rimWrap;

   float rimFadeStart;
   float rimFadeEnd;
   float rimNearFade;
   float rimPerspective;

   float rimEnvTint;
   float rimHighlightProtect;
   float rimShadowMask;
   float rimDebugView;

   float rimSplitPos;
   float rimDither;
   float rimEdgeBias;
   float rimContourMix;

   float godrayIntensity;
   float godrayThreshold;
   float godrayDensity;
   float godrayDecay;

   float godrayWeight;
   float godrayExposure;
   float godraySamples;
   float godrayLength;

   float godrayRenderScale;
   float godrayQuality;
   float godrayMipBias;
   float godrayDebugView;

   float godraySourceMode;
   float godrayAnchorX;
   float godrayAnchorY;
   float godrayTrackSpeed;

   float godrayCurrentX;
   float godrayCurrentY;
   float godrayCurrentConf;
   float godrayFrameToken;

   float godrayTintR;
   float godrayTintG;
   float godrayTintB;
   float godraySaturation;

   float godrayBlendMode;
   float godrayDispersion;
   float godrayEdgeFade;
   float godraySkyOnly;

   float godrayTemporal;
   float godrayHistory;
   float godrayJitter;
   float godrayDenoise;

   float godrayDepthClamp;
   float godrayDofFade;
   float godrayMaskSoftness;
   float godrayDiscBoost;

   float godrayAnamorphic;
   float godrayShimmerGuard;
   float godrayMinConfidence;
   float godrayFalloff;

   float godrayPreset;
   float godraySplitPos;
   float godrayDustAmount;
   float godrayDustScale;

   float ssrHoleFill;
   float ssrHoleRadius;
   float ssrContactHardening;
   float ssrContactFalloff;

   float rtMode;
   float rtMaxDistance;
   float rtLighting;
   float rtDebugView;

   float rtSurfaces;
   float rtResolution;
   float rtVisibleTolerance;
   float rtGhostFilter;

   float neuralEnabled;
   float neuralStrength;
   float neuralRenderScale;
   float neuralAdaptive;
   float neuralFrequency;
   float neuralTemporal;
   float neuralHistoryWeight;
   float neuralStrictRange;
   float neuralDebugView;
   float neuralRoughness;
   float neuralMetallic;
   float neuralMaxCorrection;
   float neuralReserved0;
   float neuralReserved1;
   float neuralReserved2;
   float neuralReserved3;
} PSParams;

#ifdef __cplusplus
static_assert(sizeof(PSParams) % (4 * sizeof(float)) == 0,
              "PSParams must stay a multiple of 4 floats so the MSL mirror's size matches");
#else
_Static_assert(sizeof(PSParams) % (4 * sizeof(float)) == 0,
               "PSParams must stay a multiple of 4 floats so the MSL mirror's size matches");
#endif

// Auto-exposure compensation is an EV offset the renderpass adds after clamping
// the metered EV to its rails, so it is the one AE input that can drive exposure
// unbounded. Bound it wherever a config or env value writes it.
#define PS_AE_COMPENSATION_LIMIT 10.0f

#ifdef __cplusplus
extern "C" {
#endif

extern PSParams g_ps_params;
extern os_unfair_lock g_ps_params_lock;

void ps_params_defaults(PSParams *out);
void ps_params_set_defaults(void);
void ps_params_apply_env(void);
PSParams ps_params_snapshot(void);
float ps_params_default_slot(int slot);

#ifdef __cplusplus
}
#endif
