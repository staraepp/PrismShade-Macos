#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <iterator>
#include <os/lock.h>
#include <unordered_map>
#include <utility>
#include <vector>

#include "PSDiagnostics.h"
#include "PSGeometryCamera.h"
#include "PSGeometryScene.h"
#include "PSRayFrame.h"

namespace {

constexpr int kSlotCount = 31;
constexpr int kConstantSlotBytes = 64;
constexpr uint32_t kMaxInstances = 65536;
constexpr uint32_t kMaxPartDraws = 20000;
constexpr uint32_t kMaxCameraRefusalLogs = 6;
constexpr uint32_t kObjectTransformBytes = 12 * sizeof(float);
constexpr uint32_t kViewProjectionBytes = 16 * sizeof(float);
constexpr uint32_t kMaterialBytes = 4 * sizeof(float);
constexpr float kDefaultAlbedo = 0.5f;
constexpr float kMaximumAlbedo = 4.0f;

// The game's constant buffers for its mesh pipelines, read off the first capture inside
// Roblox (2026-10-06): the pass constants hold the camera's view-projection matrix as four
// row-major rows, the per-draw constants hold a row-major 3x4 object-to-world transform, and
// the material constants start with the part's color.
constexpr int kPassConstantsSlot = 0;
constexpr int kObjectConstantsSlot = 1;
constexpr int kMaterialConstantsSlot = 11;

// The instanced parts pipelines pull the table of every part from vertex slot 9 and a u32 per
// instance, indexing that table, from the per-instance stream (read off the high-performance
// repository's in-game run, 2026-10-05).
constexpr int kPartTableSlot = 9;
constexpr uint32_t kPartIdStride = 4;
constexpr uint32_t kMinimumPositionStride = 12;
constexpr uint32_t kMaximumPositionStride = 255;

// The game draws only what the camera can see and keeps every part in one table that outlives
// the frame, so a part stays in the traced world this many takes after it was last drawn.
constexpr uint64_t kPartRetentionFrames = 1200;
constexpr uint64_t kKnownMeshSweepFrames = 300;

// A part with less alpha than this is glass or a fade, which a reflection passes through.
constexpr float kMinimumSolidAlpha = 0.9f;

constexpr NSUInteger kPrimitiveTriangle = 3;

struct Binding {
   __unsafe_unretained id<MTLBuffer> buffer;
   NSUInteger offset;
};

struct PipelineInfo {
   uint8_t pipeline_class;
   uint8_t position_slot;
   uint8_t id_slot;
   uint8_t position_stride;
};

struct MeshKey {
   uintptr_t positions;
   uintptr_t indices;
   uint32_t position_offset;
   int32_t base_vertex;
   uint32_t index_offset;
   uint32_t index_count;
   bool index_is_32_bit;

   bool operator==(const MeshKey &other) const {
      return positions == other.positions && indices == other.indices
         && position_offset == other.position_offset && base_vertex == other.base_vertex
         && index_offset == other.index_offset && index_count == other.index_count
         && index_is_32_bit == other.index_is_32_bit;
   }
};

struct MeshKeyHash {
   size_t operator()(const MeshKey &key) const {
      size_t hash = std::hash<uintptr_t>()(key.positions);

      auto mix = [&hash](size_t value) {
         hash ^= value + 0x9e3779b97f4a7c15ull + (hash << 6) + (hash >> 2);
      };

      mix(std::hash<uintptr_t>()(key.indices));
      mix(key.position_offset);
      mix(static_cast<size_t>(static_cast<uint32_t>(key.base_vertex)));
      mix(key.index_offset);
      mix(key.index_count);
      mix(key.index_is_32_bit ? 1 : 0);

      return hash;
   }
};

// One indexed instanced draw of parts, kept until the take so the draw call itself stays cheap.
struct PartDraw {
   MeshKey mesh;
   id<MTLBuffer> positions;
   id<MTLBuffer> indices;
   id<MTLBuffer> ids;
   id<MTLBuffer> table;
   NSUInteger ids_offset;
   uint32_t instances;
   uint32_t base_instance;
};

struct PassSet {
   uint32_t width = 0;
   uint32_t height = 0;
   bool has_camera = false;
   PSFrameCamera camera = {};
   float view_projection[16] = {};
   PSRayFrame frame;
   std::unordered_map<MeshKey, uint32_t, MeshKeyHash> mesh_index;
   std::vector<PartDraw> parts;

