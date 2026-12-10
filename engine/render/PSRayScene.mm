#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <os/lock.h>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "PSDiagnostics.h"
#include "PSFXSafety.h"
#include "PSGeometryCamera.h"
#include "PSRayScene.h"

namespace {

constexpr NSUInteger kSlotCount = 3;
constexpr uint32_t kMaxTrianglesPerMesh = 400000;
constexpr uint32_t kMaxVerticesPerMesh = 2000000;
constexpr uint32_t kMaxBuildsPerFrame = 32;
constexpr uint64_t kMaxBuildTrianglesPerFrame = 600000;
constexpr uint64_t kEvictAfterFrames = 600;
constexpr uint64_t kRevalidateFrames = 90;
constexpr uint64_t kRejectedRetryFrames = 600;
constexpr uint64_t kMaxBlasBytesCeiling = 768ull << 20;
constexpr uint32_t kMaxInstances = 65536;
constexpr NSUInteger kScratchAlignment = 256;
constexpr NSUInteger kPositionStride = 3 * sizeof(float);
constexpr int64_t kPositionStrideSigned = 3 * static_cast<int64_t>(sizeof(float));
constexpr float kMaximumPositionMagnitude = 1.0e7f;
constexpr float kTlasGrowth = 1.5f;

struct BlasKey {
   uintptr_t positions;
   uintptr_t indices;
   uint32_t positionOffset;
   int32_t baseVertex;
   uint32_t indexOffset;
   uint32_t indexCount;
   bool indexIs32Bit;

