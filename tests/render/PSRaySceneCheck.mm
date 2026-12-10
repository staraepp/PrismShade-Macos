#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "PSRayScene.h"

// The ray traced scene on the machine's own GPU. Frames are built by hand in view space with
// known geometry, a fragment shader casts one ray per pixel into the scene's top-level
// structure, and the hits are compared with what the geometry says they must be. Also the
// cache: a second frame builds nothing, a pool slot that is overwritten is rebuilt, the
// per-frame build budget defers the rest, a mesh that points outside its buffers is refused,
// and idle structures are evicted.

namespace {

constexpr NSUInteger kWidth = 8;
constexpr NSUInteger kHeight = 4;
constexpr uint32_t kJunkVertices = 4;
constexpr uint32_t kCubeVertices = 8;
constexpr uint32_t kQuadVertices = 4;
constexpr uint32_t kJunkIndexBytes = 12;
constexpr uint32_t kCubeIndexCount = 36;
constexpr uint32_t kQuadIndexCount = 6;
constexpr uint32_t kCubeBaseVertex = kJunkVertices;
constexpr uint32_t kQuadBaseVertex = kJunkVertices + kCubeVertices;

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
   "#include <metal_raytracing>\n"
   "using namespace metal;\n"
   "using namespace metal::raytracing;\n"
   "struct Info { ulong positions; ulong indices; int baseVertex; uint flags; uint r0; uint r1;\n"
   "              float4 albedo; float4 row0; float4 row1; float4 row2; };\n"
   "struct VOut { float4 position [[position]]; };\n"
   "struct Out { float4 hit [[color(0)]]; float4 ids [[color(1)]]; };\n"
   "vertex VOut vs(uint vid [[vertex_id]]) {\n"
   "   VOut o; float2 p = float2((vid << 1) & 2, vid & 2);\n"
   "   o.position = float4(p * 2.0 - 1.0, 0, 1); return o; }\n"
   "fragment Out fs(VOut in [[stage_in]], instance_acceleration_structure scene [[buffer(0)]],\n"
   "                const device Info *infos [[buffer(1)]]) {\n"
   "   Out out; out.hit = float4(0, 0, 0, -1); out.ids = float4(-1);\n"
   "   float x = in.position.x - 4.0; float y = in.position.y - 2.0;\n"
   "   ray r; r.origin = float3(x, y, 0.0); r.direction = float3(0, 0, 1);\n"
   "   r.min_distance = 0.001; r.max_distance = 1000.0;\n"
   "   intersector<triangle_data, instancing> i; i.assume_geometry_type(geometry_type::triangle);\n"
   "   intersection_result<triangle_data, instancing> hit = i.intersect(r, scene);\n"
   "   if (hit.type == intersection_type::none) return out;\n"
   "   Info info = infos[hit.instance_id];\n"
   "   device const packed_float3 *pos = reinterpret_cast<device const packed_float3 *>(info.positions);\n"
   "   device const ushort *idx = reinterpret_cast<device const ushort *>(info.indices);\n"
   "   uint base = hit.primitive_id * 3;\n"
   "   float3 a = pos[info.baseVertex + int(idx[base])];\n"
   "   float3 b = pos[info.baseVertex + int(idx[base + 1])];\n"
   "   float3 c = pos[info.baseVertex + int(idx[base + 2])];\n"
   "   float3 va = float3(dot(info.row0.xyz, a) + info.row0.w, dot(info.row1.xyz, a) + info.row1.w, dot(info.row2.xyz, a) + info.row2.w);\n"
   "   float3 vb = float3(dot(info.row0.xyz, b) + info.row0.w, dot(info.row1.xyz, b) + info.row1.w, dot(info.row2.xyz, b) + info.row2.w);\n"
   "   float3 vc = float3(dot(info.row0.xyz, c) + info.row0.w, dot(info.row1.xyz, c) + info.row1.w, dot(info.row2.xyz, c) + info.row2.w);\n"
   "   float3 n = normalize(cross(vb - va, vc - va));\n"
   "   out.hit = float4(n, hit.distance);\n"
   "   out.ids = float4(float(hit.instance_id), float(hit.primitive_id), info.albedo.x, 1.0);\n"
   "   return out; }\n";

struct Pool {
   id<MTLBuffer> positions;
   id<MTLBuffer> indices;
};

Pool make_pool(id<MTLDevice> device) {
   float positions[(kJunkVertices + kCubeVertices + kQuadVertices) * 3] = {0};

   for (uint32_t vertex = 0; vertex < kJunkVertices; vertex++) {
      positions[vertex * 3] = 99.0f;
      positions[vertex * 3 + 1] = 99.0f;
      positions[vertex * 3 + 2] = 99.0f;
   }

   for (uint32_t vertex = 0; vertex < kCubeVertices; vertex++) {
      positions[(kCubeBaseVertex + vertex) * 3 + 0] = (vertex & 1) ? 1.0f : -1.0f;
      positions[(kCubeBaseVertex + vertex) * 3 + 1] = (vertex & 2) ? 1.0f : -1.0f;
      positions[(kCubeBaseVertex + vertex) * 3 + 2] = (vertex & 4) ? 1.0f : -1.0f;
   }

   float quad[kQuadVertices][3] = {{-4, -4, 0}, {4, -4, 0}, {4, 4, 0}, {-4, 4, 0}};

   std::memcpy(positions + kQuadBaseVertex * 3, quad, sizeof(quad));

   uint16_t indices[kJunkIndexBytes / 2 + kCubeIndexCount + kQuadIndexCount] = {7, 7, 7, 7, 7, 7};
   uint16_t cube[kCubeIndexCount] = {0, 1, 3, 0, 3, 2, 4, 5, 7, 4, 7, 6, 0, 1, 5, 0, 5, 4,
                                     2, 3, 7, 2, 7, 6, 0, 2, 6, 0, 6, 4, 1, 3, 7, 1, 7, 5};
   uint16_t quad_indices[kQuadIndexCount] = {0, 1, 2, 0, 2, 3};

   std::memcpy(indices + kJunkIndexBytes / 2, cube, sizeof(cube));
   std::memcpy(indices + kJunkIndexBytes / 2 + kCubeIndexCount, quad_indices, sizeof(quad_indices));

   Pool pool;

   pool.positions = [device newBufferWithBytes:positions length:sizeof(positions) options:MTLResourceStorageModeShared];
   pool.indices = [device newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];

   return pool;
}

PSRayMesh cube_mesh(const Pool &pool) {
   PSRayMesh mesh = {};

   mesh.positions = pool.positions;
   mesh.indices = pool.indices;
   mesh.positionOffset = 0;
   mesh.baseVertex = static_cast<int32_t>(kCubeBaseVertex);
   mesh.indexOffset = kJunkIndexBytes;
   mesh.indexCount = kCubeIndexCount;

   return mesh;
}

PSRayMesh quad_mesh(const Pool &pool) {
   PSRayMesh mesh = {};

   mesh.positions = pool.positions;
   mesh.indices = pool.indices;
   mesh.positionOffset = 0;
   mesh.baseVertex = static_cast<int32_t>(kQuadBaseVertex);
   mesh.indexOffset = kJunkIndexBytes + kCubeIndexCount * 2;
   mesh.indexCount = kQuadIndexCount;

   return mesh;
}

PSRayInstance instance_of(uint32_t mesh, float scale, float x, float y, float z, float albedo) {
   PSRayInstance instance = {};

   instance.mesh = mesh;

   float transform[12] = {scale, 0, 0, x, 0, scale, 0, y, 0, 0, scale, z};

   std::memcpy(instance.objectToWorld, transform, sizeof(transform));
   instance.albedo[0] = albedo;
   instance.albedo[1] = albedo;
   instance.albedo[2] = albedo;

   return instance;
}

PSFrameCamera identity_camera() {
   PSFrameCamera camera = {};

   camera.valid = true;
   camera.worldToView[0] = 1.0f;
   camera.worldToView[5] = 1.0f;
   camera.worldToView[10] = 1.0f;
   camera.projectionX = 1.0f;
   camera.projectionY = 1.0f;
   camera.nearPlane = 0.1f;
   camera.upInView[1] = 1.0f;

   return camera;
}

struct Hit {
   float normal[3];
   float distance;
   float instance;
   float primitive;
   float albedo;
};

struct Tracer {
   id<MTLDevice> device;
   id<MTLCommandQueue> queue;
   id<MTLRenderPipelineState> pipeline;
   id<MTLTexture> hits;
   id<MTLTexture> ids;
};

bool make_tracer(Tracer *tracer) {
   tracer->device = MTLCreateSystemDefaultDevice();
   tracer->queue = [tracer->device newCommandQueue];

   NSError *error = nil;
   id<MTLLibrary> library = [tracer->device newLibraryWithSource:kShaderSource options:nil error:&error];

   if (library == nil) {
      std::fprintf(stderr, "the test shader did not compile: %s\n", error.localizedDescription.UTF8String);

      return false;
   }

   MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];