   size_t weight() const {
      return frame.instances.size() + parts.size();
   }
};

struct KnownPart {
   MeshKey mesh;
   id<MTLBuffer> table;
   uint32_t identifier;
   float size[3];
   uint64_t last_seen;
};

struct KnownMesh {
   PSRayMesh mesh;
   uint64_t last_used;
};

thread_local bool t_active = false;
thread_local Binding t_slots[kSlotCount];
thread_local uint8_t t_bytes[kSlotCount][kConstantSlotBytes];
thread_local uint32_t t_bytes_length[kSlotCount];
thread_local PipelineInfo t_pipeline = {PSScenePipelineOther, 0, 0, 0};
thread_local float t_checked_view_projection[16];
thread_local bool t_checked_view_projection_valid = false;
thread_local PSFrameCamera t_checked_camera;
thread_local bool t_camera_published = false;

std::atomic<bool> g_wanted{false};
// One bit per PSCameraRequester that asked for the camera alone, which needs no geometry.
std::atomic<uint32_t> g_camera_requesters{0};
os_unfair_lock g_latest_camera_lock = OS_UNFAIR_LOCK_INIT;
PSFrameCamera g_latest_camera = {};
uint64_t g_latest_camera_ms = 0;

std::atomic<uint32_t> g_draws{0};
std::atomic<uint32_t> g_accepted{0};
std::atomic<uint32_t> g_rejected_pipeline{0};
std::atomic<uint32_t> g_rejected_instanced{0};
std::atomic<uint32_t> g_rejected_primitive{0};
std::atomic<uint32_t> g_rejected_constants{0};
std::atomic<uint32_t> g_rejected_camera{0};
std::atomic<uint32_t> g_rejected_unreadable{0};
std::atomic<uint32_t> g_rejected_over_capacity{0};
std::atomic<uint32_t> g_class_counts[PSScenePipelineClassCount];
std::atomic<uint32_t> g_part_draws{0};
std::atomic<uint32_t> g_camera_refusal_logs{0};

os_unfair_lock g_pipeline_lock = OS_UNFAIR_LOCK_INIT;
std::unordered_map<uintptr_t, PipelineInfo> g_pipelines;

os_unfair_lock g_frame_lock = OS_UNFAIR_LOCK_INIT;
PassSet g_current;
PassSet g_best;

os_unfair_lock g_known_lock = OS_UNFAIR_LOCK_INIT;
std::unordered_map<uint64_t, KnownPart> g_known_parts;
std::unordered_map<MeshKey, KnownMesh, MeshKeyHash> g_known_meshes;
uint64_t g_serial = 0;

const char *const kLogPath = "/tmp/prismshade_geometry.txt";

bool bytes_equal(const float *left, const float *right, size_t count) {
   return std::memcmp(left, right, count * sizeof(float)) == 0;
}

bool buffer_is_readable(id<MTLBuffer> buffer) {
   return buffer != nil && buffer.storageMode != MTLStorageModePrivate && buffer.contents != nullptr;
}

bool read_constants(int slot, uint32_t byte_count, float *out) {
   const Binding &binding = t_slots[slot];
   id<MTLBuffer> buffer = binding.buffer;

   if (buffer != nil) {
      if (buffer.storageMode == MTLStorageModePrivate) {
         return false;
      }

      const void *contents = buffer.contents;
      bool in_range = binding.offset + byte_count <= buffer.length;

      if (contents == nullptr || !in_range) {
         return false;
      }

      std::memcpy(out, static_cast<const uint8_t *>(contents) + binding.offset, byte_count);

      return true;
   }

   if (t_bytes_length[slot] >= byte_count) {
      std::memcpy(out, t_bytes[slot], byte_count);

      return true;
   }

   return false;
}

void log_camera_refusal(PSGeometryCameraVerdict verdict, const float *view_projection) {
   uint32_t logged = g_camera_refusal_logs.fetch_add(1, std::memory_order_relaxed);

   if (logged >= kMaxCameraRefusalLogs) {
      return;
   }

   char line[512];

   std::snprintf(line, sizeof(line),
                 "RAYSCENE camera refused (%s) vp=[%.5g,%.5g,%.5g,%.5g | %.5g,%.5g,%.5g,%.5g | "
                 "%.5g,%.5g,%.5g,%.5g | %.5g,%.5g,%.5g,%.5g]",
                 ps_geometry_camera_verdict_name(verdict), static_cast<double>(view_projection[0]),
                 static_cast<double>(view_projection[1]), static_cast<double>(view_projection[2]),
                 static_cast<double>(view_projection[3]), static_cast<double>(view_projection[4]),
                 static_cast<double>(view_projection[5]), static_cast<double>(view_projection[6]),
                 static_cast<double>(view_projection[7]), static_cast<double>(view_projection[8]),
                 static_cast<double>(view_projection[9]), static_cast<double>(view_projection[10]),
                 static_cast<double>(view_projection[11]), static_cast<double>(view_projection[12]),
                 static_cast<double>(view_projection[13]), static_cast<double>(view_projection[14]),
                 static_cast<double>(view_projection[15]));
   ps_diag_write(kLogPath, line);
}

uint64_t steady_milliseconds() {
   auto since_start = std::chrono::steady_clock::now().time_since_epoch();

   return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(since_start).count());
}