   bool operator==(const BlasKey &other) const {
      return positions == other.positions && indices == other.indices
         && positionOffset == other.positionOffset && baseVertex == other.baseVertex
         && indexOffset == other.indexOffset && indexCount == other.indexCount
         && indexIs32Bit == other.indexIs32Bit;
   }
};

struct BlasKeyHash {
   size_t operator()(const BlasKey &key) const {
      size_t hash = std::hash<uintptr_t>()(key.positions);

      auto mix = [&hash](size_t value) {
         hash ^= value + 0x9e3779b97f4a7c15ull + (hash << 6) + (hash >> 2);
      };

      mix(std::hash<uintptr_t>()(key.indices));
      mix(key.positionOffset);
      mix(static_cast<size_t>(static_cast<uint32_t>(key.baseVertex)));
      mix(key.indexOffset);
      mix(key.indexCount);
      mix(key.indexIs32Bit ? 1 : 0);

      return hash;
   }
};

struct BlasEntry {
   id<MTLAccelerationStructure> blas;
   id<MTLBuffer> positions;
   id<MTLBuffer> indices;
   uint32_t minIndex;
   uint32_t maxIndex;
   uint64_t checksum;
   uint64_t lastUsed;
   uint64_t lastChecked;
   uint64_t bytes;
   uint32_t triangles;
   bool rejected;
   uint64_t arrayEpoch;
   uint32_t arrayIndex;
};

struct Slot {
   id<MTLAccelerationStructure> tlas;
   id<MTLBuffer> descriptors;
   id<MTLBuffer> info;
   id<MTLBuffer> scratch;
   std::shared_ptr<std::atomic<bool>> busy;
};

struct PendingBuild {
   BlasEntry *entry;
   MTLPrimitiveAccelerationStructureDescriptor *descriptor;
   NSUInteger scratchOffset;
};

struct MeshScan {
   bool readable;
   bool valid;
   uint32_t minIndex;
   uint32_t maxIndex;
   uint64_t checksum;
};

uint64_t fnv_step(uint64_t hash, uint64_t value) {
   hash ^= value;

   return hash * 0x100000001b3ull;
}

uint32_t read_index(const uint8_t *base, uint32_t position, bool is_32_bit) {
   if (is_32_bit) {
      uint32_t value;

      std::memcpy(&value, base + static_cast<size_t>(position) * 4, sizeof(value));

      return value;
   }

   uint16_t value;

   std::memcpy(&value, base + static_cast<size_t>(position) * 2, sizeof(value));

   return value;
}

// A cheap fingerprint of what a mesh's buffers hold: some of its indices and some of its
// vertices, spread across the range. Used to notice a pool slot that was overwritten.
uint64_t sample_checksum(const PSRayMesh &mesh, uint32_t min_index, uint32_t max_index) {
   const uint8_t *index_base = static_cast<const uint8_t *>(mesh.indices.contents) + mesh.indexOffset;
   const uint8_t *position_base = static_cast<const uint8_t *>(mesh.positions.contents) + mesh.positionOffset;
   uint64_t hash = 0xcbf29ce484222325ull;
   uint32_t index_samples = std::min<uint32_t>(mesh.indexCount, 48);
   uint32_t index_stride = std::max<uint32_t>(mesh.indexCount / index_samples, 1);

   for (uint32_t sample = 0; sample < index_samples; sample++) {
      uint32_t position = std::min<uint32_t>(sample * index_stride, mesh.indexCount - 1);

      hash = fnv_step(hash, read_index(index_base, position, mesh.indexIs32Bit));
   }

   uint32_t vertex_span = max_index - min_index + 1;
   uint32_t vertex_samples = std::min<uint32_t>(vertex_span, 48);
   uint32_t vertex_stride = std::max<uint32_t>(vertex_span / vertex_samples, 1);

   for (uint32_t sample = 0; sample < vertex_samples; sample++) {
      uint32_t vertex = std::min<uint32_t>(min_index + sample * vertex_stride, max_index);
      int64_t position = static_cast<int64_t>(mesh.baseVertex) + vertex;
      uint32_t words[3];

      std::memcpy(words, position_base + static_cast<size_t>(position) * kPositionStride, sizeof(words));
      hash = fnv_step(hash, words[0]);
      hash = fnv_step(hash, words[1]);
      hash = fnv_step(hash, words[2]);
   }

   return hash;
}

MeshScan scan_mesh(const PSRayMesh &mesh) {
   MeshScan scan = {};
   id<MTLBuffer> indices = mesh.indices;
   id<MTLBuffer> positions = mesh.positions;
   NSUInteger index_size = mesh.indexIs32Bit ? 4 : 2;

   bool readable = indices != nil && positions != nil
      && indices.storageMode != MTLStorageModePrivate && positions.storageMode != MTLStorageModePrivate
      && indices.contents != nullptr && positions.contents != nullptr;

   scan.readable = readable;

   if (!readable) {
      return scan;
   }

   uint64_t index_bytes = static_cast<uint64_t>(mesh.indexCount) * index_size;
   bool indices_fit = static_cast<uint64_t>(mesh.indexOffset) + index_bytes <= indices.length;
   bool indices_aligned = mesh.indexOffset % index_size == 0;
   bool positions_aligned = mesh.positionOffset % sizeof(float) == 0;
   bool size_sane = mesh.indexCount >= 3 && mesh.indexCount % 3 == 0
      && mesh.indexCount / 3 <= kMaxTrianglesPerMesh;

   if (!indices_fit || !indices_aligned || !positions_aligned || !size_sane) {
      return scan;
   }

   const uint8_t *index_base = static_cast<const uint8_t *>(indices.contents) + mesh.indexOffset;
   uint32_t min_index = UINT32_MAX;
   uint32_t max_index = 0;

   for (uint32_t position = 0; position < mesh.indexCount; position++) {
      uint32_t value = read_index(index_base, position, mesh.indexIs32Bit);

      min_index = std::min(min_index, value);
      max_index = std::max(max_index, value);
   }

   if (max_index - min_index >= kMaxVerticesPerMesh) {
      return scan;
   }

   int64_t first_vertex = static_cast<int64_t>(mesh.baseVertex) + min_index;
   int64_t last_vertex = static_cast<int64_t>(mesh.baseVertex) + max_index;
   int64_t base_offset = static_cast<int64_t>(mesh.positionOffset) + static_cast<int64_t>(mesh.baseVertex) * kPositionStrideSigned;
   int64_t end_offset = static_cast<int64_t>(mesh.positionOffset) + (last_vertex + 1) * kPositionStrideSigned;
   bool inside_buffer = first_vertex >= 0 && base_offset >= 0
      && end_offset <= static_cast<int64_t>(positions.length);

   if (!inside_buffer) {
      return scan;
   }

   const uint8_t *position_base = static_cast<const uint8_t *>(positions.contents) + mesh.positionOffset;

   for (int64_t vertex = first_vertex; vertex <= last_vertex; vertex++) {
      float coordinates[3];

      std::memcpy(coordinates, position_base + static_cast<size_t>(vertex) * kPositionStride, sizeof(coordinates));

      for (float coordinate : coordinates) {
         bool usable = std::isfinite(coordinate) && std::fabs(coordinate) <= kMaximumPositionMagnitude;

         if (!usable) {
            return scan;
         }
      }
   }

   scan.valid = true;
   scan.minIndex = min_index;
   scan.maxIndex = max_index;
   scan.checksum = sample_checksum(mesh, min_index, max_index);

   return scan;
}

NSUInteger align_up(NSUInteger value, NSUInteger alignment) {
   return (value + alignment - 1) / alignment * alignment;
}

}

