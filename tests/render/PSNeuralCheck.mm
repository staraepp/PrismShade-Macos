#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <vector>

#include "PSCompositeBindings.h"
#include "PSDiagnostics.h"
#include "PSFullscreenPass.h"
#include "PSNeuralEffect.h"
#include "PSNeuralWeights.h"
#include "PSParams.h"
#include "PSRenderPipelineSet.h"

static int g_failures = 0;

static void expect(bool condition, const char *message) {
   if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message);
      g_failures++;
   }
}

static void require(bool condition, const char *message) {
   if (!condition) {
      throw std::runtime_error(message);
   }
}

static id<MTLTexture> make_texture(id<MTLDevice> device, NSUInteger width, NSUInteger height,
                                   MTLPixelFormat format, bool shared) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                         width:width
                                                        height:height
                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
   descriptor.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
   return [device newTextureWithDescriptor:descriptor];
}

static PSFrameCamera make_camera() {
   PSFrameCamera camera = {};
   camera.valid = true;
   camera.worldToView[0] = 1.0f;
   camera.worldToView[5] = 1.0f;
   camera.worldToView[10] = 1.0f;
   camera.projectionX = 1.0f;
   camera.projectionY = 1.0f;
   camera.nearPlane = 0.1f;
   camera.verticalFovRadians = 70.0f * (3.14159265f / 180.0f);
   camera.aspect = 16.0f / 9.0f;
   camera.upInView[1] = 1.0f;
   return camera;
}