void publish_latest_camera(const PSFrameCamera &camera) {
   os_unfair_lock_lock(&g_latest_camera_lock);
   g_latest_camera = camera;
   g_latest_camera_ms = steady_milliseconds();
   os_unfair_lock_unlock(&g_latest_camera_lock);
}

// Whether the view-projection matrix a scene draw binds is a camera. The thread keeps the answer
// for its next draw, which usually binds the same matrix, and the camera is published once for
// each encoder, so a camera that holds still stays fresh without a lock on every draw.
bool accept_view_projection(const float view_projection[16]) {
   bool same_matrix_as_last_draw = t_checked_view_projection_valid
      && bytes_equal(view_projection, t_checked_view_projection, 16);

   if (!same_matrix_as_last_draw) {
      PSFrameCamera camera;
      PSGeometryCameraVerdict verdict = ps_geometry_camera_from_view_projection(view_projection, &camera);

      if (verdict != PSGeometryCameraAccepted) {
         log_camera_refusal(verdict, view_projection);
         g_rejected_camera.fetch_add(1, std::memory_order_relaxed);

         return false;
      }

      std::memcpy(t_checked_view_projection, view_projection, sizeof(t_checked_view_projection));
      t_checked_view_projection_valid = true;
      t_checked_camera = camera;
      t_camera_published = false;
   }

   if (!t_camera_published) {
      publish_latest_camera(t_checked_camera);
      t_camera_published = true;
   }

   return true;
}

float sanitized_albedo(float value) {
   bool usable = std::isfinite(value) && value >= 0.0f && value <= kMaximumAlbedo;

   return usable ? value : kDefaultAlbedo;
}

uint64_t part_identity(id<MTLBuffer> table, uint32_t identifier) {
   uint64_t pointer = static_cast<uint64_t>(reinterpret_cast<uintptr_t>((__bridge void *)table));
   uint64_t mixed = pointer * 0x9e3779b97f4a7c15ull;

   mixed ^= (static_cast<uint64_t>(identifier) + 0x7f4a7c15ull) * 0xff51afd7ed558ccdull;
   mixed ^= mixed >> 32;

   return mixed;
}

// A pass fits the depth buffer when it has the same shape and is not noticeably smaller; the
// depth the reflections read can be a scaled copy of the scene's.
bool sizes_match(uint32_t pass_width, uint32_t pass_height, uint32_t depth_width, uint32_t depth_height) {
   if (pass_width == 0 || pass_height == 0 || depth_width == 0 || depth_height == 0) {
      return false;
   }

   double pass_aspect = static_cast<double>(pass_width) / static_cast<double>(pass_height);
   double depth_aspect = static_cast<double>(depth_width) / static_cast<double>(depth_height);
   double ratio = pass_aspect / depth_aspect;
   bool same_shape = ratio > 0.98 && ratio < 1.02;
   uint64_t pass_area = static_cast<uint64_t>(pass_width) * pass_height;
   uint64_t depth_area = static_cast<uint64_t>(depth_width) * depth_height;

   return same_shape && pass_area * 10 >= depth_area * 9;
}

MeshKey part_mesh_key(const PartDraw &draw) {
   return draw.mesh;
}

uint32_t frame_mesh_index(PassSet &set, const MeshKey &key, const PSRayMesh &mesh) {
   auto existing = set.mesh_index.find(key);

   if (existing != set.mesh_index.end()) {
      return existing->second;
   }

   uint32_t index = static_cast<uint32_t>(set.frame.meshes.size());

   set.frame.meshes.push_back(mesh);
   set.mesh_index.emplace(key, index);

   return index;
}

PSRayMesh ray_mesh_from_key(const MeshKey &key, id<MTLBuffer> positions, id<MTLBuffer> indices) {
   PSRayMesh mesh;

   mesh.positions = positions;
   mesh.indices = indices;
   mesh.positionOffset = key.position_offset;
   mesh.baseVertex = key.base_vertex;
   mesh.indexOffset = key.index_offset;
   mesh.indexCount = key.index_count;
   mesh.indexIs32Bit = key.index_is_32_bit;

   return mesh;
}

