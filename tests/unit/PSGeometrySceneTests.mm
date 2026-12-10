#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unistd.h>

#include "PSDiagnostics.h"
#include "PSGeometryCapture.h"
#include "PSGeometryScene.h"
#include "PSRayFrame.h"
#include "PSSceneDetect.h"

// The scene collector on the machine's own GPU, driven the way the encoder hooks drive it.
// The scene is built like Roblox's: positions in one pooled buffer as packed float3 with a
// base vertex per draw, indices in another, the view-projection matrix in slot 0, a 3x4
// object transform in slot 1 and the part color in slot 11. Draws that must not become
// geometry are made on purpose: instanced, odd vertex layouts, other primitives, a broken
// transform, a second camera, an encoder that is not the scene and one that is PrismShade's.
// Instanced parts are drawn the way the game does: a u32 per instance in slot 19 indexing a table
// of 112-byte records in slot 9, with a base instance, and remembered after the camera leaves them.

namespace {

constexpr float kPitch = 0.2617994f;
constexpr float kVerticalFov = 1.2217305f;
constexpr float kAspect = 1920.0f / 1018.0f;
constexpr float kNear = 0.1f;

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message.c_str());
      g_failures++;
   }
}

bool near(float value, float expected, float tolerance) {
   return std::fabs(value - expected) <= tolerance;
}

NSString *const kShaderSource = @
   "#include <metal_stdlib>\n"
   "using namespace metal;\n"
   "struct In { float3 position [[attribute(0)]]; };\n"
   "vertex float4 scene_vertex(In in [[stage_in]], constant float4 *vp [[buffer(0)]],\n"
   "                           constant float4 *object [[buffer(1)]]) {\n"
   "   float3 world = float3(dot(object[0].xyz, in.position) + object[0].w,\n"
   "                         dot(object[1].xyz, in.position) + object[1].w,\n"
   "                         dot(object[2].xyz, in.position) + object[2].w);\n"
   "   float4 p = float4(world, 1.0);\n"
   "   return float4(dot(vp[0], p), dot(vp[1], p), dot(vp[2], p), dot(vp[3], p));\n"
   "}\n"
   "fragment float4 scene_fragment() { return float4(1.0); }\n";

enum class Layout { mesh, instanced, extraStream, interleaved, parts };

id<MTLRenderPipelineState> make_pipeline(id<MTLDevice> device, id<MTLLibrary> library, Layout layout) {
   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];

   descriptor.vertexFunction = [library newFunctionWithName:@"scene_vertex"];
   descriptor.fragmentFunction = [library newFunctionWithName:@"scene_fragment"];
   descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

   if (layout == Layout::parts) {
      descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
      descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
   }

   MTLVertexDescriptor *vertex = [MTLVertexDescriptor vertexDescriptor];

   vertex.attributes[0].format = MTLVertexFormatFloat3;
   vertex.attributes[0].offset = 0;
   vertex.attributes[0].bufferIndex = 16;

   if (layout == Layout::interleaved) {
      vertex.layouts[16].stride = 36;
      vertex.attributes[4].format = MTLVertexFormatFloat2;
      vertex.attributes[4].offset = 12;
      vertex.attributes[4].bufferIndex = 16;
   } else {
      vertex.layouts[16].stride = 12;
      vertex.layouts[16].stepFunction = MTLVertexStepFunctionPerVertex;
      vertex.layouts[17].stride = layout == Layout::extraStream ? 24 : 16;
      vertex.attributes[2].format = MTLVertexFormatUChar4Normalized;
      vertex.attributes[2].offset = 0;
      vertex.attributes[2].bufferIndex = 17;
      vertex.attributes[4].format = MTLVertexFormatFloat2;
      vertex.attributes[4].offset = 8;
      vertex.attributes[4].bufferIndex = 17;
   }

   if (layout == Layout::extraStream) {
      vertex.attributes[8].format = MTLVertexFormatUChar4;
      vertex.attributes[8].offset = 16;
      vertex.attributes[8].bufferIndex = 17;
      vertex.attributes[9].format = MTLVertexFormatUChar4;
      vertex.attributes[9].offset = 20;
      vertex.attributes[9].bufferIndex = 17;
   }

   if (layout == Layout::instanced || layout == Layout::parts) {
      vertex.layouts[19].stride = 4;
      vertex.layouts[19].stepFunction = MTLVertexStepFunctionPerInstance;
      vertex.attributes[12].format = MTLVertexFormatUInt;
      vertex.attributes[12].offset = 0;
      vertex.attributes[12].bufferIndex = 19;
   }

   descriptor.vertexDescriptor = vertex;

   NSError *error = nil;
   id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];

   if (pipeline == nil) {
      std::fprintf(stderr, "pipeline failed: %s\n", error.localizedDescription.UTF8String);
   }

   return pipeline;
}

