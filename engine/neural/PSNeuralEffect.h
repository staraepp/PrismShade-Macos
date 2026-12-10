#pragma once

#import <Metal/Metal.h>

#include <stdint.h>

#include "PSFrameCamera.h"
#include "PSParams.h"

typedef struct PSNeuralEffect PSNeuralEffect;

typedef struct {
   __strong id<MTLTexture> correction;
   NSUInteger width;
   NSUInteger height;
   BOOL active;
} PSNeuralOutput;

// The model and pipelines are optional. A null effect, missing pipeline or incompatible frame
// leaves the composite's neural correction at zero.
PSNeuralEffect *ps_neural_effect_create(id<MTLDevice> device, id<MTLLibrary> library);
void ps_neural_effect_destroy(PSNeuralEffect *effect);
void ps_neural_effect_reset(PSNeuralEffect *effect);

// Reconstructs the model's 16 inputs from the scene color, depth, AO visibility and measured
// camera, runs the embedded trained checkpoint, and applies optional temporal stabilization.
// The result is a signed linear-light correction with alpha zero for sky or rejected features.
PSNeuralOutput ps_neural_effect_encode(PSNeuralEffect *effect,
                                       id<MTLCommandBuffer> command_buffer,
                                       id<MTLTexture> source,
                                       id<MTLTexture> depth,
                                       id<MTLTexture> visibility,
                                       NSUInteger scene_width,
                                       NSUInteger scene_height,
                                       BOOL depth_usable,
                                       unsigned int present_token,
                                       const PSFrameCamera *camera,
                                       const PSParams *params);