// Reads the table slot of every instance the frame's part draws used and remembers it, then
// places everything remembered from the table as it stands now, drawn this frame or not.
void expand_parts(PassSet &set, uint64_t serial, PSRayFrameStats &stats) {
   os_unfair_lock_lock(&g_known_lock);

   for (const PartDraw &draw : set.parts) {
      MeshKey key = part_mesh_key(draw);
      KnownMesh &known_mesh = g_known_meshes[key];

      known_mesh.mesh = ray_mesh_from_key(key, draw.positions, draw.indices);
      known_mesh.last_used = serial;

      const uint8_t *ids = static_cast<const uint8_t *>(draw.ids.contents);
      const uint8_t *table = static_cast<const uint8_t *>(draw.table.contents);

      for (uint32_t offset = 0; offset < draw.instances; offset += 1) {
         uint64_t id_at = draw.ids_offset + (static_cast<uint64_t>(draw.base_instance) + offset) * kPartIdStride;

         if (id_at + kPartIdStride > draw.ids.length) {
            break;
         }

         uint32_t identifier = 0;

         std::memcpy(&identifier, ids + id_at, sizeof(identifier));

         if ((static_cast<uint64_t>(identifier) + 1) * PSGeometryPartRecordBytes > draw.table.length) {
            stats.partsInvalid += 1;

            continue;
         }

         float record[PSGeometryPartRecordFloats];

         std::memcpy(record, table + static_cast<uint64_t>(identifier) * PSGeometryPartRecordBytes,
                     sizeof(record));

         if (!ps_geometry_part_record_usable(record)) {
            stats.partsInvalid += 1;

            continue;
         }

         KnownPart &known = g_known_parts[part_identity(draw.table, identifier)];

         known.mesh = key;
         known.table = draw.table;
         known.identifier = identifier;
         std::memcpy(known.size, record + 12, sizeof(known.size));
         known.last_seen = serial;
         stats.partsDrawn += 1;
      }
   }

   for (auto iterator = g_known_parts.begin(); iterator != g_known_parts.end();) {
      const uint64_t identity = iterator->first;
      KnownPart &known = iterator->second;
      uint64_t age = serial - known.last_seen;
      auto mesh = g_known_meshes.find(known.mesh);
      bool outside_table = known.table == nil
         || (static_cast<uint64_t>(known.identifier) + 1) * PSGeometryPartRecordBytes > known.table.length;

      if (age > kPartRetentionFrames || mesh == g_known_meshes.end() || outside_table) {
         iterator = g_known_parts.erase(iterator);

         continue;
      }

      ++iterator;

      if (set.frame.instances.size() >= kMaxInstances) {
         stats.rejectedOverCapacity += 1;

         continue;
      }

      float record[PSGeometryPartRecordFloats];

      std::memcpy(record, static_cast<const uint8_t *>(known.table.contents)
                             + static_cast<uint64_t>(known.identifier) * PSGeometryPartRecordBytes,
                  sizeof(record));

      if (!ps_geometry_part_record_usable(record)) {
         continue;
      }

      // A slot that now holds a part of another size was given to a different part.
      bool reused_slot = false;

      for (int axis = 0; axis < 3; axis += 1) {
         float tolerance = 0.01f * std::fmax(known.size[axis], 1.0f);

         reused_slot = reused_slot || (age > 0 && std::fabs(record[12 + axis] - known.size[axis]) > tolerance);
      }

      if (reused_slot) {
         known.last_seen = 0;

         continue;
      }

      if (record[PSGeometryPartAlphaOffset] < kMinimumSolidAlpha) {
         stats.partsTranslucent += 1;

         continue;
      }

      mesh->second.last_used = serial;

      PSRayInstance instance;

      instance.mesh = frame_mesh_index(set, known.mesh, mesh->second.mesh);
      ps_geometry_part_transform(record, instance.objectToWorld);

      for (int channel = 0; channel < 3; channel += 1) {
         instance.albedo[channel] = sanitized_albedo(record[PSGeometryPartColorOffset + channel]);
      }

      instance.key = identity;
      set.frame.instances.push_back(instance);
      stats.partsPlaced += 1;
      stats.partsRetained += age > 0 ? 1 : 0;
   }

   if (serial % kKnownMeshSweepFrames == 0) {
      for (auto iterator = g_known_meshes.begin(); iterator != g_known_meshes.end();) {
         bool idle = serial - iterator->second.last_used > kPartRetentionFrames;

         iterator = idle ? g_known_meshes.erase(iterator) : std::next(iterator);
      }
   }

   stats.partsKnown = static_cast<uint32_t>(g_known_parts.size());
   stats.meshesKnown = static_cast<uint32_t>(g_known_meshes.size());

   os_unfair_lock_unlock(&g_known_lock);
}

}

