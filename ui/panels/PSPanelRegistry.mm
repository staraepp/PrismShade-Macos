#include "PSPanelRegistry.h"

#include "PSAOPanel.h"
#include "PSAutoExposurePanel.h"
#include "PSColorPanel.h"
#include "PSDebandPanel.h"
#include "PSDoFPanel.h"
#include "PSFlarePanel.h"
#include "PSGIPanel.h"
#include "PSGodRayPanel.h"
#include "PSLutPanel.h"
#include "PSNeuralPanel.h"
#include "PSParamIndex.h"
#include "PSRimLightPanel.h"
#include "PSSRPanel.h"
#include "PSSharpenPanel.h"

static const PSEffectPanel kPanels[] = {
   {"ColorGrading", "PSComposite.metal", "Tone, contrast, and colour wheels.",
    PS_SLOT_CG_ENABLED, ps_panel_color_draw},
   {"LUT", "PSLutAndBloom.metal", "Film looks from .cube and PNG lookup tables.",
    PS_SLOT_LUT_ENABLED, ps_panel_lut_draw},
   {"AmbientOcclusion", "PSAO.metal", "Contact shadows in corners and creases.",
    PS_SLOT_AO_ENABLED, ps_panel_ao_draw},
   {"Reflections", "PSSSR.metal", "Screen-space reflections.",
    PS_SLOT_SSR_ENABLED, ps_panel_ssr_draw},
   {"GlobalIllumination", "PSGI.metal", "Bounced light and colour bleed.",
    PS_SLOT_GI_ENABLED, ps_panel_gi_draw},
   {"DepthOfField", "PSDoF.metal", "Depth-based focus blur.",
    PS_SLOT_DOF_ENABLED, ps_panel_dof_draw},
   {"AutoExposure", "PSComposite.metal", "Eye adaptation to scene brightness.",
    PS_SLOT_AE_ENABLED, ps_panel_auto_exposure_draw},
   {"LensFlare", "PSFlare.metal", "Glints and ghosts from bright lights.",
    PS_SLOT_FLARE_ENABLED, ps_panel_flare_draw},
   {"Sharpen", "PSSharpen.metal", "Contrast-adaptive sharpening and clarity.",
    PS_SLOT_SHARP_ENABLED, ps_panel_sharpen_draw},
   {"Deband", "PSDeband.metal", "Removes banding in gradients.",
    PS_SLOT_DEBAND_ENABLED, ps_panel_deband_draw},
   {"RimLight", "PSComposite.metal", "Outline light around silhouettes.",
    PS_SLOT_RIM_ENABLED, ps_panel_rim_light_draw},
   {"GodRays", "PSGodRays.metal", "Light shafts from the sun.",
    PS_SLOT_GODRAYS_ENABLED, ps_panel_godray_draw},
   {"NeuralLighting", "PSNeural.metal",
    "Experimental fixed-scene trained lighting; assumed material and light inputs.",
    PS_SLOT_NEURAL_ENABLED, ps_panel_neural_draw},
};

int ps_effect_panel_count(void) {
   return static_cast<int>(sizeof(kPanels) / sizeof(kPanels[0]));
}

const PSEffectPanel *ps_effect_panel(int index) {
   bool is_valid = index >= 0 && index < ps_effect_panel_count();

   return is_valid ? &kPanels[index] : nullptr;
}