void make_view_projection(float matrix[16], float translation_x) {
   float sine = std::sin(kPitch);
   float cosine = std::cos(kPitch);
   float x_axis[4] = {1.0f, 0.0f, 0.0f, translation_x};
   float y_axis[4] = {0.0f, cosine, -sine, -4.576f};
   float z_axis[4] = {0.0f, -sine, -cosine, 20.0f};
   float projection_y = 1.0f / std::tan(kVerticalFov * 0.5f);
   float projection_x = projection_y / kAspect;

   for (int index = 0; index < 4; index++) {
      matrix[index] = projection_x * x_axis[index];
      matrix[4 + index] = projection_y * y_axis[index];
      matrix[8 + index] = -1e-6f * z_axis[index] + (index == 3 ? kNear : 0.0f);
      matrix[12 + index] = z_axis[index];
   }
}

struct Scene {
   id<MTLBuffer> positions;
   id<MTLBuffer> normals;
   id<MTLBuffer> indices;
   id<MTLBuffer> constants;
   NSUInteger view_projection_offset;
   NSUInteger second_view_projection_offset;
   NSUInteger object_offsets[4];
   NSUInteger material_offset;
   id<MTLBuffer> part_ids;
   id<MTLBuffer> part_table;
};

constexpr uint32_t kPartRecordCount = 16;
constexpr uint32_t kPartRecordFloats = 28;

constexpr NSUInteger kPoolJunkVertices = 4;
constexpr NSUInteger kCubeVertices = 8;
constexpr NSUInteger kIndexJunkBytes = 24;
constexpr uint32_t kCubeIndexCount = 36;

Scene make_scene(id<MTLDevice> device) {
   Scene scene = {};

   float positions[(kPoolJunkVertices + kCubeVertices) * 3] = {0};

   for (NSUInteger vertex = 0; vertex < kCubeVertices; vertex++) {
      positions[(kPoolJunkVertices + vertex) * 3 + 0] = (vertex & 1) ? 1.0f : -1.0f;
      positions[(kPoolJunkVertices + vertex) * 3 + 1] = (vertex & 2) ? 1.0f : -1.0f;
      positions[(kPoolJunkVertices + vertex) * 3 + 2] = (vertex & 4) ? 1.0f : -1.0f;
   }

   uint16_t indices[kIndexJunkBytes / 2 + kCubeIndexCount] = {0};

   for (uint32_t index = 0; index < kCubeIndexCount; index++) {
      indices[kIndexJunkBytes / 2 + index] = static_cast<uint16_t>(index % kCubeVertices);
   }

   scene.positions = [device newBufferWithBytes:positions length:sizeof(positions) options:MTLResourceStorageModeShared];
   scene.indices = [device newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];
   scene.normals = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
   scene.constants = [device newBufferWithLength:8192 options:MTLResourceStorageModeShared];

   uint8_t *bytes = static_cast<uint8_t *>(scene.constants.contents);

   std::memset(bytes, 0, 8192);

   scene.view_projection_offset = 256;
   scene.second_view_projection_offset = 512;

   float view_projection[16];
   float second_view_projection[16];

   make_view_projection(view_projection, -3.279f);
   make_view_projection(second_view_projection, -9.0f);
   std::memcpy(bytes + scene.view_projection_offset, view_projection, sizeof(view_projection));
   std::memcpy(bytes + scene.second_view_projection_offset, second_view_projection, sizeof(second_view_projection));

   float objects[4][12] = {
      {2, 0, 0, 1, 0, 3, 0, 2, 0, 0, 4, -23.79f},
      {1, 0, 0, -5, 0, 1, 0, 0.5f, 0, 0, 1, -30},
      {1, 0, 0, 8, 0, 1, 0, 1, 0, 0, 1, -26},
      {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
   };

   for (int index = 0; index < 4; index++) {
      scene.object_offsets[index] = 1024 + static_cast<NSUInteger>(index) * 256;
      std::memcpy(bytes + scene.object_offsets[index], objects[index], sizeof(objects[index]));
   }

   float material[4] = {0.639f, 0.635f, 0.647f, 1.0f};

   scene.material_offset = 2560;
   std::memcpy(bytes + scene.material_offset, material, sizeof(material));

   uint32_t ids[8] = {0, 5, 7, 9, 5, 0, 0, 0};

   scene.part_ids = [device newBufferWithBytes:ids length:sizeof(ids) options:MTLResourceStorageModeShared];
   scene.part_table = [device newBufferWithLength:kPartRecordCount * kPartRecordFloats * sizeof(float)
                                          options:MTLResourceStorageModeShared];

   return scene;
}

void bind_mesh(id<MTLRenderCommandEncoder> encoder, const Scene &scene, NSUInteger view_projection_offset) {
   [encoder setVertexBuffer:scene.positions offset:0 atIndex:16];
   [encoder setVertexBuffer:scene.normals offset:0 atIndex:17];
   [encoder setVertexBuffer:scene.constants offset:view_projection_offset atIndex:0];
   [encoder setVertexBuffer:scene.constants offset:scene.material_offset atIndex:11];
}

void draw_cube(id<MTLRenderCommandEncoder> encoder, const Scene &scene, NSUInteger object_offset, NSUInteger instances,
               NSInteger base_vertex, MTLPrimitiveType primitive) {
   [encoder setVertexBuffer:scene.constants offset:object_offset atIndex:1];
   [encoder drawIndexedPrimitives:primitive
                       indexCount:kCubeIndexCount
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:scene.indices
                indexBufferOffset:kIndexJunkBytes
                    instanceCount:instances
                       baseVertex:base_vertex
                     baseInstance:0];
}

// Writes a part: rotation rows, translation in the fourth column, size, color and alpha.
void write_part(const Scene &scene, uint32_t slot, float translation_x, float size, float alpha, bool valid) {
   float *record = static_cast<float *>(scene.part_table.contents) + slot * kPartRecordFloats;

   std::memset(record, 0, kPartRecordFloats * sizeof(float));

   if (valid) {
      record[0] = 1.0f;
      record[5] = 1.0f;
      record[10] = 1.0f;
   }

   record[3] = translation_x;
   record[7] = 1.0f;
   record[11] = -26.0f;
   record[12] = size;
   record[13] = size;
   record[14] = size;
   record[16] = 0.2f;
   record[17] = 0.4f;
   record[18] = 0.6f;
   record[19] = alpha;
}

void draw_parts(id<MTLRenderCommandEncoder> encoder, const Scene &scene, NSUInteger instances,
                NSUInteger base_instance, NSUInteger view_projection_offset) {
   [encoder setVertexBuffer:scene.positions offset:0 atIndex:16];
   [encoder setVertexBuffer:scene.constants offset:view_projection_offset atIndex:0];
   [encoder setVertexBuffer:scene.part_ids offset:0 atIndex:19];
   [encoder setVertexBuffer:scene.part_table offset:0 atIndex:9];
   [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:kCubeIndexCount
                        indexType:MTLIndexTypeUInt16
                      indexBuffer:scene.indices
                indexBufferOffset:kIndexJunkBytes
                    instanceCount:instances
                       baseVertex:kPoolJunkVertices
                     baseInstance:base_instance];
}

id<MTLRenderCommandEncoder> begin_encoder(id<MTLCommandBuffer> command_buffer, MTLRenderPassDescriptor *pass,
                                          bool scene_pass) {
   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];

   ps_geometry_capture_install(encoder);
   ps_geometry_capture_begin_encoder(encoder, pass, scene_pass);

   return encoder;
}