   descriptor.vertexFunction = [library newFunctionWithName:@"vs"];
   descriptor.fragmentFunction = [library newFunctionWithName:@"fs"];
   descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
   descriptor.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA32Float;
   tracer->pipeline = [tracer->device newRenderPipelineStateWithDescriptor:descriptor error:&error];

   if (tracer->pipeline == nil) {
      std::fprintf(stderr, "the test pipeline failed: %s\n", error.localizedDescription.UTF8String);

      return false;
   }

   MTLTextureDescriptor *texture =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kWidth height:kHeight mipmapped:NO];

   texture.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
   texture.storageMode = MTLStorageModeShared;
   tracer->hits = [tracer->device newTextureWithDescriptor:texture];
   tracer->ids = [tracer->device newTextureWithDescriptor:texture];

   return tracer->hits != nil && tracer->ids != nil;
}

// Encodes the scene for the frame, traces on the same command buffer and reads the hits back.
bool trace_frame(Tracer &tracer, PSRayScene *scene, const PSRayFrame &frame, uint64_t frame_number, PSRayStats *stats,
                 std::vector<Hit> *hits) {
   id<MTLCommandBuffer> command_buffer = [tracer.queue commandBuffer];
   PSRayEncodeResult result = ps_ray_scene_encode(scene, command_buffer, frame, frame_number);

   if (stats != nullptr) {
      *stats = result.stats;
   }

   if (!result.ready) {
      [command_buffer commit];
      [command_buffer waitUntilCompleted];

      return false;
   }

   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];

   pass.colorAttachments[0].texture = tracer.hits;
   pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;
   pass.colorAttachments[1].texture = tracer.ids;
   pass.colorAttachments[1].loadAction = MTLLoadActionDontCare;
   pass.colorAttachments[1].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];

   [encoder setRenderPipelineState:tracer.pipeline];
   [encoder setFragmentAccelerationStructure:result.tlas atBufferIndex:0];
   [encoder setFragmentBuffer:result.instanceInfo offset:0 atIndex:1];

   for (id<MTLAccelerationStructure> blas in result.blas) {
      [encoder useResource:blas usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
   }

   for (id<MTLBuffer> buffer in result.buffers) {
      [encoder useResource:buffer usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
   }

   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   if (command_buffer.status != MTLCommandBufferStatusCompleted) {
      std::fprintf(stderr, "the trace command buffer failed: %s\n",
                   command_buffer.error.localizedDescription.UTF8String);

      return false;
   }

   if (hits != nullptr) {
      hits->assign(kWidth * kHeight, Hit{});

      for (NSUInteger y = 0; y < kHeight; y++) {
         for (NSUInteger x = 0; x < kWidth; x++) {
            float first[4];
            float second[4];

            [tracer.hits getBytes:first bytesPerRow:kWidth * 16 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
            [tracer.ids getBytes:second bytesPerRow:kWidth * 16 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];

            Hit &hit = (*hits)[y * kWidth + x];

            hit.normal[0] = first[0];
            hit.normal[1] = first[1];
            hit.normal[2] = first[2];
            hit.distance = first[3];
            hit.instance = second[0];
            hit.primitive = second[1];
            hit.albedo = second[2];
         }
      }
   }

   return true;
}

PSRayFrame standard_frame(const Pool &pool) {
   PSRayFrame frame;

   frame.camera = identity_camera();
   frame.meshes.push_back(cube_mesh(pool));
   frame.meshes.push_back(quad_mesh(pool));
   frame.instances.push_back(instance_of(0, 1.0f, 0, 0, 5, 0.25f));
   frame.instances.push_back(instance_of(0, 1.0f, 3, 0, 8, 0.5f));
   frame.instances.push_back(instance_of(1, 1.0f, 0, 0, 20, 0.75f));

   return frame;
}

void check_standard_hits(const std::vector<Hit> &hits, const std::string &label) {
   for (NSUInteger y = 0; y < kHeight; y++) {
      for (NSUInteger x = 0; x < kWidth; x++) {
         const Hit &hit = hits[y * kWidth + x];
         bool in_rows = y == 1 || y == 2;
         bool first_cube = in_rows && (x == 3 || x == 4);
         bool second_cube = in_rows && (x == 6 || x == 7);
         float expected_distance = first_cube ? 4.0f : (second_cube ? 7.0f : 20.0f);
         float expected_instance = first_cube ? 0.0f : (second_cube ? 1.0f : 2.0f);
         float expected_albedo = first_cube ? 0.25f : (second_cube ? 0.5f : 0.75f);
         std::string where = label + " pixel (" + std::to_string(x) + "," + std::to_string(y) + ")";

         expect(near(hit.distance, expected_distance, 1e-3f),
                where + " hits at " + std::to_string(expected_distance) + ", got " + std::to_string(hit.distance));
         expect(near(hit.instance, expected_instance, 1e-6f),
                where + " hits instance " + std::to_string(expected_instance) + ", got " + std::to_string(hit.instance));
         expect(near(hit.albedo, expected_albedo, 1e-6f), where + " reads its instance's albedo");
         expect(near(std::fabs(hit.normal[2]), 1.0f, 1e-3f), where + " has a face normal along the view axis");
      }
   }
}

}

int main(void) {
   @autoreleasepool {
      Tracer tracer = {};

      if (MTLCreateSystemDefaultDevice() == nil) {
         std::printf("no Metal device, the ray scene check is skipped\n");

         return 0;
      }

      if (!make_tracer(&tracer)) {
         return 1;
      }

      if (!tracer.device.supportsRaytracing) {
         std::printf("the device cannot trace rays, the ray scene check is skipped\n");

         return 0;
      }

      PSRayScene *scene = ps_ray_scene_create(tracer.device);

      expect(scene != nullptr, "a ray scene is made for a device that traces rays");

      if (scene == nullptr) {
         return 1;
      }

      Pool pool = make_pool(tracer.device);
      PSRayFrame frame = standard_frame(pool);
      PSRayStats stats = {};
      std::vector<Hit> hits;

      bool traced = trace_frame(tracer, scene, frame, 1, &stats, &hits);

      expect(traced, "the first frame is traced");

      if (traced) {
         check_standard_hits(hits, "first frame");
         expect(stats.blasBuilt == 2, "two structures are built for two meshes, got " + std::to_string(stats.blasBuilt));
         expect(stats.instances == 3, "three instances reach the top-level structure");
         expect(stats.instancesSkipped == 0, "no instance is skipped");
         expect(stats.blasTotal == 2 && stats.blasBytes > 0, "the cache holds the two structures");
         expect(stats.trianglesBuilt == 12 + 2, "the built triangles are counted");
      }

      // A second frame builds nothing: the cache is keyed by buffers, offsets, base vertex and counts.
      traced = trace_frame(tracer, scene, frame, 2, &stats, &hits);

      expect(traced, "the second frame is traced");

      if (traced) {
         check_standard_hits(hits, "cached frame");
         expect(stats.blasBuilt == 0, "the cached frame builds nothing, got " + std::to_string(stats.blasBuilt));
      }

      // The camera moves: the top-level structure follows it, the meshes are not rebuilt.
      PSRayFrame moved = standard_frame(pool);

      moved.camera.worldToView[3] = -1.0f;
      traced = trace_frame(tracer, scene, moved, 3, &stats, &hits);
      expect(traced && stats.blasBuilt == 0, "a moved camera rebuilds only the top-level structure");

      if (traced) {
         expect(near(hits[1 * kWidth + 2].distance, 4.0f, 1e-3f) && near(hits[1 * kWidth + 3].distance, 4.0f, 1e-3f),
                "after the camera moves the cube covers the pixels the moved view puts it over");
         expect(near(hits[1 * kWidth + 4].distance, 20.0f, 1e-3f), "the pixel it left now sees the quad behind");
      }

      // An invalid camera yields nothing to trace.
      PSRayFrame blind = standard_frame(pool);

      blind.camera.valid = false;
      expect(!trace_frame(tracer, scene, blind, 4, &stats, nullptr), "a frame with no valid camera is not traced");

      // A mesh that points outside its buffers is refused; the others still trace.
      PSRayFrame with_bad = standard_frame(pool);
      PSRayMesh bad = cube_mesh(pool);

      bad.baseVertex = 1000;
      with_bad.meshes.push_back(bad);
      with_bad.instances.push_back(instance_of(2, 1.0f, 0, 0, 2, 0.9f));
      traced = trace_frame(tracer, scene, with_bad, 5, &stats, &hits);
      expect(traced, "a frame with one bad mesh still traces");
      expect(stats.blasRejected == 1, "the mesh outside its buffers is refused, got " + std::to_string(stats.blasRejected));
      expect(stats.instancesSkipped == 1, "the refused mesh's instance is left out");

      if (traced) {
         check_standard_hits(hits, "frame with a refused mesh");
      }

      // A pool slot that is overwritten is noticed on the next check and rebuilt.
      float *positions = static_cast<float *>(pool.positions.contents);

      for (uint32_t vertex = 0; vertex < kCubeVertices; vertex++) {
         positions[(kCubeBaseVertex + vertex) * 3] *= 2.0f;
      }

      traced = trace_frame(tracer, scene, frame, 6, &stats, &hits);
      expect(traced && stats.blasBuilt == 0, "before the next check the cached structure is still used");

      traced = trace_frame(tracer, scene, frame, 6 + 90, &stats, &hits);
      expect(traced, "the frame after the check is traced");
      expect(stats.blasBuilt == 1, "an overwritten mesh is rebuilt at its next check, got " + std::to_string(stats.blasBuilt));

      if (traced) {
         // The cube is now 4 wide: the first cube covers x in [-2, 2], the pixels 2 and 5 are no longer the quad.
         expect(near(hits[1 * kWidth + 2].distance, 4.0f, 1e-3f), "the rebuilt cube is wider");
      }

      // Per-frame budget: more new meshes than the budget allows are deferred, then built.
      ps_ray_scene_reset(scene);

      PSRayFrame many;

      many.camera = identity_camera();

      for (uint32_t index = 0; index < 40; index++) {
         PSRayMesh mesh = cube_mesh(pool);

         mesh.baseVertex = static_cast<int32_t>(index % 9);
         mesh.indexCount = 3 * (1 + index / 9);
         many.meshes.push_back(mesh);
         many.instances.push_back(instance_of(index, 0.01f, static_cast<float>(index) * 0.01f, 0, 50, 0.5f));
      }

      PSRayStats budget_stats = {};

      trace_frame(tracer, scene, many, 1000, &budget_stats, nullptr);
      expect(budget_stats.blasBuilt == 32, "a frame builds at most 32 new structures, built " +
                                              std::to_string(budget_stats.blasBuilt));
      expect(budget_stats.blasDeferred == 8, "the other eight wait for the next frame, deferred " +
                                                std::to_string(budget_stats.blasDeferred));
      expect(budget_stats.instancesSkipped == 8, "the deferred meshes' instances are left out for now");

      trace_frame(tracer, scene, many, 1001, &budget_stats, nullptr);
      expect(budget_stats.blasBuilt == 8 && budget_stats.blasDeferred == 0,
             "the next frame builds the rest, built " + std::to_string(budget_stats.blasBuilt));
      expect(budget_stats.blasTotal == 40, "all forty structures are cached");

      // Idle structures are evicted.
      ps_ray_scene_reset(scene);
      trace_frame(tracer, scene, frame, 2000, &stats, nullptr);

      PSRayFrame other;

      other.camera = identity_camera();
      other.meshes.push_back(quad_mesh(pool));
      other.instances.push_back(instance_of(0, 1.0f, 0, 0, 20, 0.5f));
      trace_frame(tracer, scene, other, 2000 + 700, &stats, nullptr);
      expect(stats.blasEvicted == 1 && stats.blasTotal == 1,
             "the cube structure idle for over 600 frames is evicted, evicted " + std::to_string(stats.blasEvicted));

      ps_ray_scene_destroy(scene);
   }

   if (g_failures != 0) {
      std::fprintf(stderr, "%d ray scene check(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade ray scene check passed\n");

   return 0;
}