struct PSRayScene {
   id<MTLDevice> device;
   std::unordered_map<BlasKey, BlasEntry, BlasKeyHash> blas;
   Slot slots[kSlotCount];
   NSUInteger nextSlot;
   id<MTLBuffer> blasScratch;
   uint64_t blasBytes;
   uint64_t arrayEpoch;
   os_unfair_lock ghostLock;
   std::unordered_set<uint64_t> ghosts;
};

PSRayScene *ps_ray_scene_create(id<MTLDevice> device) {
   if (device == nil || !device.supportsRaytracing) {
      return nullptr;
   }

   PSRayScene *scene = new PSRayScene();

   scene->device = device;
   scene->ghostLock = OS_UNFAIR_LOCK_INIT;
   scene->nextSlot = 0;
   scene->blasBytes = 0;
   scene->arrayEpoch = 0;

   for (NSUInteger index = 0; index < kSlotCount; index++) {
      scene->slots[index].busy = std::make_shared<std::atomic<bool>>(false);
   }

   return scene;
}

void ps_ray_scene_destroy(PSRayScene *scene) {
   delete scene;
}

void ps_ray_scene_reset(PSRayScene *scene) {
   if (scene == nullptr) {
      return;
   }

   scene->blas.clear();
   scene->blasBytes = 0;
   scene->blasScratch = nil;

   for (NSUInteger index = 0; index < kSlotCount; index++) {
      scene->slots[index].tlas = nil;
      scene->slots[index].descriptors = nil;
      scene->slots[index].info = nil;
      scene->slots[index].scratch = nil;
   }
}

bool ps_ray_scene_set_ghost(PSRayScene *scene, uint64_t key, bool ghost) {
   if (scene == nullptr) {
      return false;
   }

   os_unfair_lock_lock(&scene->ghostLock);

   bool changed = ghost ? scene->ghosts.insert(key).second : scene->ghosts.erase(key) != 0;

   os_unfair_lock_unlock(&scene->ghostLock);

   return changed;
}

void ps_ray_scene_clear_ghosts(PSRayScene *scene) {
   if (scene == nullptr) {
      return;
   }

   os_unfair_lock_lock(&scene->ghostLock);
   scene->ghosts.clear();
   os_unfair_lock_unlock(&scene->ghostLock);
}

uint32_t ps_ray_scene_ghost_count(PSRayScene *scene) {
   if (scene == nullptr) {
      return 0;
   }

   os_unfair_lock_lock(&scene->ghostLock);

   uint32_t count = static_cast<uint32_t>(scene->ghosts.size());

   os_unfair_lock_unlock(&scene->ghostLock);

   return count;
}

static MTLPrimitiveAccelerationStructureDescriptor *blas_descriptor(const PSRayMesh &mesh) {
   MTLAccelerationStructureTriangleGeometryDescriptor *geometry =
      [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];

   geometry.vertexBuffer = mesh.positions;
   geometry.vertexBufferOffset = static_cast<NSUInteger>(static_cast<int64_t>(mesh.positionOffset)
                                                          + static_cast<int64_t>(mesh.baseVertex) * kPositionStrideSigned);
   geometry.vertexStride = kPositionStride;
   geometry.vertexFormat = MTLAttributeFormatFloat3;
   geometry.indexBuffer = mesh.indices;
   geometry.indexBufferOffset = mesh.indexOffset;
   geometry.indexType = mesh.indexIs32Bit ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
   geometry.triangleCount = mesh.indexCount / 3;
   geometry.opaque = YES;

   MTLPrimitiveAccelerationStructureDescriptor *descriptor = [MTLPrimitiveAccelerationStructureDescriptor descriptor];

   descriptor.geometryDescriptors = @[geometry];

   return descriptor;
}