uint32_t ps_geometry_scene_classify(MTLRenderPipelineDescriptor *descriptor) {
   MTLVertexDescriptor *vertex = descriptor.vertexDescriptor;

   if (vertex == nil) {
      return PSScenePipelineOther;
   }

   MTLVertexAttributeDescriptor *position = vertex.attributes[0];
   bool position_is_float3 = position.format == MTLVertexFormatFloat3 && position.offset == 0;

   if (!position_is_float3) {
      return PSScenePipelineOther;
   }

   NSUInteger slot = position.bufferIndex;

   if (slot >= kSlotCount) {
      return PSScenePipelineOther;
   }

   MTLVertexBufferLayoutDescriptor *position_layout = vertex.layouts[slot];
   NSUInteger id_slot = kSlotCount;
   bool has_per_instance_stream = false;

   for (NSUInteger index = 0; index < kSlotCount; index += 1) {
      MTLVertexStepFunction step = vertex.layouts[index].stepFunction;
      bool has_stride = vertex.layouts[index].stride != 0;
      bool per_instance = step == MTLVertexStepFunctionPerInstance;

      if (has_stride && per_instance) {
         has_per_instance_stream = true;

         if (vertex.layouts[index].stride == kPartIdStride) {
            id_slot = index;
         }
      }
   }

   if (has_per_instance_stream) {
      MTLPixelFormat color = descriptor.colorAttachments[0].pixelFormat;
      bool scene_color = color == MTLPixelFormatRGB10A2Unorm || color == MTLPixelFormatRGBA16Float;
      bool scene_depth = descriptor.depthAttachmentPixelFormat == MTLPixelFormatDepth32Float;
      NSUInteger stride = position_layout.stride;
      bool position_stream = position_layout.stepFunction == MTLVertexStepFunctionPerVertex
         && stride >= kMinimumPositionStride && stride <= kMaximumPositionStride;

      if (id_slot < kSlotCount && scene_color && scene_depth && position_stream) {
         return PSScenePipelineParts | static_cast<uint32_t>(slot << 8)
            | static_cast<uint32_t>(id_slot << 16) | static_cast<uint32_t>(stride << 24);
      }

      return PSScenePipelineInstanced | static_cast<uint32_t>(slot << 8);
   }

   bool pure_position_stream = position_layout.stride == 3 * sizeof(float)
      && position_layout.stepFunction == MTLVertexStepFunctionPerVertex;

   if (!pure_position_stream) {
      return PSScenePipelineInterleaved | static_cast<uint32_t>(slot << 8);
   }

   for (NSUInteger index = 1; index < kSlotCount; index += 1) {
      MTLVertexAttributeDescriptor *attribute = vertex.attributes[index];
      bool is_raw_bytes = attribute.format == MTLVertexFormatUChar4;
      bool in_other_stream = attribute.bufferIndex != slot;
      bool past_first_16_bytes = attribute.offset >= 16;

      if (is_raw_bytes && in_other_stream && past_first_16_bytes) {
         return PSScenePipelineExtraStream | static_cast<uint32_t>(slot << 8);
      }
   }

   return PSScenePipelineMesh | static_cast<uint32_t>(slot << 8);
}

void ps_geometry_scene_note_pipeline(id pipeline, uint32_t classification) {
   if (pipeline == nil) {
      return;
   }

   PipelineInfo info;

   info.pipeline_class = static_cast<uint8_t>(classification & 0xff);
   info.position_slot = static_cast<uint8_t>((classification >> 8) & 0xff);
   info.id_slot = static_cast<uint8_t>((classification >> 16) & 0xff);
   info.position_stride = static_cast<uint8_t>((classification >> 24) & 0xff);

   os_unfair_lock_lock(&g_pipeline_lock);
   g_pipelines[reinterpret_cast<uintptr_t>((__bridge void *)pipeline)] = info;
   os_unfair_lock_unlock(&g_pipeline_lock);
}

