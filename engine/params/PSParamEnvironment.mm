#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSParams.h"
#include "PSParamTable.h"
#include "PSEngine.h"
typedef struct {
   const char *name;
   int slot;
} PSEnvParamRow;

#define PS_ENV_ROW(name, slot, volatility) {name, slot},

static const PSEnvParamRow kEnvParamRows[] = {PS_PARAM_TABLE(PS_ENV_ROW)};

// Headless probe: PS_PARAM_SET="ssrHoleFill=0,ssrContactHardening=0" sets any parameter by its
// stable name at launch, so one look can be compared with another without driving the panel.
static void apply_named_overrides(const char *list) {
   char *copy = strdup(list);
   char *cursor = NULL;

   for (char *item = strtok_r(copy, ",", &cursor); item != NULL; item = strtok_r(NULL, ",", &cursor)) {
      char *equals = strchr(item, '=');

      if (equals == NULL) {
         continue;
      }

      *equals = '\0';

      float value = (float)atof(equals + 1);

      if (!isfinite(value)) {
         continue;
      }

      for (size_t index = 0; index < sizeof(kEnvParamRows) / sizeof(kEnvParamRows[0]); index++) {
         if (strcmp(kEnvParamRows[index].name, item) == 0) {
            ((float *)&g_ps_params)[kEnvParamRows[index].slot] = value;
         }
      }
   }

   free(copy);
}