static void evict_unused(PSRayScene *scene, uint64_t frame_number, uint64_t byte_ceiling, PSRayStats *stats) {
   for (auto entry = scene->blas.begin(); entry != scene->blas.end();) {
      bool stale = frame_number > entry->second.lastUsed + kEvictAfterFrames;

      if (stale) {
         scene->blasBytes -= entry->second.bytes;
         stats->blasEvicted += 1;
         entry = scene->blas.erase(entry);
      } else {
         ++entry;
      }
   }

   while (scene->blasBytes > byte_ceiling) {
      auto oldest = scene->blas.end();

      for (auto entry = scene->blas.begin(); entry != scene->blas.end(); ++entry) {
         bool idle = entry->second.lastUsed < frame_number && entry->second.blas != nil;
         bool older = oldest == scene->blas.end() || entry->second.lastUsed < oldest->second.lastUsed;

         if (idle && older) {
            oldest = entry;
         }
      }

      if (oldest == scene->blas.end()) {
         break;
      }

      scene->blasBytes -= oldest->second.bytes;
      stats->blasEvicted += 1;
      scene->blas.erase(oldest);
   }
}

PSRayEncodeResult ps_ray_scene_encode(PSRayScene *scene, id<MTLCommandBuffer> command_buffer,
                                      const PSRayFrame &frame, uint64_t frame_number) {
   PSRayEncodeResult result = {};

   if (scene == nullptr || command_buffer == nil || frame.instances.empty() || !frame.camera.valid) {
      return result;
   }

   id<MTLDevice> device = scene->device;
   uint64_t working_set = device.recommendedMaxWorkingSetSize;
   uint64_t byte_ceiling = working_set != 0 ? std::min<uint64_t>(kMaxBlasBytesCeiling, working_set / 6)
                                            : kMaxBlasBytesCeiling;

   PSRayStats stats = {};
   std::vector<PendingBuild> pending;
   std::vector<BlasEntry *> entry_for_mesh(frame.meshes.size(), nullptr);
   NSUInteger scratch_total = 0;
   uint32_t builds = 0;
   uint64_t build_triangles = 0;

   for (size_t mesh_index = 0; mesh_index < frame.meshes.size(); mesh_index++) {
      const PSRayMesh &mesh = frame.meshes[mesh_index];
      BlasKey key = {
         reinterpret_cast<uintptr_t>((__bridge void *)mesh.positions),
         reinterpret_cast<uintptr_t>((__bridge void *)mesh.indices),
         mesh.positionOffset, mesh.baseVertex, mesh.indexOffset, mesh.indexCount, mesh.indexIs32Bit,
      };

      auto found = scene->blas.find(key);
      BlasEntry *entry = found != scene->blas.end() ? &found->second : nullptr;

      if (entry != nullptr) {
         entry->lastUsed = frame_number;

         bool retry_rejected = entry->rejected && frame_number >= entry->lastChecked + kRejectedRetryFrames;

         if (retry_rejected) {
            scene->blas.erase(found);
            entry = nullptr;
         }
      }

      if (entry != nullptr) {
         bool due_for_check = !entry->rejected && frame_number >= entry->lastChecked + kRevalidateFrames;

         if (due_for_check) {
            entry->lastChecked = frame_number;

            uint64_t checksum = sample_checksum(mesh, entry->minIndex, entry->maxIndex);

            if (checksum != entry->checksum) {
               scene->blasBytes -= entry->bytes;
               scene->blas.erase(found);
               entry = nullptr;
            }
         }
      }

      if (entry != nullptr) {
         if (!entry->rejected && entry->blas != nil) {
            entry_for_mesh[mesh_index] = entry;
         } else if (entry->rejected) {
            stats.blasRejected += 1;
         }

         continue;
      }

      uint32_t triangles = mesh.indexCount / 3;
      bool over_budget = builds >= kMaxBuildsPerFrame || build_triangles + triangles > kMaxBuildTrianglesPerFrame;

      if (over_budget) {
         stats.blasDeferred += 1;

         continue;
      }

      MeshScan scan = scan_mesh(mesh);

      if (!scan.valid) {
         BlasEntry rejected = {};

         rejected.rejected = true;
         rejected.lastUsed = frame_number;
         rejected.lastChecked = frame_number;
         scene->blas[key] = rejected;
         stats.blasRejected += 1;

         continue;
      }

      MTLPrimitiveAccelerationStructureDescriptor *descriptor = blas_descriptor(mesh);
      MTLAccelerationStructureSizes sizes = [device accelerationStructureSizesWithDescriptor:descriptor];
      uint64_t request = sizes.accelerationStructureSize + sizes.buildScratchBufferSize;
      bool has_room = scene->blasBytes + sizes.accelerationStructureSize <= byte_ceiling
         && ps_fx_gpu_has_headroom(device.currentAllocatedSize, request, working_set);

      if (!has_room) {
         stats.blasDeferred += 1;

         continue;
      }

      id<MTLAccelerationStructure> blas = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize];

      if (blas == nil) {
         stats.blasDeferred += 1;

         continue;
      }

      BlasEntry created = {};

      created.blas = blas;
      created.positions = mesh.positions;
      created.indices = mesh.indices;
      created.minIndex = scan.minIndex;
      created.maxIndex = scan.maxIndex;
      created.checksum = scan.checksum;
      created.lastUsed = frame_number;
      created.lastChecked = frame_number;
      created.bytes = sizes.accelerationStructureSize;
      created.triangles = triangles;

      BlasEntry &stored = scene->blas[key] = created;

      scene->blasBytes += stored.bytes;

      PendingBuild build = {&stored, descriptor, scratch_total};

      scratch_total = align_up(scratch_total + sizes.buildScratchBufferSize, kScratchAlignment);
      pending.push_back(build);
      entry_for_mesh[mesh_index] = &stored;
      builds += 1;
      build_triangles += triangles;
      stats.blasBuilt += 1;
      stats.trianglesBuilt += triangles;
   }

   if (!pending.empty()) {
      if (scene->blasScratch == nil || scene->blasScratch.length < scratch_total) {
         NSUInteger length = std::max<NSUInteger>(scratch_total, 1u << 20);

         scene->blasScratch = [device newBufferWithLength:length options:MTLResourceStorageModePrivate];
      }

      id<MTLAccelerationStructureCommandEncoder> encoder = [command_buffer accelerationStructureCommandEncoder];

      for (const PendingBuild &build : pending) {
         [encoder buildAccelerationStructure:build.entry->blas
                                  descriptor:build.descriptor
                               scratchBuffer:scene->blasScratch
                         scratchBufferOffset:build.scratchOffset];
      }

      [encoder endEncoding];
   }

   evict_unused(scene, frame_number, byte_ceiling, &stats);

   // The frame's top-level structure: one instance per draw whose mesh has a structure.
   scene->arrayEpoch += 1;

   NSMutableArray<id<MTLAccelerationStructure>> *unique = [NSMutableArray array];
   NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
   NSMutableSet<NSValue *> *buffer_seen = [NSMutableSet set];
   std::vector<MTLAccelerationStructureInstanceDescriptor> descriptors;
   std::vector<PSRayInstanceInfo> infos;

   descriptors.reserve(std::min<size_t>(frame.instances.size(), kMaxInstances));
   infos.reserve(descriptors.capacity());
   result.keys.reserve(descriptors.capacity());

   std::unordered_set<uint64_t> ghosts;

   os_unfair_lock_lock(&scene->ghostLock);
   ghosts = scene->ghosts;
   os_unfair_lock_unlock(&scene->ghostLock);

   for (const PSRayInstance &instance : frame.instances) {
      bool room = descriptors.size() < kMaxInstances;
      BlasEntry *entry = instance.mesh < entry_for_mesh.size() ? entry_for_mesh[instance.mesh] : nullptr;

      if (entry == nullptr || !room) {
         stats.instancesSkipped += 1;

         continue;
      }

      if (entry->arrayEpoch != scene->arrayEpoch) {
         entry->arrayEpoch = scene->arrayEpoch;
         entry->arrayIndex = static_cast<uint32_t>(unique.count);
         [unique addObject:entry->blas];

         for (id<MTLBuffer> buffer in @[entry->positions, entry->indices]) {
            NSValue *identity = [NSValue valueWithPointer:(__bridge const void *)buffer];

            if (![buffer_seen containsObject:identity]) {
               [buffer_seen addObject:identity];
               [buffers addObject:buffer];
            }
         }
      }

      const PSRayMesh &mesh = frame.meshes[instance.mesh];
      float view_transform[12];

      ps_geometry_transform_multiply(frame.camera.worldToView, instance.objectToWorld, view_transform);

      MTLAccelerationStructureInstanceDescriptor descriptor = {};

      for (int column = 0; column < 4; column++) {
         descriptor.transformationMatrix.columns[column] = MTLPackedFloat3Make(
            view_transform[0 * 4 + column], view_transform[1 * 4 + column], view_transform[2 * 4 + column]);
      }

      descriptor.options = MTLAccelerationStructureInstanceOptionDisableTriangleCulling
         | MTLAccelerationStructureInstanceOptionOpaque;
      descriptor.mask = 0xff;
      descriptor.accelerationStructureIndex = entry->arrayIndex;
      descriptors.push_back(descriptor);

      PSRayInstanceInfo info = {};

      info.positions = mesh.positions.gpuAddress + mesh.positionOffset;
      info.indices = mesh.indices.gpuAddress + mesh.indexOffset;
      info.baseVertex = mesh.baseVertex;
      info.flags = mesh.indexIs32Bit ? PSRayInstanceFlagIndices32Bit : 0;
      info.flags |= instance.key != 0 && ghosts.count(instance.key) != 0 ? PSRayInstanceFlagGhost : 0;
      std::memcpy(info.albedo, instance.albedo, sizeof(instance.albedo));
      std::memcpy(info.viewTransform, view_transform, sizeof(view_transform));
      infos.push_back(info);
      result.keys.push_back(instance.key);
   }

   stats.instances = static_cast<uint32_t>(descriptors.size());
   stats.blasTotal = static_cast<uint32_t>(scene->blas.size());
   stats.blasBytes = scene->blasBytes;
   result.stats = stats;

   if (descriptors.empty()) {
      return result;
   }

   Slot *slot = nullptr;

   for (NSUInteger attempt = 0; attempt < kSlotCount; attempt++) {
      Slot &candidate = scene->slots[(scene->nextSlot + attempt) % kSlotCount];

      if (!candidate.busy->load()) {
         slot = &candidate;
         scene->nextSlot = (scene->nextSlot + attempt + 1) % kSlotCount;

         break;
      }
   }

   if (slot == nullptr) {
      result.slotsBusy = true;

      return result;
   }

   size_t descriptor_bytes = descriptors.size() * sizeof(MTLAccelerationStructureInstanceDescriptor);
   size_t info_bytes = infos.size() * sizeof(PSRayInstanceInfo);

   if (slot->descriptors == nil || slot->descriptors.length < descriptor_bytes) {
      size_t capacity = std::max<size_t>(descriptor_bytes, 1024 * sizeof(MTLAccelerationStructureInstanceDescriptor));

      slot->descriptors = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
   }

   if (slot->info == nil || slot->info.length < info_bytes) {
      size_t capacity = std::max<size_t>(info_bytes, 1024 * sizeof(PSRayInstanceInfo));

      slot->info = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
   }

   if (slot->descriptors == nil || slot->info == nil) {
      return result;
   }

   std::memcpy(slot->descriptors.contents, descriptors.data(), descriptor_bytes);
   std::memcpy(slot->info.contents, infos.data(), info_bytes);

   MTLInstanceAccelerationStructureDescriptor *tlas_descriptor = [MTLInstanceAccelerationStructureDescriptor descriptor];

   tlas_descriptor.instanceCount = descriptors.size();
   tlas_descriptor.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeDefault;
   tlas_descriptor.instanceDescriptorBuffer = slot->descriptors;
   tlas_descriptor.instancedAccelerationStructures = unique;

   MTLAccelerationStructureSizes sizes = [device accelerationStructureSizesWithDescriptor:tlas_descriptor];

   if (slot->tlas == nil || slot->tlas.size < sizes.accelerationStructureSize) {
      NSUInteger size = static_cast<NSUInteger>(static_cast<float>(sizes.accelerationStructureSize) * kTlasGrowth);

      slot->tlas = [device newAccelerationStructureWithSize:size];
   }

   if (slot->scratch == nil || slot->scratch.length < sizes.buildScratchBufferSize) {
      NSUInteger length = static_cast<NSUInteger>(static_cast<float>(sizes.buildScratchBufferSize) * kTlasGrowth);

      slot->scratch = [device newBufferWithLength:length options:MTLResourceStorageModePrivate];
   }

   if (slot->tlas == nil || slot->scratch == nil) {
      return result;
   }

   id<MTLAccelerationStructureCommandEncoder> encoder = [command_buffer accelerationStructureCommandEncoder];

   [encoder buildAccelerationStructure:slot->tlas
                            descriptor:tlas_descriptor
                         scratchBuffer:slot->scratch
                   scratchBufferOffset:0];
   [encoder endEncoding];

   slot->busy->store(true);

   std::shared_ptr<std::atomic<bool>> busy = slot->busy;

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      (void)finished;
      busy->store(false);
   }];

   result.ready = true;
   result.tlas = slot->tlas;
   result.instanceInfo = slot->info;
   result.blas = unique;
   result.buffers = buffers;

   return result;
}