const char *ps_geometry_scene_class_name(uint32_t pipeline_class) {
   switch (pipeline_class & 0xff) {
      case PSScenePipelineMesh: return "mesh";
      case PSScenePipelineInstanced: return "instanced";
      case PSScenePipelineExtraStream: return "extraStream";
      case PSScenePipelineInterleaved: return "interleaved";
      case PSScenePipelineParts: return "parts";
      default: return "other";
   }
}

void ps_geometry_scene_set_wanted(bool wanted) {
   bool previous = g_wanted.exchange(wanted, std::memory_order_relaxed);

   if (previous && !wanted) {
      os_unfair_lock_lock(&g_frame_lock);
      g_current = PassSet();
      g_best = PassSet();
      os_unfair_lock_unlock(&g_frame_lock);

      ps_geometry_scene_forget_parts();
   }
}

void ps_geometry_scene_set_camera_wanted(PSCameraRequester requester, bool wanted) {
   uint32_t bit = static_cast<uint32_t>(requester);
   uint32_t previous = wanted ? g_camera_requesters.fetch_or(bit, std::memory_order_relaxed)
                              : g_camera_requesters.fetch_and(~bit, std::memory_order_relaxed);
   bool was_wanted = previous != 0;
   bool is_wanted = wanted ? true : (previous & ~bit) != 0;

   if (was_wanted && !is_wanted) {
      os_unfair_lock_lock(&g_latest_camera_lock);
      g_latest_camera = PSFrameCamera();
      g_latest_camera_ms = 0;
      os_unfair_lock_unlock(&g_latest_camera_lock);
   }
}

bool ps_geometry_scene_latest_camera(PSFrameCamera *camera, uint32_t max_age_milliseconds) {
   os_unfair_lock_lock(&g_latest_camera_lock);

   PSFrameCamera latest = g_latest_camera;
   uint64_t published = g_latest_camera_ms;

   os_unfair_lock_unlock(&g_latest_camera_lock);

   uint64_t age = steady_milliseconds() - published;
   bool is_fresh = latest.valid && published != 0 && age <= max_age_milliseconds;

   if (is_fresh && camera != nullptr) {
      *camera = latest;
   }

   return is_fresh;
}

void ps_geometry_scene_forget_parts(void) {
   os_unfair_lock_lock(&g_known_lock);
   g_known_parts.clear();
   g_known_meshes.clear();
   os_unfair_lock_unlock(&g_known_lock);
}

void ps_geometry_scene_begin_encoder(bool scene_pass, uint32_t width, uint32_t height,
                                     bool continues_previous_pass) {
   t_active = scene_pass;

   if (!scene_pass) {
      return;
   }

   std::memset(t_slots, 0, sizeof(t_slots));
   std::memset(t_bytes_length, 0, sizeof(t_bytes_length));
   t_pipeline = {PSScenePipelineOther, 0, 0, 0};
   t_camera_published = false;

   if (!g_wanted.load(std::memory_order_relaxed)) {
      return;
   }

   os_unfair_lock_lock(&g_frame_lock);

   bool same_size = g_current.width == width && g_current.height == height;
   bool continues_current = continues_previous_pass && same_size && g_current.width != 0;

   if (!continues_current) {
      if (g_current.weight() > g_best.weight()) {
         g_best = std::move(g_current);
      }

      g_current = PassSet();
      g_current.width = width;
      g_current.height = height;
   }

   os_unfair_lock_unlock(&g_frame_lock);
}

void ps_geometry_scene_set_pipeline(id pipeline) {
   if (!t_active) {
      return;
   }

   PipelineInfo info = {PSScenePipelineOther, 0, 0, 0};

   os_unfair_lock_lock(&g_pipeline_lock);

   auto found = g_pipelines.find(reinterpret_cast<uintptr_t>((__bridge void *)pipeline));

   if (found != g_pipelines.end()) {
      info = found->second;
   }

   os_unfair_lock_unlock(&g_pipeline_lock);

   t_pipeline = info;
}

void ps_geometry_scene_bind_buffer(NSUInteger index, id<MTLBuffer> buffer, NSUInteger offset) {
   if (!t_active || index >= kSlotCount) {
      return;
   }

   t_slots[index].buffer = buffer;
   t_slots[index].offset = offset;
   t_bytes_length[index] = 0;
}

void ps_geometry_scene_bind_offset(NSUInteger index, NSUInteger offset) {
   if (!t_active || index >= kSlotCount) {
      return;
   }

   t_slots[index].offset = offset;
}