void ps_params_apply_env(void) {
   os_unfair_lock_lock(&g_ps_params_lock);

   // Headless probe hook, same shape as PS_OVERLAY_VISIBLE: brings the occlusion
   // path up at launch so it can be verified without driving the panel.
   if (getenv("PS_AO_ENABLED") != NULL) {
      g_ps_params.aoEnabled = 1.0f;
      g_ps_params.ilEnabled = 1.0f;

      const char *samples_env = getenv("PS_AO_SAMPLES");
      const char *scale_env = getenv("PS_AO_SCALE");

      if (samples_env != NULL) {
         g_ps_params.aoSamples = (float)atof(samples_env);
      }
      if (scale_env != NULL) {
         g_ps_params.aoRenderScale = (float)atof(scale_env);
      }
   }

   // Same shape for reflections: PS_SSR_ENABLED brings the trace path up at
   // launch so the pass chain is verifiable without driving the panel.
   if (getenv("PS_SSR_ENABLED") != NULL) {
      g_ps_params.ssrEnabled = 1.0f;

      const char *ssr_steps_env = getenv("PS_SSR_STEPS");
      const char *ssr_scale_env = getenv("PS_SSR_SCALE");

      if (ssr_steps_env != NULL) {
         g_ps_params.ssrSteps = (float)atof(ssr_steps_env);
      }
      if (ssr_scale_env != NULL) {
         g_ps_params.ssrRenderScale = (float)atof(ssr_scale_env);
      }

      const char *ssr_debug_env = getenv("PS_SSR_DEBUG");

      if (ssr_debug_env != NULL) {
         g_ps_params.ssrDebugView = (float)atof(ssr_debug_env);
      }
   }

   // Ray traced reflections probes: PS_RT_MODE picks off, hybrid or full at launch, PS_RT_DEBUG
   // picks a debug view and PS_RT_RESOLUTION fixes the trace resolution. The game still has to
   // be started with PS_GEOMETRY_CAPTURE=1 for any of it to run.
   const char *rt_mode_env = getenv("PS_RT_MODE");
   const char *rt_debug_env = getenv("PS_RT_DEBUG");
   const char *rt_resolution_env = getenv("PS_RT_RESOLUTION");

   if (rt_mode_env != NULL) {
      g_ps_params.rtMode = (float)atof(rt_mode_env);
   }
   if (rt_debug_env != NULL) {
      g_ps_params.rtDebugView = (float)atof(rt_debug_env);
   }
   if (rt_resolution_env != NULL) {
      g_ps_params.rtResolution = (float)atof(rt_resolution_env);
   }

   // Neural lighting probes. The model is optional and range-gated; these switches exist so the
   // real kernels can be exercised without driving the overlay.
   const char *neural_enabled_env = getenv("PS_NEURAL_ENABLED");
   const char *neural_strength_env = getenv("PS_NEURAL_STRENGTH");
   const char *neural_scale_env = getenv("PS_NEURAL_SCALE");
   const char *neural_adaptive_env = getenv("PS_NEURAL_ADAPTIVE");
   const char *neural_frequency_env = getenv("PS_NEURAL_FREQUENCY");
   const char *neural_temporal_env = getenv("PS_NEURAL_TEMPORAL");
   const char *neural_history_env = getenv("PS_NEURAL_HISTORY");
   const char *neural_debug_env = getenv("PS_NEURAL_DEBUG");
   const char *neural_strict_env = getenv("PS_NEURAL_STRICT_RANGE");

   if (neural_enabled_env != NULL) {
      g_ps_params.neuralEnabled = (float)atof(neural_enabled_env);
   }
   if (neural_strength_env != NULL) {
      g_ps_params.neuralStrength = (float)atof(neural_strength_env);
   }
   if (neural_scale_env != NULL) {
      g_ps_params.neuralRenderScale = (float)atof(neural_scale_env);
   }
   if (neural_adaptive_env != NULL) {
      g_ps_params.neuralAdaptive = (float)atof(neural_adaptive_env);
   }
   if (neural_frequency_env != NULL) {
      g_ps_params.neuralFrequency = (float)atof(neural_frequency_env);
   }
   if (neural_temporal_env != NULL) {
      g_ps_params.neuralTemporal = (float)atof(neural_temporal_env);
   }
   if (neural_history_env != NULL) {
      g_ps_params.neuralHistoryWeight = (float)atof(neural_history_env);
   }
   if (neural_debug_env != NULL) {
      g_ps_params.neuralDebugView = (float)atof(neural_debug_env);
   }
   if (neural_strict_env != NULL) {
      g_ps_params.neuralStrictRange = (float)atof(neural_strict_env);
   }

   // Temporal accumulator probes: PS_SSR_TEMPORAL forces the accumulator off or
   // on at launch, PS_SSR_HISTORY overrides the history weight (0 is the
   // negative control - jitter still animates but nothing accumulates).
   const char *ssr_temporal_env = getenv("PS_SSR_TEMPORAL");
   const char *ssr_history_env = getenv("PS_SSR_HISTORY");

   if (ssr_temporal_env != NULL) {
      g_ps_params.ssrTemporalEnabled = (float)atof(ssr_temporal_env);
   }
   if (ssr_history_env != NULL) {
      g_ps_params.ssrHistoryWeight = (float)atof(ssr_history_env);
   }

   // Auto exposure probe: PS_AE_ENABLED brings metering + adaptation up at
   // launch, PS_AE_COMP shifts the settled EV by a known amount so a second
   // run can be compared against the first.
   if (getenv("PS_AE_ENABLED") != NULL) {
      g_ps_params.aeEnabled = 1.0f;

      const char *ae_comp_env = getenv("PS_AE_COMP");

      if (ae_comp_env != NULL) {
         float compensation = (float)atof(ae_comp_env);

         if (isfinite(compensation)) {
            g_ps_params.aeCompensation = fmaxf(-PS_AE_COMPENSATION_LIMIT,
                                               fminf(PS_AE_COMPENSATION_LIMIT, compensation));
         }
      }
   }

   // Global illumination probe: PS_GI_ENABLED brings the gather chain up at
   // launch, and PS_GI_DEBUG forces the composite's GI-only view so the pixel
   // probe registers a change even where the gather itself early-outs.
   if (getenv("PS_GI_ENABLED") != NULL) {
      g_ps_params.giEnabled = 1.0f;

      const char *gi_samples_env = getenv("PS_GI_SAMPLES");
      const char *gi_scale_env = getenv("PS_GI_SCALE");
      const char *gi_debug_env = getenv("PS_GI_DEBUG");

      if (gi_samples_env != NULL) {
         g_ps_params.giSamples = (float)atof(gi_samples_env);
      }
      if (gi_scale_env != NULL) {
         g_ps_params.giRenderScale = (float)atof(gi_scale_env);
      }
      if (gi_debug_env != NULL) {
         g_ps_params.giDebugView = (float)atof(gi_debug_env);
      }
   }

   // LUT probe: PS_LUT_ENABLED brings the lookup stage up at launch. The file
   // selection itself is read by the lut module, which owns the library; these
   // are only the float slots the shader reads.
   if (getenv("PS_LUT_ENABLED") != NULL) {
      g_ps_params.lut = 1.0f;

      const char *lut_mix_env = getenv("PS_LUT_MIX");
      const char *lut_stage_env = getenv("PS_LUT_STAGE");
      const char *lut_debug_env = getenv("PS_LUT_DEBUG");
      const char *lut_blend_env = getenv("PS_LUT_BLEND");

      if (lut_mix_env != NULL) {
         g_ps_params.lutMix = (float)atof(lut_mix_env);
      }
      if (lut_stage_env != NULL) {
         g_ps_params.lutStage = (float)atof(lut_stage_env);
      }
      if (lut_debug_env != NULL) {
         g_ps_params.lutDebugView = (float)atof(lut_debug_env);
      }
      if (lut_blend_env != NULL) {
         g_ps_params.lutBlend = (float)atof(lut_blend_env);
      }
   }
   // Color grading probe: PS_CG_ENABLED brings the grade chain up at launch,
   // PS_CG_TEMP / PS_CG_PRESET / PS_CG_DEBUG drive it to a known state so a
   // headless run can be compared against a neutral one.
   if (getenv("PS_CG_ENABLED") != NULL) {
      g_ps_params.cgEnabled = 1.0f;

      const char *cg_temp_env = getenv("PS_CG_TEMP");
      const char *cg_preset_env = getenv("PS_CG_PRESET");
      const char *cg_debug_env = getenv("PS_CG_DEBUG");
      const char *cg_contrast_env = getenv("PS_CG_CONTRAST");

      if (cg_temp_env != NULL) {
         g_ps_params.cgTempK = (float)atof(cg_temp_env);
      }
      if (cg_preset_env != NULL) {
         g_ps_params.cgPreset = (float)atof(cg_preset_env);
      }
      if (cg_debug_env != NULL) {
         g_ps_params.cgDebugView = (float)atof(cg_debug_env);
      }
      if (cg_contrast_env != NULL) {
         g_ps_params.cgContrast = (float)atof(cg_contrast_env);
      }
   }

   // Depth of field probe: PS_DOF_ENABLED brings the CoC + gather + fill chain
   // up at launch, and PS_DOF_DEBUG forces a composite debug view so the pixel
   // probe registers a change even on HOME, where depth reads zero and every
   // pixel resolves to the same far-plane CoC.
   if (getenv("PS_DOF_ENABLED") != NULL) {
      g_ps_params.dofEnabled = 1.0f;

      const char *dof_scale_env = getenv("PS_DOF_SCALE");
      const char *dof_samples_env = getenv("PS_DOF_SAMPLES");
      const char *dof_focus_env = getenv("PS_DOF_FOCUS");
      const char *dof_debug_env = getenv("PS_DOF_DEBUG");

      if (dof_scale_env != NULL) {
         g_ps_params.dofRenderScale = (float)atof(dof_scale_env);
      }
      if (dof_samples_env != NULL) {
         g_ps_params.dofSamples = (float)atof(dof_samples_env);
      }
      if (dof_focus_env != NULL) {
         g_ps_params.dofFocusMode = 0.0f;
         g_ps_params.dofFocusDistance = (float)atof(dof_focus_env);
         g_ps_params.dofCurrentFocus = g_ps_params.dofFocusDistance;
      }
      if (dof_debug_env != NULL) {
         g_ps_params.dofDebugView = (float)atof(dof_debug_env);
      }
   }

   // Sharpening probe: PS_SHARP_ENABLED brings the detail pass up at launch and
   // PS_SHARP_DEBUG forces a full-frame debug view, which is what makes the pixel
   // probe register a change even where the centre pixel is flat.
   if (getenv("PS_SHARP_ENABLED") != NULL) {
      g_ps_params.sharpEnabled = 1.0f;

      const char *sharp_amount_env = getenv("PS_SHARP_AMOUNT");
      const char *sharp_mode_env = getenv("PS_SHARP_MODE");
      const char *sharp_clarity_env = getenv("PS_SHARP_CLARITY");
      const char *sharp_debug_env = getenv("PS_SHARP_DEBUG");

      if (sharp_amount_env != NULL) {
         g_ps_params.sharpAmount = (float)atof(sharp_amount_env);
      }
      if (sharp_mode_env != NULL) {
         g_ps_params.sharpMode = (float)atof(sharp_mode_env);
      }
      if (sharp_clarity_env != NULL) {
         g_ps_params.clarityAmount = (float)atof(sharp_clarity_env);
      }
      if (sharp_debug_env != NULL) {
         g_ps_params.sharpDebugView = (float)atof(sharp_debug_env);
      }
   }

   // Lens flare probe: PS_FLARE_ENABLED brings the whole chain up at launch and
   // PS_FLARE_DEBUG forces one of the resolve pass's diagnostic images, which is
   // what makes the pixel probe read a known value on HOME where the scene is
   // not redrawn every frame and the changed flag cannot discriminate.
   if (getenv("PS_FLARE_ENABLED") != NULL) {
      g_ps_params.flareEnabled = 1.0f;

      const char *flare_debug_env = getenv("PS_FLARE_DEBUG");
      const char *flare_scale_env = getenv("PS_FLARE_SCALE");
      const char *flare_blades_env = getenv("PS_FLARE_BLADES");
      const char *flare_intensity_env = getenv("PS_FLARE_INTENSITY");
      const char *flare_threshold_env = getenv("PS_FLARE_THRESHOLD");
      const char *flare_quality_env = getenv("PS_FLARE_QUALITY");
      const char *flare_temporal_env = getenv("PS_FLARE_TEMPORAL");

      if (flare_debug_env != NULL) {
         g_ps_params.flareDebugView = (float)atof(flare_debug_env);
      }
      if (flare_scale_env != NULL) {
         g_ps_params.flareRenderScale = (float)atof(flare_scale_env);
      }
      if (flare_blades_env != NULL) {
         g_ps_params.streakBlades = (float)atof(flare_blades_env);
      }
      if (flare_intensity_env != NULL) {
         g_ps_params.flareIntensity = (float)atof(flare_intensity_env);
      }
      if (flare_threshold_env != NULL) {
         g_ps_params.flareThreshold = (float)atof(flare_threshold_env);
      }
      if (flare_quality_env != NULL) {
         g_ps_params.streakQuality = (float)atof(flare_quality_env);
      }
      if (flare_temporal_env != NULL) {
         g_ps_params.flareTemporal = (float)atof(flare_temporal_env);
      }
   }

   // Deband probe: PS_DEBAND_ENABLED brings the terminal pass up at launch and
   // PS_DEBAND_DEBUG selects a diagnostic image. View 5 is the synthetic ramp,
   // which is the only reading that does not depend on what the scene contains -
   // on HOME the 3D scene is not redrawn, so a content-dependent probe cannot
   // discriminate. PS_DEBAND_STRENGTH=0 is the banded negative control.
   if (getenv("PS_DEBAND_ENABLED") != NULL) {
      g_ps_params.debandEnabled = 1.0f;

      const char *deband_strength_env = getenv("PS_DEBAND_STRENGTH");
      const char *deband_threshold_env = getenv("PS_DEBAND_THRESHOLD");
      const char *deband_range_env = getenv("PS_DEBAND_RANGE");
      const char *deband_iter_env = getenv("PS_DEBAND_ITER");
      const char *deband_dither_env = getenv("PS_DEBAND_DITHER");
      const char *deband_debug_env = getenv("PS_DEBAND_DEBUG");

      if (deband_strength_env != NULL) {
         g_ps_params.debandStrength = (float)atof(deband_strength_env);
      }
      if (deband_threshold_env != NULL) {
         g_ps_params.debandThresholdY = (float)atof(deband_threshold_env);
         g_ps_params.debandThresholdC = (float)atof(deband_threshold_env);
      }
      if (deband_range_env != NULL) {
         g_ps_params.debandRange = (float)atof(deband_range_env);
      }
      if (deband_iter_env != NULL) {
         g_ps_params.debandIterations = (float)atof(deband_iter_env);
      }
      if (deband_dither_env != NULL) {
         g_ps_params.debandDitherAmount = (float)atof(deband_dither_env);
      }
      if (deband_debug_env != NULL) {
         g_ps_params.debandDebugView = (float)atof(deband_debug_env);
      }
   }

   // Rim light probe: PS_RIM_ENABLED brings the edge term up at launch and
   // PS_RIM_DEBUG selects a diagnostic image, which is the discriminating
   // control - on HOME every pixel is sky, so the gated result is correctly
   // black there and only the debug views carry a value. PS_RIM_INTENSITY=0 is
   // the negative control: the gate must then refuse the block entirely.
   if (getenv("PS_RIM_ENABLED") != NULL) {
      g_ps_params.rimEnabled = 1.0f;

      const char *rim_intensity_env = getenv("PS_RIM_INTENSITY");
      const char *rim_mode_env = getenv("PS_RIM_MODE");
      const char *rim_taps_env = getenv("PS_RIM_TAPS");
      const char *rim_width_env = getenv("PS_RIM_WIDTH");
      const char *rim_azimuth_env = getenv("PS_RIM_AZIMUTH");
      const char *rim_debug_env = getenv("PS_RIM_DEBUG");

      if (rim_intensity_env != NULL) {
         g_ps_params.rimIntensity = (float)atof(rim_intensity_env);
      }
      if (rim_mode_env != NULL) {
         g_ps_params.rimMode = (float)atof(rim_mode_env);
      }
      if (rim_taps_env != NULL) {
         g_ps_params.rimTaps = (float)atof(rim_taps_env);
      }
      if (rim_width_env != NULL) {
         g_ps_params.rimWidth = (float)atof(rim_width_env);
      }
      if (rim_azimuth_env != NULL) {
         g_ps_params.rimLightAzimuth = (float)atof(rim_azimuth_env);
      }
      if (rim_debug_env != NULL) {
         g_ps_params.rimDebugView = (float)atof(rim_debug_env);
      }
   }

   // God ray probe: PS_GODRAY_ENABLED brings the scattering chain up at launch.
   // PS_GODRAY_DEBUG selects a diagnostic image, which is what discriminates on
   // HOME - every pixel reads as sky there, so the emitter mask covers the frame
   // and the march produces a uniform wash rather than shafts. PS_GODRAY_SUN
   // pins the source so a reading cannot depend on where the meter settled.
   if (getenv("PS_GODRAY_ENABLED") != NULL) {
      g_ps_params.godrays = 1.0f;

      const char *godray_intensity_env = getenv("PS_GODRAY_INTENSITY");
      const char *godray_debug_env = getenv("PS_GODRAY_DEBUG");
      const char *godray_scale_env = getenv("PS_GODRAY_SCALE");
      const char *godray_samples_env = getenv("PS_GODRAY_SAMPLES");
      const char *godray_quality_env = getenv("PS_GODRAY_QUALITY");
      const char *godray_threshold_env = getenv("PS_GODRAY_THRESHOLD");
      const char *godray_temporal_env = getenv("PS_GODRAY_TEMPORAL");
      const char *godray_sun_env = getenv("PS_GODRAY_SUN");

      if (godray_intensity_env != NULL) {
         g_ps_params.godrayIntensity = (float)atof(godray_intensity_env);
      }
      if (godray_debug_env != NULL) {
         g_ps_params.godrayDebugView = (float)atof(godray_debug_env);
      }
      if (godray_scale_env != NULL) {
         g_ps_params.godrayRenderScale = (float)atof(godray_scale_env);
      }
      if (godray_samples_env != NULL) {
         g_ps_params.godraySamples = (float)atof(godray_samples_env);
      }
      if (godray_quality_env != NULL) {
         g_ps_params.godrayQuality = (float)atof(godray_quality_env);
      }
      if (godray_threshold_env != NULL) {
         g_ps_params.godrayThreshold = (float)atof(godray_threshold_env);
      }
      if (godray_temporal_env != NULL) {
         g_ps_params.godrayTemporal = (float)atof(godray_temporal_env);
      }
      if (godray_sun_env != NULL) {
         float sun_x = 0.5f;
         float sun_y = 0.28f;

         if (sscanf(godray_sun_env, "%f,%f", &sun_x, &sun_y) == 2) {
            g_ps_params.godraySourceMode = 1.0f;
            g_ps_params.godrayAnchorX = sun_x;
            g_ps_params.godrayAnchorY = sun_y;
            g_ps_params.godrayCurrentX = sun_x;
            g_ps_params.godrayCurrentY = sun_y;
            g_ps_params.godrayCurrentConf = 1.0f;
         }
      }
   }

   const char *named_overrides = getenv("PS_PARAM_SET");

   if (named_overrides != NULL) {
      apply_named_overrides(named_overrides);
   }

   // A bad env string parses to NaN, which passes every two-sided range check
   // downstream (x < lo and x > hi are both false) and reaches texture-size math.
   // Land any non-finite slot back on its default before the frame ever sees it.
   float *slots = (float *)&g_ps_params;
   int slot_count = (int)(sizeof(PSParams) / sizeof(float));

   for (int slot = 0; slot < slot_count; slot++) {
      if (!isfinite(slots[slot])) {
         slots[slot] = ps_params_default_slot(slot);
      }
   }

   os_unfair_lock_unlock(&g_ps_params_lock);
}