static std::vector<_Float16> read_color(id<MTLDevice> device, id<MTLCommandQueue> queue,
                                        id<MTLTexture> texture) {
   NSUInteger row = texture.width * sizeof(_Float16) * 4;
   id<MTLBuffer> buffer = [device newBufferWithLength:row * texture.height
                                           options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> command = [queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
   [blit copyFromTexture:texture
              sourceSlice:0
               sourceLevel:0
              sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(texture.width, texture.height, 1)
                 toBuffer:buffer
        destinationOffset:0
   destinationBytesPerRow:row
 destinationBytesPerImage:row * texture.height];
   [blit endEncoding];
   [command commit];
   [command waitUntilCompleted];
   require(command.status == MTLCommandBufferStatusCompleted, "neural readback failed");
   const _Float16 *values = static_cast<const _Float16 *>(buffer.contents);
   return std::vector<_Float16>(values, values + texture.width * texture.height * 4);
}

static id<MTLTexture> make_identity_lut(id<MTLDevice> device) {
   MTLTextureDescriptor *descriptor = [[MTLTextureDescriptor alloc] init];
   descriptor.textureType = MTLTextureType3D;
   descriptor.pixelFormat = MTLPixelFormatRGBA16Float;
   descriptor.width = 1;
   descriptor.height = 1;
   descriptor.depth = 1;
   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = MTLStorageModeShared;
   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
   _Float16 identity[4] = {0.0f, 0.0f, 0.0f, 1.0f};
   [texture replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1)
              mipmapLevel:0
                    slice:0
                withBytes:identity
              bytesPerRow:sizeof(identity)
            bytesPerImage:sizeof(identity)];
   return texture;
}

static std::vector<_Float16> render_composite(id<MTLDevice> device, id<MTLCommandQueue> queue,
                                              const PSRenderPipelineSet &pipelines,
                                              id<MTLTexture> source, id<MTLTexture> depth,
                                              id<MTLTexture> neural, const PSParams &params) {
   id<MTLTexture> target = make_texture(device, source.width, source.height,
                                        MTLPixelFormatRGBA16Float, false);
   id<MTLTexture> identity = make_identity_lut(device);
   id<MTLTexture> sources[PS_COMPOSITE_TEXTURE_COUNT] = {nil};
   for (int index = 0; index < PS_COMPOSITE_TEXTURE_COUNT; index++) {
      sources[index] = source;
   }
   sources[PS_COMPOSITE_TEXTURE_DEPTH] = depth;
   sources[PS_COMPOSITE_TEXTURE_LUT_A] = identity;
   sources[PS_COMPOSITE_TEXTURE_LUT_B] = identity;
   sources[PS_COMPOSITE_TEXTURE_NEURAL] = neural;
   id<MTLCommandBuffer> command = [queue commandBuffer];
   ps_fullscreen_encode_list(command, pipelines.composite, target, MTLLoadActionDontCare,
                             sources, PS_COMPOSITE_TEXTURE_COUNT, &params);
   [command commit];
   [command waitUntilCompleted];
   require(command.status == MTLCommandBufferStatusCompleted, "neural composite failed");
   return read_color(device, queue, target);
}

static void check_reference_inference(id<MTLDevice> device, id<MTLCommandQueue> queue,
                                      id<MTLLibrary> library) {
   NSString *directory = [NSString stringWithUTF8String:PS_NEURAL_FIXTURE_DIRECTORY];
   NSData *feature_data = [NSData dataWithContentsOfFile:
      [directory stringByAppendingPathComponent:@"validation_features.bin"]];
   NSData *reference_data = [NSData dataWithContentsOfFile:
      [directory stringByAppendingPathComponent:@"validation_reference.bin"]];
   require(feature_data != nil && reference_data != nil, "trained neural reference fixtures are missing");
   require(feature_data.length % (16 * sizeof(float)) == 0
           && reference_data.length == feature_data.length / (16 * sizeof(float)) * 3 * sizeof(float),
           "trained neural reference shape mismatch");

   size_t count = reference_data.length / (3 * sizeof(float));
   require(count >= 64 && count % 64 == 0, "trained neural reference has an unsupported shape");
   constexpr NSUInteger width = 64;
   NSUInteger height = count / width;
   id<MTLBuffer> features = [device newBufferWithBytes:feature_data.bytes
                                                length:feature_data.length
                                               options:MTLResourceStorageModeShared];
   id<MTLBuffer> weights = [device newBufferWithBytes:kPSNeuralWeights
                                                length:sizeof(kPSNeuralWeights)
                                               options:MTLResourceStorageModeShared];
   id<MTLTexture> output = make_texture(device, width, height, MTLPixelFormatRGBA16Float, false);
   id<MTLFunction> function = [library newFunctionWithName:@"ps_neural_infer"];
   require(function != nil, "trained neural inference kernel is missing");
   NSError *error = nil;
   id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:&error];
   require(pipeline != nil, "trained neural inference pipeline did not build");

   id<MTLCommandBuffer> command = [queue commandBuffer];
   id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
   [encoder setComputePipelineState:pipeline];
   [encoder setBuffer:features offset:0 atIndex:0];
   [encoder setBuffer:weights offset:0 atIndex:1];
   [encoder setTexture:output atIndex:0];
   [encoder dispatchThreads:MTLSizeMake(width, height, 1)
    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
   [encoder endEncoding];
   [command commit];
   [command waitUntilCompleted];
   require(command.status == MTLCommandBufferStatusCompleted, "trained neural reference dispatch failed");

   std::vector<_Float16> actual = read_color(device, queue, output);
   std::vector<float> reference(reference_data.length / sizeof(float));
   std::memcpy(reference.data(), reference_data.bytes, reference_data.length);
   double squared_error = 0.0;
   float maximum_error = 0.0f;
   for (size_t index = 0; index < count; index++) {
      for (size_t channel = 0; channel < 3; channel++) {
         float value = float(actual[index * 4 + channel]);
         require(std::isfinite(value), "trained neural reference output is nonfinite");
         float delta = std::fabs(value - reference[index * 3 + channel]);
         maximum_error = std::max(maximum_error, delta);
         squared_error += static_cast<double>(delta) * delta;
      }
   }
   squared_error /= static_cast<double>(count * 3);
   expect(maximum_error < 0.01f && squared_error < 0.000001,
          "native neural inference does not match the trained reference");
   std::printf("Neural reference samples=%zu maxError=%.8f mse=%.12f\n",
               count, maximum_error, squared_error);
}

int main() {
   std::setvbuf(stdout, nullptr, _IOLBF, 0);
   @autoreleasepool {
      try {
         id<MTLDevice> device = MTLCreateSystemDefaultDevice();
         require(device != nil, "no Metal device");
         id<MTLCommandQueue> queue = [device newCommandQueue];
         PSRenderPipelineSet pipelines = {};
         ps_render_pipeline_set_reset(&pipelines);
         require(ps_render_pipeline_set_prepare(&pipelines, device, MTLPixelFormatRGBA16Float),
                 "shader pipelines did not build");
         check_reference_inference(device, queue, pipelines.library);
         PSNeuralEffect *effect = ps_neural_effect_create(device, pipelines.library);
         require(effect != nullptr, "trained neural effect did not load");

         constexpr NSUInteger width = 64;
         constexpr NSUInteger height = 36;
         id<MTLTexture> source = make_texture(device, width, height, MTLPixelFormatRGBA16Float, true);
         id<MTLTexture> depth = make_texture(device, width, height, MTLPixelFormatDepth32Float, true);
         id<MTLTexture> visibility = make_texture(device, width, height, MTLPixelFormatRGBA16Float, true);
         std::vector<_Float16> colors(width * height * 4, static_cast<_Float16>(0.5f));
         std::vector<_Float16> white(width * height * 4, static_cast<_Float16>(1.0f));
         std::vector<float> depths(width * height, 0.0f);
         constexpr float near_plane = 0.1f;
         constexpr float far_plane = 1000.0f;
         for (NSUInteger y = 0; y < height; y++) {
            for (NSUInteger x = 0; x < width; x++) {
               size_t index = y * width + x;
               colors[index * 4 + 3] = 1.0f;
               white[index * 4 + 3] = 1.0f;
               if (y < height * 3 / 4) {
                  float z = 5.0f;
                  depths[index] = (near_plane * far_plane / z - near_plane) / (far_plane - near_plane);
               }
            }
         }
         [source replaceRegion:MTLRegionMake2D(0, 0, width, height)
                   mipmapLevel:0
                     withBytes:colors.data()
                   bytesPerRow:width * sizeof(_Float16) * 4];
         [visibility replaceRegion:MTLRegionMake2D(0, 0, width, height)
                       mipmapLevel:0
                         withBytes:white.data()
                       bytesPerRow:width * sizeof(_Float16) * 4];
         [depth replaceRegion:MTLRegionMake2D(0, 0, width, height)
                  mipmapLevel:0
                    withBytes:depths.data()
                  bytesPerRow:width * sizeof(float)];

         PSParams params;
         ps_params_defaults(&params);
         params.enabled = 1.0f;
         params.sqrtEncoded = 1.0f;
         params.neuralEnabled = 1.0f;
         params.neuralRenderScale = 1.0f;
         params.neuralAdaptive = 0.0f;
         params.neuralTemporal = 0.0f;
         params.neuralStrictRange = 0.0f;
         params.depthNear = near_plane;
         params.depthFar = far_plane;
         PSFrameCamera camera = make_camera();

         id<MTLCommandBuffer> command = [queue commandBuffer];
         PSNeuralOutput output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                                         width, height, YES, 1, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "neural command buffer failed");
         expect(output.active && output.correction != nil, "enabled neural effect produced no correction");
         expect(output.width == width && output.height == height, "neural target has the wrong size");
         if (output.correction != nil) {
            std::vector<_Float16> values = read_color(device, queue, output.correction);
            float maximum = 0.0f;
            size_t accepted = 0;
            for (size_t index = 0; index < values.size(); index += 4) {
               require(std::isfinite(float(values[index])) && std::isfinite(float(values[index + 1]))
                       && std::isfinite(float(values[index + 2])), "nonfinite neural correction");
               maximum = std::max(maximum, std::fabs(float(values[index])));
               maximum = std::max(maximum, std::fabs(float(values[index + 1])));
               maximum = std::max(maximum, std::fabs(float(values[index + 2])));
               accepted += values[index + 3] > 0.5f ? 1 : 0;
            }
            expect(accepted > width * height / 8, "too few pixels reached trained inference");
            expect(maximum > 1.0e-5f, "trained checkpoint produced an all-zero correction");
            size_t sky_nonzero = 0;
            for (NSUInteger y = height * 3 / 4; y < height; y++) {
               for (NSUInteger x = 0; x < width; x++) {
                  size_t index = (y * width + x) * 4;
                  for (size_t channel = 0; channel < 4; channel++) {
                     sky_nonzero += std::fabs(float(values[index + channel])) > 1.0e-6f ? 1 : 0;
                  }
               }
            }
            expect(sky_nonzero == 0, "neural correction did not preserve sky");
            std::printf("Neural correction max=%.6f accepted=%zu skyNonzero=%zu\n",
                        maximum, accepted, sky_nonzero);

            id<MTLTexture> zero = make_texture(device, width, height, MTLPixelFormatRGBA16Float, true);
            std::vector<_Float16> zeros(width * height * 4, 0.0f);
            [zero replaceRegion:MTLRegionMake2D(0, 0, width, height)
                     mipmapLevel:0
                       withBytes:zeros.data()
                     bytesPerRow:width * sizeof(_Float16) * 4];
            PSParams composite_params = params;
            composite_params.depthValid = 1.0f;
            composite_params.neuralEnabled = 0.0f;
            std::vector<_Float16> baseline = render_composite(device, queue, pipelines, source, depth,
                                                               zero, composite_params);
            composite_params.neuralEnabled = 1.0f;
            std::vector<_Float16> enhanced = render_composite(device, queue, pipelines, source, depth,
                                                               output.correction, composite_params);
            size_t changed = 0;
            for (size_t index = 0; index < baseline.size(); index++) {
               changed += std::fabs(float(baseline[index]) - float(enhanced[index])) > 1.0e-4f ? 1 : 0;
            }
            expect(changed > width * height, "the composite did not apply the neural correction");
         }

         ps_neural_effect_reset(effect);
         params.neuralEnabled = 0.0f;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 2, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         expect(!output.active && output.correction == nil, "disabled neural effect produced a correction");

         params.neuralEnabled = 1.0f;
         camera.valid = false;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 3, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         expect(!output.active && output.correction == nil, "invalid camera did not fail open");

         camera = make_camera();
         params.neuralTemporal = 1.0f;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 4, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "temporal neural command buffer failed");
         expect(output.active, "temporal neural effect produced no correction");
         if (output.correction != nil) {
            std::vector<_Float16> values = read_color(device, queue, output.correction);
            for (_Float16 value : values) {
               expect(std::isfinite(float(value)), "temporal neural correction is nonfinite");
            }
         }

         ps_neural_effect_reset(effect);
         params.neuralTemporal = 0.0f;
         params.neuralStrictRange = 1.0f;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 5, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "range-gated neural command buffer failed");
         expect(output.active, "range-gated neural effect produced no target");
         if (output.correction != nil) {
            std::vector<_Float16> values = read_color(device, queue, output.correction);
            size_t accepted = 0;
            for (size_t index = 3; index < values.size(); index += 4) {
               accepted += values[index] > 0.5f ? 1 : 0;
            }
            std::printf("Strict range accepted=%zu\n", accepted);
            expect(accepted > 0 && accepted < width * height / 2,
                   "strict trained range did not separate supported and unsupported pixels");
         }

         ps_neural_effect_reset(effect);
         params.neuralStrictRange = 0.0f;
         params.neuralTemporal = 1.0f;
         params.neuralHistoryWeight = 0.95f;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 10, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "temporal history prime failed");
         std::vector<_Float16> history = read_color(device, queue, output.correction);

         constexpr NSUInteger changed_x = 40;
         constexpr NSUInteger changed_y = 10;
         _Float16 changed_color[4] = {static_cast<_Float16>(0.51f), static_cast<_Float16>(0.51f),
                                      static_cast<_Float16>(0.51f), static_cast<_Float16>(1.0f)};
         [source replaceRegion:MTLRegionMake2D(changed_x, changed_y, 1, 1)
                   mipmapLevel:0
                     withBytes:changed_color
                   bytesPerRow:sizeof(changed_color)];

         PSFrameCamera moved_camera = make_camera();
         constexpr float yaw = 0.005f;
         constexpr float camera_z = 0.005f;
         float yaw_cos = std::cos(yaw);
         float yaw_sin = std::sin(yaw);
         moved_camera.worldToView[0] = yaw_cos;
         moved_camera.worldToView[2] = -yaw_sin;
         moved_camera.worldToView[8] = yaw_sin;
         moved_camera.worldToView[10] = yaw_cos;
         moved_camera.worldToView[11] = -camera_z;
         float projection_x = std::tan(moved_camera.verticalFovRadians * 0.5f) * moved_camera.aspect;
         for (NSUInteger y = 0; y < height * 3 / 4; y++) {
            for (NSUInteger x = 0; x < width; x++) {
               float uv_x = (static_cast<float>(x) + 0.5f) / static_cast<float>(width);
               float ndc_x = uv_x * 2.0f - 1.0f;
               float ray_x = yaw_cos * ndc_x * projection_x + yaw_sin;
               float ray_z = -yaw_sin * ndc_x * projection_x + yaw_cos;
               float view_z = (5.0f - camera_z) * (ray_x * yaw_sin + ray_z * yaw_cos) / ray_z;
               depths[y * width + x] = (near_plane * far_plane / view_z - near_plane) / (far_plane - near_plane);
            }
         }
         [depth replaceRegion:MTLRegionMake2D(0, 0, width, height)
                  mipmapLevel:0
                    withBytes:depths.data()
                  bytesPerRow:width * sizeof(float)];
         camera = moved_camera;

         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 11, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "temporal history reprojection failed");
         std::vector<_Float16> stabilized = read_color(device, queue, output.correction);

         ps_neural_effect_reset(effect);
         params.neuralTemporal = 0.0f;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 12, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "temporal current-frame control failed");
         std::vector<_Float16> current = read_color(device, queue, output.correction);

         size_t changed_pixel = (changed_y * width + changed_x) * 4;
         auto pixel_delta = [&](const std::vector<_Float16> &left, const std::vector<_Float16> &right) {
            float delta = 0.0f;
            for (size_t channel = 0; channel < 3; channel++) {
               delta = std::max(delta, std::fabs(float(left[changed_pixel + channel])
                                                 - float(right[changed_pixel + channel])));
            }
            return delta;
         };
         float history_delta = pixel_delta(stabilized, history);
         float current_delta = pixel_delta(stabilized, current);
         float raw_delta = pixel_delta(history, current);
         expect(current_delta > 1.0e-5f, "temporal history did not affect the reprojected pixel");
         expect(history_delta < raw_delta, "temporal history was not retained at a valid reprojection");
         std::printf("Temporal reprojection historyDelta=%.8f currentDelta=%.8f rawDelta=%.8f\n",
                     history_delta, current_delta, raw_delta);

         auto set_changed_color = [&](float value) {
            _Float16 color[4] = {static_cast<_Float16>(value), static_cast<_Float16>(value),
                                 static_cast<_Float16>(value), static_cast<_Float16>(1.0f)};
            [source replaceRegion:MTLRegionMake2D(changed_x, changed_y, 1, 1)
                      mipmapLevel:0
                        withBytes:color
                      bytesPerRow:sizeof(color)];
         };
         params.neuralAdaptive = 0.0f;
         params.neuralRenderScale = 1.0f;
         params.neuralTemporal = 0.0f;
         params.neuralStrictRange = 0.0f;
         for (int frequency = 2; frequency <= 3; frequency++) {
            ps_neural_effect_reset(effect);
            params.neuralFrequency = static_cast<float>(frequency);
            unsigned int token = static_cast<unsigned int>(30 + frequency * 10);
            command = [queue commandBuffer];
            output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                             width, height, YES, token, &camera, &params);
            [command commit];
            [command waitUntilCompleted];
            require(command.status == MTLCommandBufferStatusCompleted, "cadence prime failed");
            std::vector<_Float16> first = read_color(device, queue, output.correction);

            set_changed_color(frequency == 2 ? 0.7f : 0.5f);
            bool skipped_frames_match = true;
            for (int step = 1; step < frequency; step++) {
               command = [queue commandBuffer];
               output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                                width, height, YES, token + static_cast<unsigned int>(step), &camera, &params);
               [command commit];
               [command waitUntilCompleted];
               require(command.status == MTLCommandBufferStatusCompleted, "cadence skip failed");
               std::vector<_Float16> skipped = read_color(device, queue, output.correction);
               skipped_frames_match = skipped_frames_match && skipped == first;
            }
            expect(skipped_frames_match, "stationary cadence did not reuse the last inference");

            unsigned int refresh_token = token + static_cast<unsigned int>(frequency);
            command = [queue commandBuffer];
            output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                             width, height, YES, refresh_token, &camera, &params);
            [command commit];
            [command waitUntilCompleted];
            require(command.status == MTLCommandBufferStatusCompleted, "cadence refresh failed");
            std::vector<_Float16> refreshed = read_color(device, queue, output.correction);
            expect(refreshed != first, "stationary cadence froze after its first skipped frame");

            set_changed_color(0.4f);
            command = [queue commandBuffer];
            output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                             width, height, YES, refresh_token, &camera, &params);
            [command commit];
            [command waitUntilCompleted];
            require(command.status == MTLCommandBufferStatusCompleted, "present-token cache control failed");
            std::vector<_Float16> cached = read_color(device, queue, output.correction);
            expect(cached == refreshed, "repeated present token encoded a second neural inference");
         }

         ps_neural_effect_reset(effect);
         params.neuralFrequency = 1.0f;
         params.neuralRenderScale = 0.5f;
         command = [queue commandBuffer];
         output = ps_neural_effect_encode(effect, command, source, depth, visibility,
                                          width, height, YES, 70, &camera, &params);
         [command commit];
         [command waitUntilCompleted];
         require(command.status == MTLCommandBufferStatusCompleted, "half-resolution neural control failed");
         expect(output.active && output.width == width / 2 && output.height == height / 2,
                "half-resolution neural target has the wrong size");
         if (output.correction != nil) {
            std::vector<_Float16> values = read_color(device, queue, output.correction);
            float maximum = 0.0f;
            for (size_t index = 0; index < values.size(); index += 4) {
               maximum = std::max(maximum, std::fabs(float(values[index])));
               maximum = std::max(maximum, std::fabs(float(values[index + 1])));
               maximum = std::max(maximum, std::fabs(float(values[index + 2])));
            }
            expect(maximum > 1.0e-5f, "half-resolution neural path produced an all-zero correction");

            PSParams composite_params = params;
            composite_params.depthValid = 1.0f;
            composite_params.neuralEnabled = 1.0f;
            composite_params.neuralStrictRange = 1.0f;
            composite_params.neuralDebugView = 3.0f;
            std::vector<_Float16> coverage = render_composite(device, queue, pipelines, source, depth,
                                                              output.correction, composite_params);
            bool binary_coverage = true;
            size_t nonbinary_coverage = 0;
            for (size_t index = 0; index < coverage.size(); index += 4) {
               float alpha = float(coverage[index]);
               bool binary = alpha < 1.0e-6f || alpha > 1.0f - 1.0e-6f;
               binary_coverage = binary_coverage && binary;
               nonbinary_coverage += binary ? 0 : 1;
            }
            std::printf("Strict upsample nonbinary=%zu\n", nonbinary_coverage);
            expect(binary_coverage, "strict neural upsample blended rejected pixel coverage");
         }

         ps_neural_effect_destroy(effect);
         ps_render_pipeline_set_reset(&pipelines);
      } catch (const std::exception &error) {
         std::fprintf(stderr, "%s\n", error.what());
         return 1;
      }

      if (g_failures != 0) {
         std::fprintf(stderr, "%d neural check(s) failed\n", g_failures);
         return 1;
      }
      std::printf("OK: trained neural inference, temporal path and fail-open controls\n");
      return 0;
   }
}