void ps_geometry_scene_bind_bytes(NSUInteger index, const void *bytes, NSUInteger length) {
   if (!t_active || index >= kSlotCount || bytes == nullptr) {
      return;
   }

   bool constants_slot = index == kPassConstantsSlot || index == kObjectConstantsSlot
      || index == kMaterialConstantsSlot;

   t_slots[index].buffer = nil;

   if (!constants_slot) {
      t_bytes_length[index] = 0;

      return;
   }

   NSUInteger kept = length < kConstantSlotBytes ? length : kConstantSlotBytes;

   std::memcpy(t_bytes[index], bytes, kept);
   t_bytes_length[index] = static_cast<uint32_t>(kept);
}

void ps_geometry_scene_draw_indexed(NSUInteger primitive, NSUInteger count, NSUInteger index_type,
                                    id<MTLBuffer> index_buffer, NSUInteger index_offset,
                                    NSUInteger instances, NSInteger base_vertex,
                                    NSUInteger base_instance) {
   if (!t_active) {
      return;
   }

   uint8_t pipeline_class = t_pipeline.pipeline_class;

   g_draws.fetch_add(1, std::memory_order_relaxed);
   g_class_counts[pipeline_class < PSScenePipelineClassCount ? pipeline_class : 0].fetch_add(
      1, std::memory_order_relaxed);

   bool wants_geometry = g_wanted.load(std::memory_order_relaxed);
   bool wants_camera = g_camera_requesters.load(std::memory_order_relaxed) != 0;

   if (!wants_geometry && !wants_camera) {
      return;
   }

   bool is_mesh = pipeline_class == PSScenePipelineMesh;
   bool is_parts = pipeline_class == PSScenePipelineParts;

   if (!wants_geometry) {
      // Only the camera is wanted: the first mesh or parts draw of each scene encoder carries it.
      if ((is_mesh || is_parts) && !t_camera_published) {
         float view_projection[16];

         if (read_constants(kPassConstantsSlot, kViewProjectionBytes, view_projection)) {
            accept_view_projection(view_projection);
         }
      }

      return;
   }

   if (!is_mesh && !is_parts) {
      bool instanced_class = pipeline_class == PSScenePipelineInstanced;

      (instanced_class ? g_rejected_instanced : g_rejected_pipeline).fetch_add(1, std::memory_order_relaxed);

      return;
   }

   bool draws_triangles = primitive == kPrimitiveTriangle && count > 0 && count % 3 == 0;

   if (!draws_triangles || index_buffer == nil) {
      g_rejected_primitive.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   if (is_mesh && instances > 1) {
      g_rejected_instanced.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   id<MTLBuffer> positions = t_slots[t_pipeline.position_slot].buffer;

   if (positions == nil) {
      g_rejected_pipeline.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   id<MTLBuffer> ids = nil;
   id<MTLBuffer> table = nil;

   if (is_parts) {
      ids = t_slots[t_pipeline.id_slot].buffer;
      table = t_slots[kPartTableSlot].buffer;

      if (!buffer_is_readable(ids) || !buffer_is_readable(table)) {
         g_rejected_unreadable.fetch_add(1, std::memory_order_relaxed);

         return;
      }
   }

   float view_projection[16];
   float object_transform[12];
   float material[4];

   bool have_constants = read_constants(kPassConstantsSlot, kViewProjectionBytes, view_projection);

   if (is_mesh) {
      have_constants = have_constants
         && read_constants(kObjectConstantsSlot, kObjectTransformBytes, object_transform);
   }

   if (!have_constants) {
      g_rejected_unreadable.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   if (is_mesh && !ps_geometry_object_transform_usable(object_transform)) {
      g_rejected_constants.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   if (!accept_view_projection(view_projection)) {
      return;
   }

   MeshKey key;

   key.positions = reinterpret_cast<uintptr_t>((__bridge void *)positions);
   key.indices = reinterpret_cast<uintptr_t>((__bridge void *)index_buffer);
   key.position_offset = static_cast<uint32_t>(t_slots[t_pipeline.position_slot].offset);
   key.base_vertex = static_cast<int32_t>(base_vertex);
   key.index_offset = static_cast<uint32_t>(index_offset);
   key.index_count = static_cast<uint32_t>(count);
   key.index_is_32_bit = index_type == MTLIndexTypeUInt32;

   float albedo[3] = {kDefaultAlbedo, kDefaultAlbedo, kDefaultAlbedo};

   if (is_mesh && read_constants(kMaterialConstantsSlot, kMaterialBytes, material)) {
      albedo[0] = sanitized_albedo(material[0]);
      albedo[1] = sanitized_albedo(material[1]);
      albedo[2] = sanitized_albedo(material[2]);
   }

   os_unfair_lock_lock(&g_frame_lock);

   if (!g_current.has_camera) {
      g_current.has_camera = true;
      g_current.camera = t_checked_camera;
      std::memcpy(g_current.view_projection, view_projection, sizeof(g_current.view_projection));
   }

   bool camera_matches_frame = bytes_equal(view_projection, g_current.view_projection, 16);
   bool has_room = is_parts ? g_current.parts.size() < kMaxPartDraws
                            : g_current.frame.instances.size() < kMaxInstances;

   if (!camera_matches_frame) {
      os_unfair_lock_unlock(&g_frame_lock);
      g_rejected_camera.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   if (!has_room) {
      os_unfair_lock_unlock(&g_frame_lock);
      g_rejected_over_capacity.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   if (is_parts) {
      PartDraw draw;

      draw.mesh = key;
      draw.positions = positions;
      draw.indices = index_buffer;
      draw.ids = ids;
      draw.table = table;
      draw.ids_offset = t_slots[t_pipeline.id_slot].offset;
      draw.instances = static_cast<uint32_t>(instances > 0 ? instances : 1);
      draw.base_instance = static_cast<uint32_t>(base_instance);
      g_current.parts.push_back(draw);
      os_unfair_lock_unlock(&g_frame_lock);

      g_part_draws.fetch_add(1, std::memory_order_relaxed);
      g_accepted.fetch_add(1, std::memory_order_relaxed);

      return;
   }

   uint32_t mesh_index = frame_mesh_index(g_current, key, ray_mesh_from_key(key, positions, index_buffer));

   PSRayInstance instance;

   instance.mesh = mesh_index;
   std::memcpy(instance.objectToWorld, object_transform, sizeof(instance.objectToWorld));
   std::memcpy(instance.albedo, albedo, sizeof(instance.albedo));
   instance.key = 0;
   g_current.frame.instances.push_back(instance);

   os_unfair_lock_unlock(&g_frame_lock);

   g_accepted.fetch_add(1, std::memory_order_relaxed);
}

bool ps_geometry_scene_take(PSRayFrame *frame, uint32_t depth_width, uint32_t depth_height) {
   PassSet chosen;

   os_unfair_lock_lock(&g_frame_lock);

   PassSet *candidates[2] = {&g_current, &g_best};
   PassSet *picked = nullptr;
   bool picked_matches = false;

   for (PassSet *candidate : candidates) {
      if (!candidate->has_camera || candidate->weight() == 0) {
         continue;
      }

      bool matches = sizes_match(candidate->width, candidate->height, depth_width, depth_height);
      bool better = picked == nullptr || (matches && !picked_matches)
         || (matches == picked_matches && candidate->weight() > picked->weight());

      if (better) {
         picked = candidate;
         picked_matches = matches;
      }
   }

   if (picked != nullptr) {
      chosen = std::move(*picked);
   }

   g_current = PassSet();
   g_best = PassSet();

   os_unfair_lock_unlock(&g_frame_lock);

   uint64_t serial = ++g_serial;

   *frame = PSRayFrame();
   frame->stats.partDraws = g_part_draws.exchange(0, std::memory_order_relaxed);

   if (chosen.has_camera) {
      expand_parts(chosen, serial, frame->stats);

      frame->camera = chosen.camera;
      frame->meshes = std::move(chosen.frame.meshes);
      frame->instances = std::move(chosen.frame.instances);
   }

   PSRayFrameStats &stats = frame->stats;

   stats.draws = g_draws.exchange(0, std::memory_order_relaxed);
   stats.accepted = g_accepted.exchange(0, std::memory_order_relaxed);
   stats.rejectedPipeline = g_rejected_pipeline.exchange(0, std::memory_order_relaxed);
   stats.rejectedInstanced = g_rejected_instanced.exchange(0, std::memory_order_relaxed);
   stats.rejectedPrimitive = g_rejected_primitive.exchange(0, std::memory_order_relaxed);
   stats.rejectedConstants = g_rejected_constants.exchange(0, std::memory_order_relaxed);
   stats.rejectedCamera = g_rejected_camera.exchange(0, std::memory_order_relaxed);
   stats.rejectedUnreadable = g_rejected_unreadable.exchange(0, std::memory_order_relaxed);
   stats.rejectedOverCapacity += g_rejected_over_capacity.exchange(0, std::memory_order_relaxed);

   for (int index = 0; index < PSScenePipelineClassCount; index += 1) {
      stats.pipelineClassCounts[index] = g_class_counts[index].exchange(0, std::memory_order_relaxed);
   }

   return frame->camera.valid && !frame->instances.empty();
}