id<MTLTexture> make_multisample_target(id<MTLDevice> device, MTLPixelFormat format, NSUInteger samples) {
   MTLTextureDescriptor *descriptor = [[MTLTextureDescriptor alloc] init];

   descriptor.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
   descriptor.pixelFormat = format;
   descriptor.width = 1280;
   descriptor.height = 688;
   descriptor.sampleCount = samples;
   descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
   descriptor.storageMode = MTLStorageModePrivate;

   return [device newTextureWithDescriptor:descriptor];
}

// Roblox's first scene pass clears and stores the multisampled target without a resolve, so only
// the pass after it carries the signature the grade looks for. The collector needs both.
void check_scene_geometry_signature(id<MTLDevice> device) {
   id<MTLTexture> color = make_multisample_target(device, MTLPixelFormatRGB10A2Unorm, 4);
   id<MTLTexture> depth = make_multisample_target(device, MTLPixelFormatDepth32Float, 4);
   id<MTLTexture> resolve = make_multisample_target(device, MTLPixelFormatRGB10A2Unorm, 1);
   id<MTLTexture> ui = make_multisample_target(device, MTLPixelFormatBGRA8Unorm, 1);

   MTLRenderPassDescriptor *clear_pass = [MTLRenderPassDescriptor renderPassDescriptor];

   clear_pass.colorAttachments[0].texture = color;
   clear_pass.colorAttachments[0].loadAction = MTLLoadActionClear;
   clear_pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   clear_pass.depthAttachment.texture = depth;

   expect(!ps_signature_is_scene(color, clear_pass), "a pass that does not resolve is not the gradeable scene");
   expect(ps_signature_is_scene_geometry(color, clear_pass), "a pass that does not resolve still draws the scene");

   MTLRenderPassDescriptor *resolve_pass = [MTLRenderPassDescriptor renderPassDescriptor];

   resolve_pass.colorAttachments[0].texture = color;
   resolve_pass.colorAttachments[0].resolveTexture = resolve;
   resolve_pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
   resolve_pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
   resolve_pass.depthAttachment.texture = depth;

   expect(ps_signature_is_scene(color, resolve_pass), "the resolving pass is the gradeable scene");
   expect(ps_signature_is_scene_geometry(color, resolve_pass), "the resolving pass draws the scene");

   MTLRenderPassDescriptor *depthless_pass = [MTLRenderPassDescriptor renderPassDescriptor];

   depthless_pass.colorAttachments[0].texture = color;
   depthless_pass.colorAttachments[0].loadAction = MTLLoadActionClear;
   depthless_pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   expect(!ps_signature_is_scene_geometry(color, depthless_pass), "a pass without depth does not draw the 3D scene");

   MTLRenderPassDescriptor *ui_pass = [MTLRenderPassDescriptor renderPassDescriptor];

   ui_pass.colorAttachments[0].texture = ui;
   ui_pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
   ui_pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   ui_pass.depthAttachment.texture = depth;

   expect(!ps_signature_is_scene_geometry(ui, ui_pass), "an interface pass does not draw the 3D scene");
}

}

