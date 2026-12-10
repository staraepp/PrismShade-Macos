#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cstdio>
#include <cstdlib>
#include <string>

#include "PSDiagnostics.h"
#include "PSGeometryCapture.h"

// The geometry recorder on the machine's own GPU, driven the way the render encoder hook
// drives it: pipelines are made after the device hooks, every encoder is announced with its
// descriptor, and one frame call is made per frame. A synthetic scene of known draws is
// recorded, and the snapshot has to report exactly those counts. Encoders made inside an
// own-work bracket, which are PrismShade's, must not appear in it.

namespace {

constexpr const char *kLogPath = "/tmp/prismshade_geometry.txt";
constexpr unsigned kTriangleDraws = 5;
constexpr unsigned kIndexedDraws = 2;
constexpr unsigned kTrianglesPerIndexedDraw = 4;
constexpr unsigned kEncodersPerFrame = 2;
constexpr unsigned kFramesToRun = 123;

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message.c_str());
      g_failures++;
   }
}

NSString *const kShaderSource = @
   "#include <metal_stdlib>\n"
   "using namespace metal;\n"
   "vertex float4 test_vertex(uint vertex_id [[vertex_id]], const device float4 *positions [[buffer(0)]]) {\n"
   "   return positions[vertex_id % 12];\n"
   "}\n"
   "fragment float4 test_fragment() {\n"
   "   return float4(1.0);\n"
   "}\n";

id<MTLRenderPipelineState> make_pipeline(id<MTLDevice> device) {
   NSError *error = nil;
   id<MTLLibrary> library = [device newLibraryWithSource:kShaderSource options:nil error:&error];

   if (library == nil) {
      std::fprintf(stderr, "the test shader did not compile: %s\n", error.localizedDescription.UTF8String);

      return nil;
   }

   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];

   descriptor.vertexFunction = [library newFunctionWithName:@"test_vertex"];
   descriptor.fragmentFunction = [library newFunctionWithName:@"test_fragment"];
   descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

   return [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
}

void encode_game_encoder(id<MTLCommandBuffer> command_buffer, MTLRenderPassDescriptor *pass,
                         id<MTLRenderPipelineState> pipeline, id<MTLBuffer> vertices, id<MTLBuffer> indices,
                         unsigned triangle_draws, unsigned indexed_draws) {
   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];

   ps_geometry_capture_install(encoder);
   ps_geometry_capture_begin_encoder(encoder, pass, false);

   [encoder setRenderPipelineState:pipeline];
   [encoder setVertexBuffer:vertices offset:0 atIndex:0];

   for (unsigned draw = 0; draw < triangle_draws; draw++) {
      [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   }

   for (unsigned draw = 0; draw < indexed_draws; draw++) {
      [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                          indexCount:kTrianglesPerIndexedDraw * 3
                           indexType:MTLIndexTypeUInt16
                         indexBuffer:indices
                   indexBufferOffset:0];
   }

   [encoder endEncoding];
}

std::string read_log() {
   ps_diag_flush();

   NSString *text = [NSString stringWithContentsOfFile:@(kLogPath) encoding:NSUTF8StringEncoding error:nil];

   return text != nil ? std::string(text.UTF8String) : std::string();
}

bool contains(const std::string &text, const std::string &part) {
   return text.find(part) != std::string::npos;
}

}

int main(void) {
   @autoreleasepool {
      setenv("PS_GEOMETRY_CAPTURE", "1", 1);
      std::remove(kLogPath);

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::printf("no Metal device, the geometry capture test is skipped\n");

         return 0;
      }

      expect(ps_geometry_capture_enabled(), "PS_GEOMETRY_CAPTURE=1 turns the capture on");
      expect(ps_geometry_capture_decide("1", false), "PS_GEOMETRY_CAPTURE=1 turns it on with nothing asking");
      expect(!ps_geometry_capture_decide("0", true), "PS_GEOMETRY_CAPTURE=0 keeps it off when Roblox or a setting asks");
      expect(ps_geometry_capture_decide(NULL, true), "a request turns it on without the variable");
      expect(ps_geometry_capture_decide("", true), "an empty variable counts as unset");
      expect(!ps_geometry_capture_decide(NULL, false), "nothing asking leaves it off");

      ps_geometry_capture_install_device_hooks();

      id<MTLRenderPipelineState> pipeline = make_pipeline(device);

      if (pipeline == nil) {
         return 1;
      }

      float positions[12 * 4] = {0};
      id<MTLBuffer> vertices = [device newBufferWithBytes:positions length:sizeof(positions) options:MTLResourceStorageModeShared];
      uint16_t index_values[kTrianglesPerIndexedDraw * 3] = {0};
      id<MTLBuffer> indices = [device newBufferWithBytes:index_values length:sizeof(index_values) options:MTLResourceStorageModeShared];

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

      for (unsigned frame = 0; frame < kFramesToRun; frame++) {
         ps_geometry_capture_frame();

         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];

         // The game's two encoders: the first holds the triangle lists, the second the indexed ones.
         encode_game_encoder(command_buffer, pass, pipeline, vertices, indices, kTriangleDraws, 0);
         encode_game_encoder(command_buffer, pass, pipeline, vertices, indices, 0, kIndexedDraws);

         // PrismShade's own encoder inside its bracket: it draws a lot, and none of it may be recorded.
         {
            PSGeometryOwnWork own_work;

            encode_game_encoder(command_buffer, pass, pipeline, vertices, indices, 9, 9);
         }

         [command_buffer commit];
         [command_buffer waitUntilCompleted];
      }

      // The snapshot at frame 120 is written when the next frame starts.
      std::string log = read_log();
      unsigned expected_draws = kTriangleDraws + kIndexedDraws;

      expect(contains(log, "GEOMETRY device hooks"), "the device pipeline hooks are installed");
      expect(contains(log, "GEOMETRY encoder hooks"), "the encoder draw hooks are installed");
      expect(contains(log, "SNAPSHOT frame=120 passes=" + std::to_string(kEncodersPerFrame) + " draws=" +
                              std::to_string(expected_draws) + " indexed=" + std::to_string(kIndexedDraws)),
             "the snapshot counts the game's passes and draws and leaves PrismShade's encoder out");
      expect(contains(log, "tris=" + std::to_string(kTriangleDraws)), "the triangle-list pass reports its triangles");
      expect(contains(log, "tris=" + std::to_string(kIndexedDraws * kTrianglesPerIndexedDraw)),
             "the indexed pass reports its triangles");
      expect(contains(log, "orphanDraws=0"), "every draw belongs to a pass that was announced");
      expect(contains(log, "test_vertex"), "the pipeline's vertex function is named");
      expect(!contains(log, "draws=" + std::to_string(expected_draws + 18)),
             "the bracketed encoder's draws are not added to the game's");
      expect(!contains(log, "SNAPSHOT frame=0 "), "no snapshot is taken at the first frame");
   }

   if (g_failures != 0) {
      std::fprintf(stderr, "%d geometry capture test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade geometry capture tests passed\n");

   return 0;
}