int main(void) {
   @autoreleasepool {
      setenv("PS_GEOMETRY_CAPTURE", "1", 1);

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::printf("no Metal device, the geometry scene test is skipped\n");

         return 0;
      }

      check_scene_geometry_signature(device);

      ps_geometry_capture_install_device_hooks();

      NSError *error = nil;
      id<MTLLibrary> library = [device newLibraryWithSource:kShaderSource options:nil error:&error];

      if (library == nil) {
         std::fprintf(stderr, "the test shader did not compile: %s\n", error.localizedDescription.UTF8String);

         return 1;
      }

      id<MTLRenderPipelineState> mesh_pipeline = make_pipeline(device, library, Layout::mesh);
      id<MTLRenderPipelineState> instanced_pipeline = make_pipeline(device, library, Layout::instanced);
      id<MTLRenderPipelineState> extra_pipeline = make_pipeline(device, library, Layout::extraStream);
      id<MTLRenderPipelineState> interleaved_pipeline = make_pipeline(device, library, Layout::interleaved);

      if (mesh_pipeline == nil || instanced_pipeline == nil || extra_pipeline == nil || interleaved_pipeline == nil) {
         return 1;
      }

      Scene scene = make_scene(device);

      MTLTextureDescriptor *target_descriptor =
         [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:48 mipmapped:NO];

      target_descriptor.usage = MTLTextureUsageRenderTarget;
      target_descriptor.storageMode = MTLStorageModePrivate;

      id<MTLTexture> target = [device newTextureWithDescriptor:target_descriptor];
      MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

      pass.colorAttachments[0].texture = target;
      pass.colorAttachments[0].loadAction = MTLLoadActionClear;
      pass.colorAttachments[0].storeAction = MTLStoreActionStore;

      id<MTLCommandQueue> queue = [device newCommandQueue];

      PSRayFrame frame;

      ps_geometry_scene_set_wanted(false);

      {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, pass, true);

         [encoder setRenderPipelineState:mesh_pipeline];
         bind_mesh(encoder, scene, scene.view_projection_offset);
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         expect(!ps_geometry_scene_take(&frame, 0, 0), "nothing is collected while the renderer is not asking for a frame");
      }

      {
         PSFrameCamera camera;

         expect(!ps_geometry_scene_latest_camera(&camera, 60000), "no camera is read while nobody asked for one");

         ps_geometry_scene_set_camera_wanted(PSCameraRequester::effects, true);

         id<MTLCommandBuffer> not_scene = [queue commandBuffer];
         id<MTLRenderCommandEncoder> other = begin_encoder(not_scene, pass, false);

         [other setRenderPipelineState:mesh_pipeline];
         bind_mesh(other, scene, scene.view_projection_offset);
         draw_cube(other, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [other endEncoding];
         [not_scene commit];
         [not_scene waitUntilCompleted];

         expect(!ps_geometry_scene_latest_camera(&camera, 60000), "an encoder that is not the scene gives no camera");

         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, pass, true);

         [encoder setRenderPipelineState:mesh_pipeline];
         bind_mesh(encoder, scene, scene.view_projection_offset);
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         expect(ps_geometry_scene_latest_camera(&camera, 60000), "the scene's camera is read while it is asked for");
         expect(camera.valid, "the camera it reads is valid");
         expect(near(camera.verticalFovRadians, kVerticalFov, 1e-3f),
                "the measured vertical field of view is the scene's " + std::to_string(camera.verticalFovRadians));
         expect(near(camera.nearPlane, kNear, 1e-3f), "the measured near plane is the scene's " + std::to_string(camera.nearPlane));
         expect(!ps_geometry_scene_take(&frame, 0, 0), "asking for the camera alone collects no geometry");

         usleep(30000);
         expect(!ps_geometry_scene_latest_camera(&camera, 5), "a camera older than the limit is not offered");
         expect(ps_geometry_scene_latest_camera(&camera, 60000), "the same camera is offered under a longer limit");

         id<MTLCommandBuffer> next_frame = [queue commandBuffer];
         id<MTLRenderCommandEncoder> again = begin_encoder(next_frame, pass, true);

         [again setRenderPipelineState:mesh_pipeline];
         bind_mesh(again, scene, scene.view_projection_offset);
         draw_cube(again, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [again endEncoding];
         [next_frame commit];
         [next_frame waitUntilCompleted];

         expect(ps_geometry_scene_latest_camera(&camera, 5), "a camera that holds still is read again by the next encoder");

         ps_geometry_scene_set_camera_wanted(PSCameraRequester::present, true);
         ps_geometry_scene_set_camera_wanted(PSCameraRequester::effects, false);
         expect(ps_geometry_scene_latest_camera(&camera, 60000), "one requester stopping keeps the camera for another");

         ps_geometry_scene_set_camera_wanted(PSCameraRequester::present, false);
         expect(!ps_geometry_scene_latest_camera(&camera, 60000), "the last requester stopping forgets the camera");

         id<MTLCommandBuffer> unasked = [queue commandBuffer];
         id<MTLRenderCommandEncoder> after_off = begin_encoder(unasked, pass, true);

         [after_off setRenderPipelineState:mesh_pipeline];
         bind_mesh(after_off, scene, scene.view_projection_offset);
         draw_cube(after_off, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [after_off endEncoding];
         [unasked commit];
         [unasked waitUntilCompleted];

         expect(!ps_geometry_scene_latest_camera(&camera, 60000), "drawing after the request ended reads no camera");

         // The draws above count toward the next frame's pipeline tally; start that frame clean.
         (void)ps_geometry_scene_take(&frame, 0, 0);
      }

      ps_geometry_scene_set_wanted(true);

      {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

         // The game's scene encoder: three accepted draws of two meshes, and one draw of each kind that must not count.
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, pass, true);

         [encoder setRenderPipelineState:mesh_pipeline];
         bind_mesh(encoder, scene, scene.view_projection_offset);
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         draw_cube(encoder, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);

         // The same bytes as a transform, bound inline the way a small constant block is.
         float inline_object[12] = {1, 0, 0, 8, 0, 1, 0, 1, 0, 0, 1, -26};
         [encoder setVertexBytes:inline_object length:sizeof(inline_object) atIndex:1];
         [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexCount:kCubeIndexCount
                              indexType:MTLIndexTypeUInt16
                            indexBuffer:scene.indices
                      indexBufferOffset:kIndexJunkBytes
                          instanceCount:1
                             baseVertex:kPoolJunkVertices
                           baseInstance:0];

         // A second mesh of the same pool: another base vertex.
         draw_cube(encoder, scene, scene.object_offsets[1], 1, 0, MTLPrimitiveTypeTriangle);

         // Must not count: two instances, lines, a transform with no volume, and a second camera.
         draw_cube(encoder, scene, scene.object_offsets[0], 2, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeLine);
         draw_cube(encoder, scene, scene.object_offsets[3], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder setVertexBuffer:scene.constants offset:scene.second_view_projection_offset atIndex:0];
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);

         // Must not count: pipelines that are not plain meshes.
         bind_mesh(encoder, scene, scene.view_projection_offset);
         [encoder setRenderPipelineState:instanced_pipeline];
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder setRenderPipelineState:extra_pipeline];
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder setRenderPipelineState:interleaved_pipeline];
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder endEncoding];

         // An encoder that is not the scene: its meshes must not be collected.
         id<MTLRenderCommandEncoder> other = begin_encoder(command_buffer, pass, false);

         [other setRenderPipelineState:mesh_pipeline];
         bind_mesh(other, scene, scene.view_projection_offset);
         draw_cube(other, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         draw_cube(other, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [other endEncoding];

         // PrismShade's own scene-shaped encoder, inside its bracket.
         {
            PSGeometryOwnWork own_work;
            id<MTLRenderCommandEncoder> own = begin_encoder(command_buffer, pass, true);

            [own setRenderPipelineState:mesh_pipeline];
            bind_mesh(own, scene, scene.view_projection_offset);
            draw_cube(own, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
            [own endEncoding];
         }

         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         bool taken = ps_geometry_scene_take(&frame, 0, 0);

         expect(taken, "a frame with a valid camera and instances is handed over");
         expect(frame.camera.valid, "the frame's camera is valid");
         expect(near(frame.camera.verticalFovRadians, kVerticalFov, 1e-4f), "the camera's field of view is recovered");
         expect(near(frame.camera.nearPlane, kNear, 1e-4f), "the camera's near plane is recovered");
         expect(frame.instances.size() == 4, "four draws became instances, got " + std::to_string(frame.instances.size()));
         expect(frame.meshes.size() == 2, "the four draws share two meshes, got " + std::to_string(frame.meshes.size()));

         const PSRayFrameStats &stats = frame.stats;

         expect(stats.accepted == 4, "four draws accepted");
         expect(stats.rejectedInstanced == 2, "the two-instance draw and the instanced pipeline are refused as instanced, got " +
                                                 std::to_string(stats.rejectedInstanced));
         expect(stats.rejectedPrimitive == 1, "the line draw is refused");
         expect(stats.rejectedConstants == 1, "the transform with no volume is refused");
         expect(stats.rejectedCamera == 1, "the draw under a second camera is refused");
         expect(stats.rejectedPipeline == 2, "the extra-stream and interleaved pipelines are refused, got " +
                                                std::to_string(stats.rejectedPipeline));
         expect(stats.pipelineClassCounts[PSScenePipelineMesh] == 8, "eight mesh-pipeline draws were seen on the scene encoder, got " +
                                                                           std::to_string(stats.pipelineClassCounts[PSScenePipelineMesh]));

         if (frame.meshes.size() == 2 && frame.instances.size() == 4) {
            const PSRayMesh &first = frame.meshes[0];

            expect(first.positions == scene.positions, "the mesh keeps the pooled position buffer");
            expect(first.indices == scene.indices, "the mesh keeps the index buffer");
            expect(first.baseVertex == static_cast<int32_t>(kPoolJunkVertices), "the base vertex is kept");
            expect(first.indexOffset == kIndexJunkBytes, "the index byte offset is kept");
            expect(first.indexCount == kCubeIndexCount, "the index count is kept");
            expect(!first.indexIs32Bit, "the indices are 16 bit");
            expect(frame.meshes[1].baseVertex == 0, "the second mesh has its own base vertex");

            expect(frame.instances[0].mesh == 0 && frame.instances[1].mesh == 0 && frame.instances[2].mesh == 0
                      && frame.instances[3].mesh == 1,
                   "instances point at their meshes");
            expect(near(frame.instances[0].objectToWorld[0], 2.0f, 1e-6f) && near(frame.instances[0].objectToWorld[11], -23.79f, 1e-4f),
                   "the first transform is the one bound as a buffer");
            expect(near(frame.instances[1].objectToWorld[3], -5.0f, 1e-6f), "the second transform is the second buffer offset");
            expect(near(frame.instances[2].objectToWorld[3], 8.0f, 1e-6f) && near(frame.instances[2].objectToWorld[11], -26.0f, 1e-6f),
                   "a transform bound inline is read from the bytes");
            expect(near(frame.instances[0].albedo[0], 0.639f, 1e-5f) && near(frame.instances[0].albedo[2], 0.647f, 1e-5f),
                   "the albedo is the first three material floats");
         }
      }

      expect(!ps_geometry_scene_take(&frame, 0, 0), "a second take with nothing new returns no frame");

      ps_geometry_scene_set_wanted(true);

      {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, pass, true);

         [encoder setRenderPipelineState:mesh_pipeline];
         bind_mesh(encoder, scene, scene.view_projection_offset);
         draw_cube(encoder, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         ps_geometry_scene_set_wanted(false);

         expect(!ps_geometry_scene_take(&frame, 0, 0), "turning the request off drops what was collected");
      }

      // Instanced parts: the pipeline the game draws its world with.
      id<MTLRenderPipelineState> parts_pipeline = make_pipeline(device, library, Layout::parts);

      if (parts_pipeline == nil) {
         return 1;
      }

      MTLTextureDescriptor *parts_color_descriptor =
         [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:64 height:48 mipmapped:NO];
      MTLTextureDescriptor *parts_depth_descriptor =
         [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:64 height:48 mipmapped:NO];
      MTLTextureDescriptor *small_descriptor =
         [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:32 height:24 mipmapped:NO];

      parts_color_descriptor.usage = MTLTextureUsageRenderTarget;
      parts_color_descriptor.storageMode = MTLStorageModePrivate;
      parts_depth_descriptor.usage = MTLTextureUsageRenderTarget;
      parts_depth_descriptor.storageMode = MTLStorageModePrivate;
      small_descriptor.usage = MTLTextureUsageRenderTarget;
      small_descriptor.storageMode = MTLStorageModePrivate;

      MTLRenderPassDescriptor *parts_pass = [MTLRenderPassDescriptor renderPassDescriptor];

      parts_pass.colorAttachments[0].texture = [device newTextureWithDescriptor:parts_color_descriptor];
      parts_pass.colorAttachments[0].loadAction = MTLLoadActionClear;
      parts_pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      parts_pass.depthAttachment.texture = [device newTextureWithDescriptor:parts_depth_descriptor];
      parts_pass.depthAttachment.loadAction = MTLLoadActionClear;
      parts_pass.depthAttachment.storeAction = MTLStoreActionStore;

      MTLRenderPassDescriptor *small_pass = [MTLRenderPassDescriptor renderPassDescriptor];

      small_pass.colorAttachments[0].texture = [device newTextureWithDescriptor:small_descriptor];
      small_pass.colorAttachments[0].loadAction = MTLLoadActionClear;
      small_pass.colorAttachments[0].storeAction = MTLStoreActionStore;

      ps_geometry_scene_set_wanted(true);
      ps_geometry_scene_forget_parts();

      write_part(scene, 5, 10.0f, 2.0f, 1.0f, true);
      write_part(scene, 7, 11.0f, 2.0f, 1.0f, false);
      write_part(scene, 9, 12.0f, 2.0f, 0.5f, true);

      auto submit_parts = [&](NSUInteger instances, NSUInteger base_instance) {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, parts_pass, true);

         [encoder setRenderPipelineState:parts_pipeline];
         draw_parts(encoder, scene, instances, base_instance, scene.view_projection_offset);
         [encoder endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];
      };

      auto submit_mesh = [&]() {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, parts_pass, true);

         // A different pipeline in the same pass format: the plain mesh the retained parts ride along with.
         [encoder setRenderPipelineState:mesh_pipeline];
         bind_mesh(encoder, scene, scene.view_projection_offset);
         draw_cube(encoder, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [encoder endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];
      };

      // Three instances starting at base instance 1 read ids 5, 7 and 9: one good part, one with no
      // rotation, one translucent.
      submit_parts(3, 1);

      bool parts_taken = ps_geometry_scene_take(&frame, 0, 0);

      expect(parts_taken, "a frame of parts alone is handed over");
      expect(frame.stats.partDraws == 1, "one parts draw was recorded, got " + std::to_string(frame.stats.partDraws));
      expect(frame.stats.partsDrawn == 2, "two table records were usable, got " + std::to_string(frame.stats.partsDrawn));
      expect(frame.stats.partsInvalid == 1, "the record with no rotation is refused, got " + std::to_string(frame.stats.partsInvalid));
      expect(frame.stats.partsTranslucent == 1, "the translucent part is left out, got " + std::to_string(frame.stats.partsTranslucent));
      expect(frame.stats.partsPlaced == 1 && frame.instances.size() == 1,
             "one part was placed, got " + std::to_string(frame.instances.size()));
      expect(frame.stats.partsKnown == 2, "both usable parts are remembered, got " + std::to_string(frame.stats.partsKnown));
      expect(frame.stats.pipelineClassCounts[PSScenePipelineParts] == 1, "one draw used the parts pipeline");

      if (frame.instances.size() == 1 && frame.meshes.size() == 1) {
         const PSRayInstance &part = frame.instances[0];

         expect(near(part.objectToWorld[0], 2.0f, 1e-6f) && near(part.objectToWorld[5], 2.0f, 1e-6f)
                   && near(part.objectToWorld[10], 2.0f, 1e-6f),
                "the part's rotation columns are scaled by its size");
         expect(near(part.objectToWorld[3], 10.0f, 1e-6f) && near(part.objectToWorld[7], 1.0f, 1e-6f)
                   && near(part.objectToWorld[11], -26.0f, 1e-6f),
                "the part's translation is the fourth column");
         expect(near(part.albedo[0], 0.2f, 1e-6f) && near(part.albedo[1], 0.4f, 1e-6f) && near(part.albedo[2], 0.6f, 1e-6f),
                "the part's color comes from the table");
         expect(part.key != 0, "a part carries an identity");
         expect(frame.meshes[0].baseVertex == static_cast<int32_t>(kPoolJunkVertices)
                   && frame.meshes[0].positions == scene.positions,
                "the part's mesh is the one the draw bound");
      }

      // The camera moves on and the part is not drawn: it is placed again from the table as it stands now.
      write_part(scene, 5, 20.0f, 2.0f, 1.0f, true);
      submit_mesh();
      parts_taken = ps_geometry_scene_take(&frame, 0, 0);

      expect(parts_taken && frame.instances.size() == 2,
             "the plain mesh and the remembered part are both placed, got " + std::to_string(frame.instances.size()));
      expect(frame.stats.partsRetained == 1, "the part counts as retained, got " + std::to_string(frame.stats.partsRetained));
      expect(frame.stats.partDraws == 0, "no parts were drawn this frame");

      bool moved_part_found = false;

      for (const PSRayInstance &instance : frame.instances) {
         moved_part_found = moved_part_found || (instance.key != 0 && near(instance.objectToWorld[3], 20.0f, 1e-6f));
      }

      expect(moved_part_found, "a retained part follows the table, not where it was last drawn");

      // The game gives the slot to a part of another size: the memory of the old one is dropped.
      write_part(scene, 5, 20.0f, 3.0f, 1.0f, true);
      submit_mesh();
      parts_taken = ps_geometry_scene_take(&frame, 0, 0);

      expect(parts_taken && frame.instances.size() == 1,
             "a slot that changed size is not placed, got " + std::to_string(frame.instances.size()));

      // Forgetting drops the memory.
      write_part(scene, 5, 20.0f, 2.0f, 1.0f, true);
      submit_parts(1, 1);
      expect(ps_geometry_scene_take(&frame, 0, 0) && frame.instances.size() == 1, "the part is drawn and placed again");

      ps_geometry_scene_forget_parts();
      submit_mesh();
      parts_taken = ps_geometry_scene_take(&frame, 0, 0);

      expect(parts_taken && frame.instances.size() == 1 && frame.stats.partsRetained == 0,
             "after forgetting only the plain mesh remains, got " + std::to_string(frame.instances.size()));

      // The instanced pipeline without a depth target is still not a parts pipeline.
      {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> encoder = begin_encoder(command_buffer, pass, true);

         [encoder setRenderPipelineState:instanced_pipeline];
         draw_parts(encoder, scene, 1, 1, scene.view_projection_offset);
         [encoder endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         expect(!ps_geometry_scene_take(&frame, 0, 0), "an instanced draw without scene targets is not collected");
         expect(frame.stats.pipelineClassCounts[PSScenePipelineInstanced] == 1, "it was seen as instanced");
      }

      // A small pass under another camera is drawn first and is fuller, but the pass that matches
      // the depth buffer is the one handed over.
      {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> small = begin_encoder(command_buffer, small_pass, true);

         [small setRenderPipelineState:mesh_pipeline];
         bind_mesh(small, scene, scene.second_view_projection_offset);
         draw_cube(small, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         draw_cube(small, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         draw_cube(small, scene, scene.object_offsets[2], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [small endEncoding];

         id<MTLRenderCommandEncoder> big = begin_encoder(command_buffer, parts_pass, true);

         [big setRenderPipelineState:mesh_pipeline];
         bind_mesh(big, scene, scene.view_projection_offset);
         draw_cube(big, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [big endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         bool matched = ps_geometry_scene_take(&frame, 64, 48);

         expect(matched && frame.instances.size() == 1,
                "the pass that matches the depth buffer wins over a fuller small one, got " + std::to_string(frame.instances.size()));
         expect(frame.stats.rejectedCamera == 0, "the passes do not fight over the camera");
      }

      {
         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> small = begin_encoder(command_buffer, small_pass, true);

         [small setRenderPipelineState:mesh_pipeline];
         bind_mesh(small, scene, scene.second_view_projection_offset);
         draw_cube(small, scene, scene.object_offsets[0], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         draw_cube(small, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [small endEncoding];

         id<MTLRenderCommandEncoder> big = begin_encoder(command_buffer, parts_pass, true);

         [big setRenderPipelineState:mesh_pipeline];
         bind_mesh(big, scene, scene.view_projection_offset);
         draw_cube(big, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [big endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         bool fullest = ps_geometry_scene_take(&frame, 0, 0);

         expect(fullest && frame.instances.size() == 2,
                "with no size given the fullest pass wins, got " + std::to_string(frame.instances.size()));
      }

      // A pass that loads what the last one drew continues it.
      {
         MTLRenderPassDescriptor *continue_pass = [MTLRenderPassDescriptor renderPassDescriptor];

         continue_pass.colorAttachments[0].texture = parts_pass.colorAttachments[0].texture;
         continue_pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
         continue_pass.colorAttachments[0].storeAction = MTLStoreActionStore;
         continue_pass.depthAttachment.texture = parts_pass.depthAttachment.texture;
         continue_pass.depthAttachment.loadAction = MTLLoadActionLoad;
         continue_pass.depthAttachment.storeAction = MTLStoreActionStore;

         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         id<MTLRenderCommandEncoder> first = begin_encoder(command_buffer, parts_pass, true);

         [first setRenderPipelineState:mesh_pipeline];
         bind_mesh(first, scene, scene.view_projection_offset);
         draw_cube(first, scene, scene.object_offsets[1], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [first endEncoding];

         id<MTLRenderCommandEncoder> second = begin_encoder(command_buffer, continue_pass, true);

         [second setRenderPipelineState:mesh_pipeline];
         bind_mesh(second, scene, scene.view_projection_offset);
         draw_cube(second, scene, scene.object_offsets[2], 1, kPoolJunkVertices, MTLPrimitiveTypeTriangle);
         [second endEncoding];
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         expect(ps_geometry_scene_take(&frame, 64, 48) && frame.instances.size() == 2,
                "a loading pass continues the geometry of the pass before it, got " + std::to_string(frame.instances.size()));
      }
   }

   if (g_failures != 0) {
      std::fprintf(stderr, "%d geometry scene test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade geometry scene tests passed\n");

   return 0;
}
