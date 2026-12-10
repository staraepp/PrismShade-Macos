#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "PSDiagnostics.h"
#include "PSGeometryCapture.h"
#include "PSGeometryMath.h"
#include "PSGeometryScene.h"

// Everything here runs inside the game's own encoding calls, so a frame that is not a
// snapshot only counts draws and does nothing else. A snapshot frame copies what each
// draw binds into a fixed table, and the report is written from the next frame's
// start, never from inside a draw.

static const int kMaxPasses = 128;
static const int kMaxRecords = 6000;
static const int kVertexSlotCount = 31;
static const int kRecordedVertexSlots = 6;
static const int kRecordedByteSlots = 3;
static const int kVertexSampleBytes = 48;
static const int kByteSampleBytes = 64;
static const int kFirstIndexCount = 6;
static const int kMaxPipelines = 20000;
static const unsigned long long kCounterReportFrames = 300;

typedef struct {
   __unsafe_unretained id<MTLBuffer> buffer;
   NSUInteger offset;
} PSGeometryBinding;

typedef struct {
   uint32_t length;
   uint8_t data[kByteSampleBytes];
} PSGeometryBytes;

typedef struct {
   uint32_t width;
   uint32_t height;
   uint32_t color_format;
   uint32_t color_count;
   uint32_t depth_format;
   uint32_t samples;
   uint32_t texture_type;
   uint32_t draws;
   uint32_t instanced_draws;
   uint64_t triangles;
} PSGeometryPass;

typedef struct {
   uintptr_t buffer;
   uint32_t offset;
   uint32_t length;
   uint8_t slot;
   uint8_t storage;
   uint8_t has_sample;
   uint8_t sample[kVertexSampleBytes];
} PSGeometryVertexRecord;

typedef struct {
   uint8_t slot;
   uint32_t length;
   uint8_t data[kByteSampleBytes];
} PSGeometryByteRecord;

typedef struct {
   int32_t pass;
   uintptr_t pipeline;
   uint8_t indexed;
   uint8_t primitive;
   uint8_t index_type;
   uint8_t index_storage;
   uint32_t count;
   uint32_t instances;
   int32_t base_vertex;
   uintptr_t index_buffer;
   uint32_t index_offset;
   uint32_t index_length;
   uint32_t first_indices[kFirstIndexCount];
   uint8_t first_index_count;
   uint8_t vertex_count;
   uint8_t byte_count;
   PSGeometryVertexRecord vertex[kRecordedVertexSlots];
   PSGeometryByteRecord bytes[kRecordedByteSlots];
} PSGeometryDraw;

static __thread PSGeometryBinding t_vertex[kVertexSlotCount];
static __thread PSGeometryBytes t_bytes[kVertexSlotCount];
static __thread uintptr_t t_pipeline;
static __thread int t_pass;
static __thread bool t_own_encoder;
static __thread int t_own_work_depth;

static const char *const kGeometryLogPath = "/tmp/prismshade_geometry.txt";

static _Atomic bool g_capturing = false;
static _Atomic uint32_t g_pass_count = 0;
static _Atomic uint32_t g_record_count = 0;
static _Atomic uint32_t g_orphan_draws = 0;
static PSGeometryPass g_passes[kMaxPasses];
static PSGeometryDraw *g_records = NULL;

static _Atomic uint64_t g_frame_draws = 0;
static _Atomic uint64_t g_frame_triangles = 0;
static _Atomic uint64_t g_frame_encoders = 0;
static _Atomic uint64_t g_frame_indirect = 0;
static _Atomic uint64_t g_frame_executes = 0;
static unsigned long long g_frame_number = 0;
static unsigned long long g_counter_frames = 0;
static uint64_t g_counter_draws = 0;
static uint64_t g_counter_triangles = 0;
static uint64_t g_counter_encoders = 0;
static uint64_t g_counter_indirect = 0;
static uint64_t g_counter_executes = 0;

static os_unfair_lock g_pipeline_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, NSString *> *g_pipeline_summaries = nil;

typedef void (*set_pipeline_imp_t)(id, SEL, id);
typedef void (*set_vertex_buffer_imp_t)(id, SEL, id<MTLBuffer>, NSUInteger, NSUInteger);
typedef void (*set_vertex_buffers_imp_t)(id, SEL, const __unsafe_unretained id<MTLBuffer> *,
                                         const NSUInteger *, NSRange);
typedef void (*set_vertex_offset_imp_t)(id, SEL, NSUInteger, NSUInteger);
typedef void (*set_vertex_bytes_imp_t)(id, SEL, const void *, NSUInteger, NSUInteger);
typedef void (*draw_imp_t)(id, SEL, NSUInteger, NSUInteger, NSUInteger);
typedef void (*draw_instanced_imp_t)(id, SEL, NSUInteger, NSUInteger, NSUInteger, NSUInteger);
typedef void (*draw_base_imp_t)(id, SEL, NSUInteger, NSUInteger, NSUInteger, NSUInteger,
                                NSUInteger);
typedef void (*draw_indexed_imp_t)(id, SEL, NSUInteger, NSUInteger, NSUInteger, id<MTLBuffer>,
                                   NSUInteger);
typedef void (*draw_indexed_instanced_imp_t)(id, SEL, NSUInteger, NSUInteger, NSUInteger,
                                             id<MTLBuffer>, NSUInteger, NSUInteger);
typedef void (*draw_indexed_base_imp_t)(id, SEL, NSUInteger, NSUInteger, NSUInteger,
                                        id<MTLBuffer>, NSUInteger, NSUInteger, NSInteger,
                                        NSUInteger);
typedef void (*draw_indirect_imp_t)(id, SEL, NSUInteger, id<MTLBuffer>, NSUInteger);
typedef void (*draw_indexed_indirect_imp_t)(id, SEL, NSUInteger, NSUInteger, id<MTLBuffer>,
                                            NSUInteger, id<MTLBuffer>, NSUInteger);
typedef void (*execute_commands_imp_t)(id, SEL, id, NSRange);
typedef void (*execute_commands_indirect_imp_t)(id, SEL, id, id<MTLBuffer>, NSUInteger);

static set_pipeline_imp_t g_original_set_pipeline = NULL;
static set_vertex_buffer_imp_t g_original_set_vertex_buffer = NULL;
static set_vertex_buffers_imp_t g_original_set_vertex_buffers = NULL;
static set_vertex_offset_imp_t g_original_set_vertex_offset = NULL;
static set_vertex_bytes_imp_t g_original_set_vertex_bytes = NULL;
static draw_imp_t g_original_draw = NULL;
static draw_instanced_imp_t g_original_draw_instanced = NULL;
static draw_base_imp_t g_original_draw_base = NULL;
static draw_indexed_imp_t g_original_draw_indexed = NULL;
static draw_indexed_instanced_imp_t g_original_draw_indexed_instanced = NULL;
static draw_indexed_base_imp_t g_original_draw_indexed_base = NULL;
static draw_indirect_imp_t g_original_draw_indirect = NULL;
static draw_indexed_indirect_imp_t g_original_draw_indexed_indirect = NULL;
static execute_commands_imp_t g_original_execute_commands = NULL;
static execute_commands_indirect_imp_t g_original_execute_commands_indirect = NULL;

static bool g_capture_requested = false;

void ps_geometry_capture_request(void) {
   g_capture_requested = true;
}

bool ps_geometry_capture_decide(const char *environment_value, bool requested) {
   bool forced = environment_value != NULL && environment_value[0] != '\0';

   return forced ? environment_value[0] == '1' : requested;
}

bool ps_geometry_capture_enabled(void) {
   static bool enabled = false;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      enabled = ps_geometry_capture_decide(getenv("PS_GEOMETRY_CAPTURE"), g_capture_requested);
   });

   return enabled;
}

static IMP geometry_swizzle(Class target, const char *selector_name, IMP replacement) {
   Method method = class_getInstanceMethod(target, sel_registerName(selector_name));

   if (method == NULL) {
      return NULL;
   }

   IMP original = method_getImplementation(method);

   method_setImplementation(method, replacement);

   return original;
}

static const char *geometry_pixel_format_name(NSUInteger format) {
   switch (format) {
      case MTLPixelFormatInvalid: return "none";
      case MTLPixelFormatBGRA8Unorm: return "BGRA8";
      case MTLPixelFormatBGRA8Unorm_sRGB: return "BGRA8s";
      case MTLPixelFormatRGBA8Unorm: return "RGBA8";
      case MTLPixelFormatRGBA8Unorm_sRGB: return "RGBA8s";
      case MTLPixelFormatRGB10A2Unorm: return "RGB10A2";
      case MTLPixelFormatRG11B10Float: return "RG11B10F";
      case MTLPixelFormatRGBA16Float: return "RGBA16F";
      case MTLPixelFormatR8Unorm: return "R8";
      case MTLPixelFormatR16Float: return "R16F";
      case MTLPixelFormatR32Float: return "R32F";
      case MTLPixelFormatRG16Float: return "RG16F";
      case MTLPixelFormatDepth32Float: return "D32F";
      case MTLPixelFormatDepth16Unorm: return "D16";
      case MTLPixelFormatDepth32Float_Stencil8: return "D32FS8";
      default: return NULL;
   }
}

static void geometry_format_text(NSUInteger format, char *out, size_t size) {
   const char *name = geometry_pixel_format_name(format);

   if (name != NULL) {
      snprintf(out, size, "%s", name);
   } else {
      snprintf(out, size, "fmt%lu", (unsigned long)format);
   }
}

static const char *geometry_vertex_format_name(NSUInteger format) {
   switch (format) {
      case MTLVertexFormatFloat: return "f1";
      case MTLVertexFormatFloat2: return "f2";
      case MTLVertexFormatFloat3: return "f3";
      case MTLVertexFormatFloat4: return "f4";
      case MTLVertexFormatHalf2: return "h2";
      case MTLVertexFormatHalf3: return "h3";
      case MTLVertexFormatHalf4: return "h4";
      case MTLVertexFormatUChar4Normalized: return "u8x4n";
      case MTLVertexFormatUChar4: return "u8x4";
      case MTLVertexFormatUShort2: return "u16x2";
      case MTLVertexFormatUShort4: return "u16x4";
      case MTLVertexFormatShort2: return "s16x2";
      case MTLVertexFormatShort4: return "s16x4";
      case MTLVertexFormatShort2Normalized: return "s16x2n";
      case MTLVertexFormatShort4Normalized: return "s16x4n";
      case MTLVertexFormatUShort2Normalized: return "u16x2n";
      case MTLVertexFormatUShort4Normalized: return "u16x4n";
      case MTLVertexFormatInt1010102Normalized: return "i10x3n";
      case MTLVertexFormatUInt: return "u32";
      case MTLVertexFormatUInt2: return "u32x2";
      case MTLVertexFormatUInt4: return "u32x4";
      default: return NULL;
   }
}

static NSString *geometry_pipeline_summary(MTLRenderPipelineDescriptor *descriptor) {
   NSMutableString *summary = [NSMutableString string];
   char format_text[24];

   NSString *vertex_name = descriptor.vertexFunction.name != nil ? descriptor.vertexFunction.name : @"-";
   NSString *fragment_name = descriptor.fragmentFunction.name != nil ? descriptor.fragmentFunction.name : @"-";

   [summary appendFormat:@"vfn=%@ ffn=%@", vertex_name, fragment_name];

   MTLVertexDescriptor *vertex = descriptor.vertexDescriptor;
   bool has_layout = false;

   if (vertex != nil) {
      for (NSUInteger index = 0; index < kVertexSlotCount; index += 1) {
         MTLVertexBufferLayoutDescriptor *layout = vertex.layouts[index];

         if (layout.stride == 0) {
            continue;
         }

         has_layout = true;
         [summary appendFormat:@" L%lu:stride=%lu,step=%lu", (unsigned long)index,
                               (unsigned long)layout.stride, (unsigned long)layout.stepFunction];
      }

      for (NSUInteger index = 0; index < 31; index += 1) {
         MTLVertexAttributeDescriptor *attribute = vertex.attributes[index];

         if (attribute.format == MTLVertexFormatInvalid) {
            continue;
         }

         const char *name = geometry_vertex_format_name(attribute.format);

         if (name != NULL) {
            snprintf(format_text, sizeof(format_text), "%s", name);
         } else {
            snprintf(format_text, sizeof(format_text), "vf%lu", (unsigned long)attribute.format);
         }

         [summary appendFormat:@" A%lu:%s@%lu/b%lu", (unsigned long)index, format_text,
                               (unsigned long)attribute.offset,
                               (unsigned long)attribute.bufferIndex];
      }
   }

   if (!has_layout) {
      [summary appendString:@" vd=none"];
   }

   [summary appendString:@" colors="];

   for (NSUInteger index = 0; index < 8; index += 1) {
      NSUInteger format = descriptor.colorAttachments[index].pixelFormat;

      if (format == MTLPixelFormatInvalid) {
         continue;
      }

      geometry_format_text(format, format_text, sizeof(format_text));
      [summary appendFormat:@"%s,", format_text];
   }

   geometry_format_text(descriptor.depthAttachmentPixelFormat, format_text, sizeof(format_text));
   [summary appendFormat:@" depth=%s samples=%lu", format_text,
                         (unsigned long)descriptor.rasterSampleCount];

   return summary;
}

static void geometry_note_pipeline(id pipeline, NSString *summary) {
   if (pipeline == nil || summary == nil) {
      return;
   }

   NSNumber *key = @((uintptr_t)(__bridge void *)pipeline);

   os_unfair_lock_lock(&g_pipeline_lock);

   if (g_pipeline_summaries == nil) {
      g_pipeline_summaries = [NSMutableDictionary dictionary];
   }

   if (g_pipeline_summaries.count < kMaxPipelines) {
      g_pipeline_summaries[key] = summary;
   }

   os_unfair_lock_unlock(&g_pipeline_lock);
}

static NSString *geometry_pipeline_text(uintptr_t pipeline) {
   NSString *summary = nil;

   os_unfair_lock_lock(&g_pipeline_lock);
   summary = g_pipeline_summaries[@(pipeline)];
   os_unfair_lock_unlock(&g_pipeline_lock);

   return summary != nil ? summary : @"(created before the capture could see it)";
}

typedef id (*new_pipeline_imp_t)(id, SEL, MTLRenderPipelineDescriptor *, NSError **);
typedef id (*new_pipeline_handler_imp_t)(id, SEL, MTLRenderPipelineDescriptor *,
                                         MTLNewRenderPipelineStateCompletionHandler);
typedef id (*new_pipeline_reflection_imp_t)(id, SEL, MTLRenderPipelineDescriptor *,
                                            MTLPipelineOption,
                                            MTLAutoreleasedRenderPipelineReflection *,
                                            NSError **);
typedef id (*new_pipeline_options_handler_imp_t)(
   id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption,
   MTLNewRenderPipelineStateWithReflectionCompletionHandler);

static new_pipeline_imp_t g_original_new_pipeline = NULL;
static new_pipeline_handler_imp_t g_original_new_pipeline_handler = NULL;
static new_pipeline_reflection_imp_t g_original_new_pipeline_reflection = NULL;
static new_pipeline_options_handler_imp_t g_original_new_pipeline_options_handler = NULL;

static id replacement_new_pipeline(id self, SEL command, MTLRenderPipelineDescriptor *descriptor,
                                   NSError **error) {
   uint32_t classification = ps_geometry_scene_classify(descriptor);
   id pipeline = g_original_new_pipeline(self, command, descriptor, error);

   geometry_note_pipeline(pipeline, geometry_pipeline_summary(descriptor));
   ps_geometry_scene_note_pipeline(pipeline, classification);

   return pipeline;
}

static id replacement_new_pipeline_handler(id self, SEL command,
                                           MTLRenderPipelineDescriptor *descriptor,
                                           MTLNewRenderPipelineStateCompletionHandler handler) {
   NSString *summary = geometry_pipeline_summary(descriptor);
   uint32_t classification = ps_geometry_scene_classify(descriptor);

   MTLNewRenderPipelineStateCompletionHandler wrapped =
      ^(id<MTLRenderPipelineState> state, NSError *error) {
         geometry_note_pipeline(state, summary);
         ps_geometry_scene_note_pipeline(state, classification);

         if (handler != nil) {
            handler(state, error);
         }
      };

   return g_original_new_pipeline_handler(self, command, descriptor, wrapped);
}

static id replacement_new_pipeline_reflection(id self, SEL command,
                                              MTLRenderPipelineDescriptor *descriptor,
                                              MTLPipelineOption options,
                                              MTLAutoreleasedRenderPipelineReflection *reflection,
                                              NSError **error) {
   uint32_t classification = ps_geometry_scene_classify(descriptor);
   id pipeline = g_original_new_pipeline_reflection(self, command, descriptor, options,
                                                    reflection, error);

   geometry_note_pipeline(pipeline, geometry_pipeline_summary(descriptor));
   ps_geometry_scene_note_pipeline(pipeline, classification);

   return pipeline;
}

static id replacement_new_pipeline_options_handler(
   id self, SEL command, MTLRenderPipelineDescriptor *descriptor, MTLPipelineOption options,
   MTLNewRenderPipelineStateWithReflectionCompletionHandler handler) {
   NSString *summary = geometry_pipeline_summary(descriptor);
   uint32_t classification = ps_geometry_scene_classify(descriptor);

   MTLNewRenderPipelineStateWithReflectionCompletionHandler wrapped =
      ^(id<MTLRenderPipelineState> state, MTLRenderPipelineReflection *reflection,
        NSError *error) {
         geometry_note_pipeline(state, summary);
         ps_geometry_scene_note_pipeline(state, classification);

         if (handler != nil) {
            handler(state, reflection, error);
         }
      };

   return g_original_new_pipeline_options_handler(self, command, descriptor, options, wrapped);
}

void ps_geometry_capture_install_device_hooks(void) {
   if (!ps_geometry_capture_enabled()) {
      return;
   }

   static dispatch_once_t once;

   dispatch_once(&once, ^{
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         ps_diag_write(kGeometryLogPath, "GEOMETRY no default device, pipelines will not be described");

         return;
      }

      Class device_class = object_getClass(device);

      g_original_new_pipeline = (new_pipeline_imp_t)geometry_swizzle(
         device_class, "newRenderPipelineStateWithDescriptor:error:",
         (IMP)replacement_new_pipeline);
      g_original_new_pipeline_handler = (new_pipeline_handler_imp_t)geometry_swizzle(
         device_class, "newRenderPipelineStateWithDescriptor:completionHandler:",
         (IMP)replacement_new_pipeline_handler);
      g_original_new_pipeline_reflection = (new_pipeline_reflection_imp_t)geometry_swizzle(
         device_class, "newRenderPipelineStateWithDescriptor:options:reflection:error:",
         (IMP)replacement_new_pipeline_reflection);
      g_original_new_pipeline_options_handler =
         (new_pipeline_options_handler_imp_t)geometry_swizzle(
            device_class, "newRenderPipelineStateWithDescriptor:options:completionHandler:",
            (IMP)replacement_new_pipeline_options_handler);

      char line[256];

      snprintf(line, sizeof(line),
               "GEOMETRY device hooks on %s sync=%d handler=%d reflection=%d optionsHandler=%d",
               class_getName(device_class), g_original_new_pipeline != NULL,
               g_original_new_pipeline_handler != NULL,
               g_original_new_pipeline_reflection != NULL,
               g_original_new_pipeline_options_handler != NULL);
      ps_diag_write(kGeometryLogPath, line);
   });
}

static void replacement_set_pipeline(id self, SEL command, id pipeline) {
   g_original_set_pipeline(self, command, pipeline);
   t_pipeline = (uintptr_t)(__bridge void *)pipeline;
   ps_geometry_scene_set_pipeline(pipeline);
}

static void replacement_set_vertex_buffer(id self, SEL command, id<MTLBuffer> buffer,
                                          NSUInteger offset, NSUInteger index) {
   g_original_set_vertex_buffer(self, command, buffer, offset, index);
   ps_geometry_scene_bind_buffer(index, buffer, offset);

   if (index < kVertexSlotCount) {
      t_vertex[index].buffer = buffer;
      t_vertex[index].offset = offset;
      t_bytes[index].length = 0;
   }
}

static void replacement_set_vertex_buffers(id self, SEL command,
                                           const __unsafe_unretained id<MTLBuffer> *buffers,
                                           const NSUInteger *offsets, NSRange range) {
   g_original_set_vertex_buffers(self, command, buffers, offsets, range);

   for (NSUInteger index = 0; index < range.length; index += 1) {
      NSUInteger slot = range.location + index;

      ps_geometry_scene_bind_buffer(slot, buffers[index], offsets[index]);

      if (slot < kVertexSlotCount) {
         t_vertex[slot].buffer = buffers[index];
         t_vertex[slot].offset = offsets[index];
         t_bytes[slot].length = 0;
      }
   }
}

static void replacement_set_vertex_offset(id self, SEL command, NSUInteger offset,
                                          NSUInteger index) {
   g_original_set_vertex_offset(self, command, offset, index);
   ps_geometry_scene_bind_offset(index, offset);

   if (index < kVertexSlotCount) {
      t_vertex[index].offset = offset;
   }
}

static void replacement_set_vertex_bytes(id self, SEL command, const void *bytes,
                                         NSUInteger length, NSUInteger index) {
   g_original_set_vertex_bytes(self, command, bytes, length, index);
   ps_geometry_scene_bind_bytes(index, bytes, length);

   if (index >= kVertexSlotCount || bytes == NULL) {
      return;
   }

   t_vertex[index].buffer = nil;
   t_bytes[index].length = (uint32_t)length;
   memcpy(t_bytes[index].data, bytes, length < kByteSampleBytes ? length : kByteSampleBytes);
}

static void geometry_copy_vertex_slot(PSGeometryVertexRecord *record, int slot) {
   id<MTLBuffer> buffer = t_vertex[slot].buffer;
   NSUInteger offset = t_vertex[slot].offset;

   record->slot = (uint8_t)slot;
   record->buffer = (uintptr_t)(__bridge void *)buffer;
   record->offset = (uint32_t)offset;
   record->length = (uint32_t)buffer.length;
   record->storage = (uint8_t)buffer.storageMode;
   record->has_sample = 0;

   if (buffer.storageMode == MTLStorageModePrivate || buffer.contents == NULL) {
      return;
   }

   if (offset + kVertexSampleBytes > buffer.length) {
      return;
   }

   memcpy(record->sample, (const uint8_t *)buffer.contents + offset, kVertexSampleBytes);
   record->has_sample = 1;
}

static void geometry_record_draw(bool indexed, NSUInteger primitive, NSUInteger count,
                                 NSUInteger instances, NSInteger base_vertex,
                                 NSUInteger index_type, id<MTLBuffer> index_buffer,
                                 NSUInteger index_offset) {
   if (t_own_encoder) {
      return;
   }

   uint64_t instance_count = instances > 0 ? instances : 1;
   uint64_t triangles = ps_geometry_triangle_count((int)primitive, count) * instance_count;

   atomic_fetch_add_explicit(&g_frame_draws, 1, memory_order_relaxed);
   atomic_fetch_add_explicit(&g_frame_triangles, triangles, memory_order_relaxed);

   if (!atomic_load_explicit(&g_capturing, memory_order_relaxed) || g_records == NULL) {
      return;
   }

   if (t_pass < 0 || t_pass >= kMaxPasses) {
      atomic_fetch_add_explicit(&g_orphan_draws, 1, memory_order_relaxed);

      return;
   }

   g_passes[t_pass].draws += 1;
   g_passes[t_pass].triangles += triangles;

   if (instances > 1) {
      g_passes[t_pass].instanced_draws += 1;
   }

   uint32_t slot = atomic_fetch_add_explicit(&g_record_count, 1, memory_order_relaxed);

   if (slot >= kMaxRecords) {
      return;
   }

   PSGeometryDraw *draw = &g_records[slot];

   memset(draw, 0, sizeof(*draw));
   draw->pass = t_pass;
   draw->pipeline = t_pipeline;
   draw->indexed = indexed ? 1 : 0;
   draw->primitive = (uint8_t)primitive;
   draw->index_type = (uint8_t)index_type;
   draw->count = (uint32_t)count;
   draw->instances = (uint32_t)instance_count;
   draw->base_vertex = (int32_t)base_vertex;

   if (indexed && index_buffer != nil) {
      draw->index_buffer = (uintptr_t)(__bridge void *)index_buffer;
      draw->index_offset = (uint32_t)index_offset;
      draw->index_length = (uint32_t)index_buffer.length;
      draw->index_storage = (uint8_t)index_buffer.storageMode;

      NSUInteger index_size = index_type == MTLIndexTypeUInt16 ? 2 : 4;
      bool readable = index_buffer.storageMode != MTLStorageModePrivate
                      && index_buffer.contents != NULL;
      NSUInteger available = index_buffer.length > index_offset
                                ? (index_buffer.length - index_offset) / index_size : 0;
      NSUInteger take = available < kFirstIndexCount ? available : kFirstIndexCount;

      if (readable) {
         const uint8_t *base = (const uint8_t *)index_buffer.contents + index_offset;

         for (NSUInteger entry = 0; entry < take && entry < count; entry += 1) {
            draw->first_indices[entry] = index_size == 2 ? ((const uint16_t *)base)[entry]
                                                         : ((const uint32_t *)base)[entry];
            draw->first_index_count += 1;
         }
      }
   }

   for (int index = 0; index < kVertexSlotCount; index += 1) {
      if (t_vertex[index].buffer != nil && draw->vertex_count < kRecordedVertexSlots) {
         geometry_copy_vertex_slot(&draw->vertex[draw->vertex_count], index);
         draw->vertex_count += 1;
      }

      if (t_bytes[index].length > 0 && draw->byte_count < kRecordedByteSlots) {
         PSGeometryByteRecord *record = &draw->bytes[draw->byte_count];

         record->slot = (uint8_t)index;
         record->length = t_bytes[index].length;
         memcpy(record->data, t_bytes[index].data, kByteSampleBytes);
         draw->byte_count += 1;
      }
   }
}

static void replacement_draw(id self, SEL command, NSUInteger primitive, NSUInteger start,
                             NSUInteger count) {
   g_original_draw(self, command, primitive, start, count);
   geometry_record_draw(false, primitive, count, 1, 0, 0, nil, 0);
}

static void replacement_draw_instanced(id self, SEL command, NSUInteger primitive,
                                       NSUInteger start, NSUInteger count,
                                       NSUInteger instances) {
   g_original_draw_instanced(self, command, primitive, start, count, instances);
   geometry_record_draw(false, primitive, count, instances, 0, 0, nil, 0);
}

static void replacement_draw_base(id self, SEL command, NSUInteger primitive, NSUInteger start,
                                  NSUInteger count, NSUInteger instances,
                                  NSUInteger base_instance) {
   g_original_draw_base(self, command, primitive, start, count, instances, base_instance);
   geometry_record_draw(false, primitive, count, instances, 0, 0, nil, 0);
}

static void replacement_draw_indexed(id self, SEL command, NSUInteger primitive,
                                     NSUInteger count, NSUInteger index_type,
                                     id<MTLBuffer> index_buffer, NSUInteger index_offset) {
   g_original_draw_indexed(self, command, primitive, count, index_type, index_buffer,
                           index_offset);
   geometry_record_draw(true, primitive, count, 1, 0, index_type, index_buffer, index_offset);
   ps_geometry_scene_draw_indexed(primitive, count, index_type, index_buffer, index_offset, 1, 0, 0);
}

static void replacement_draw_indexed_instanced(id self, SEL command, NSUInteger primitive,
                                               NSUInteger count, NSUInteger index_type,
                                               id<MTLBuffer> index_buffer,
                                               NSUInteger index_offset, NSUInteger instances) {
   g_original_draw_indexed_instanced(self, command, primitive, count, index_type, index_buffer,
                                     index_offset, instances);
   geometry_record_draw(true, primitive, count, instances, 0, index_type, index_buffer,
                        index_offset);
   ps_geometry_scene_draw_indexed(primitive, count, index_type, index_buffer, index_offset,
                                  instances, 0, 0);
}

static void replacement_draw_indexed_base(id self, SEL command, NSUInteger primitive,
                                          NSUInteger count, NSUInteger index_type,
                                          id<MTLBuffer> index_buffer, NSUInteger index_offset,
                                          NSUInteger instances, NSInteger base_vertex,
                                          NSUInteger base_instance) {
   g_original_draw_indexed_base(self, command, primitive, count, index_type, index_buffer,
                                index_offset, instances, base_vertex, base_instance);
   geometry_record_draw(true, primitive, count, instances, base_vertex, index_type,
                        index_buffer, index_offset);
   ps_geometry_scene_draw_indexed(primitive, count, index_type, index_buffer, index_offset,
                                  instances, base_vertex, base_instance);
}

static void replacement_draw_indirect(id self, SEL command, NSUInteger primitive,
                                      id<MTLBuffer> buffer, NSUInteger offset) {
   g_original_draw_indirect(self, command, primitive, buffer, offset);

   if (!t_own_encoder) {
      atomic_fetch_add_explicit(&g_frame_indirect, 1, memory_order_relaxed);
   }
}

static void replacement_draw_indexed_indirect(id self, SEL command, NSUInteger primitive,
                                              NSUInteger index_type, id<MTLBuffer> index_buffer,
                                              NSUInteger index_offset, id<MTLBuffer> buffer,
                                              NSUInteger offset) {
   g_original_draw_indexed_indirect(self, command, primitive, index_type, index_buffer,
                                    index_offset, buffer, offset);

   if (!t_own_encoder) {
      atomic_fetch_add_explicit(&g_frame_indirect, 1, memory_order_relaxed);
   }
}

static void replacement_execute_commands(id self, SEL command, id commands, NSRange range) {
   g_original_execute_commands(self, command, commands, range);

   if (!t_own_encoder) {
      atomic_fetch_add_explicit(&g_frame_executes, 1, memory_order_relaxed);
   }
}

static void replacement_execute_commands_indirect(id self, SEL command, id commands,
                                                  id<MTLBuffer> buffer, NSUInteger offset) {
   g_original_execute_commands_indirect(self, command, commands, buffer, offset);

   if (!t_own_encoder) {
      atomic_fetch_add_explicit(&g_frame_executes, 1, memory_order_relaxed);
   }
}

void ps_geometry_capture_install(id render_encoder) {
   if (render_encoder == nil || !ps_geometry_capture_enabled()) {
      return;
   }

   static dispatch_once_t once;

   dispatch_once(&once, ^{
      Class encoder_class = object_getClass(render_encoder);

      g_original_set_pipeline = (set_pipeline_imp_t)geometry_swizzle(
         encoder_class, "setRenderPipelineState:", (IMP)replacement_set_pipeline);
      g_original_set_vertex_buffer = (set_vertex_buffer_imp_t)geometry_swizzle(
         encoder_class, "setVertexBuffer:offset:atIndex:", (IMP)replacement_set_vertex_buffer);
      g_original_set_vertex_buffers = (set_vertex_buffers_imp_t)geometry_swizzle(
         encoder_class, "setVertexBuffers:offsets:withRange:",
         (IMP)replacement_set_vertex_buffers);
      g_original_set_vertex_offset = (set_vertex_offset_imp_t)geometry_swizzle(
         encoder_class, "setVertexBufferOffset:atIndex:", (IMP)replacement_set_vertex_offset);
      g_original_set_vertex_bytes = (set_vertex_bytes_imp_t)geometry_swizzle(
         encoder_class, "setVertexBytes:length:atIndex:", (IMP)replacement_set_vertex_bytes);
      g_original_draw = (draw_imp_t)geometry_swizzle(
         encoder_class, "drawPrimitives:vertexStart:vertexCount:", (IMP)replacement_draw);
      g_original_draw_instanced = (draw_instanced_imp_t)geometry_swizzle(
         encoder_class, "drawPrimitives:vertexStart:vertexCount:instanceCount:",
         (IMP)replacement_draw_instanced);
      g_original_draw_base = (draw_base_imp_t)geometry_swizzle(
         encoder_class, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:",
         (IMP)replacement_draw_base);
      g_original_draw_indexed = (draw_indexed_imp_t)geometry_swizzle(
         encoder_class, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:",
         (IMP)replacement_draw_indexed);
      g_original_draw_indexed_instanced = (draw_indexed_instanced_imp_t)geometry_swizzle(
         encoder_class,
         "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:"
         "instanceCount:",
         (IMP)replacement_draw_indexed_instanced);
      g_original_draw_indexed_base = (draw_indexed_base_imp_t)geometry_swizzle(
         encoder_class,
         "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:"
         "instanceCount:baseVertex:baseInstance:",
         (IMP)replacement_draw_indexed_base);
      g_original_draw_indirect = (draw_indirect_imp_t)geometry_swizzle(
         encoder_class, "drawPrimitives:indirectBuffer:indirectBufferOffset:",
         (IMP)replacement_draw_indirect);
      g_original_draw_indexed_indirect = (draw_indexed_indirect_imp_t)geometry_swizzle(
         encoder_class,
         "drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:"
         "indirectBufferOffset:",
         (IMP)replacement_draw_indexed_indirect);
      g_original_execute_commands = (execute_commands_imp_t)geometry_swizzle(
         encoder_class, "executeCommandsInBuffer:withRange:",
         (IMP)replacement_execute_commands);
      g_original_execute_commands_indirect = (execute_commands_indirect_imp_t)geometry_swizzle(
         encoder_class, "executeCommandsInBuffer:indirectBuffer:indirectBufferOffset:",
         (IMP)replacement_execute_commands_indirect);

      char line[512];

      snprintf(line, sizeof(line),
               "GEOMETRY encoder hooks on %s pipeline=%d vbuffer=%d vbuffers=%d voffset=%d "
               "vbytes=%d draw=%d drawInstanced=%d drawBase=%d indexed=%d indexedInstanced=%d "
               "indexedBase=%d indirect=%d indexedIndirect=%d icb=%d icbIndirect=%d",
               class_getName(encoder_class), g_original_set_pipeline != NULL,
               g_original_set_vertex_buffer != NULL, g_original_set_vertex_buffers != NULL,
               g_original_set_vertex_offset != NULL, g_original_set_vertex_bytes != NULL,
               g_original_draw != NULL, g_original_draw_instanced != NULL,
               g_original_draw_base != NULL, g_original_draw_indexed != NULL,
               g_original_draw_indexed_instanced != NULL, g_original_draw_indexed_base != NULL,
               g_original_draw_indirect != NULL, g_original_draw_indexed_indirect != NULL,
               g_original_execute_commands != NULL, g_original_execute_commands_indirect != NULL);
      ps_diag_write(kGeometryLogPath, line);
   });
}

void ps_geometry_capture_enter_own_work(void) {
   t_own_work_depth += 1;
}

void ps_geometry_capture_leave_own_work(void) {
   if (t_own_work_depth > 0) {
      t_own_work_depth -= 1;
   }
}

void ps_geometry_capture_begin_encoder(id render_encoder, MTLRenderPassDescriptor *descriptor,
                                       bool scene_pass) {
   if (render_encoder == nil || !ps_geometry_capture_enabled()) {
      return;
   }

   memset(t_vertex, 0, sizeof(t_vertex));
   memset(t_bytes, 0, sizeof(t_bytes));
   t_pipeline = 0;
   t_pass = -1;
   t_own_encoder = t_own_work_depth > 0;

   MTLRenderPassColorAttachmentDescriptor *scene_color = descriptor.colorAttachments[0];
   uint32_t scene_width = scene_color.texture != nil ? (uint32_t)scene_color.texture.width : 0;
   uint32_t scene_height = scene_color.texture != nil ? (uint32_t)scene_color.texture.height : 0;
   bool continues_previous_pass = scene_color.loadAction == MTLLoadActionLoad;

   ps_geometry_scene_begin_encoder(scene_pass && !t_own_encoder, scene_width, scene_height,
                                   continues_previous_pass);

   if (t_own_encoder) {
      return;
   }

   atomic_fetch_add_explicit(&g_frame_encoders, 1, memory_order_relaxed);

   if (!atomic_load_explicit(&g_capturing, memory_order_relaxed)) {
      return;
   }

   uint32_t pass_index = atomic_fetch_add_explicit(&g_pass_count, 1, memory_order_relaxed);

   if (pass_index >= kMaxPasses) {
      return;
   }

   PSGeometryPass *pass = &g_passes[pass_index];

   memset(pass, 0, sizeof(*pass));

   for (NSUInteger index = 0; index < 8; index += 1) {
      id<MTLTexture> texture = descriptor.colorAttachments[index].texture;

      if (texture == nil) {
         continue;
      }

      if (pass->color_count == 0) {
         pass->width = (uint32_t)texture.width;
         pass->height = (uint32_t)texture.height;
         pass->color_format = (uint32_t)texture.pixelFormat;
         pass->samples = (uint32_t)texture.sampleCount;
         pass->texture_type = (uint32_t)texture.textureType;
      }

      pass->color_count += 1;
   }

   id<MTLTexture> depth = descriptor.depthAttachment.texture;

   if (depth != nil) {
      pass->depth_format = (uint32_t)depth.pixelFormat;

      if (pass->color_count == 0) {
         pass->width = (uint32_t)depth.width;
         pass->height = (uint32_t)depth.height;
         pass->samples = (uint32_t)depth.sampleCount;
         pass->texture_type = (uint32_t)depth.textureType;
      }
   }

   t_pass = (int)pass_index;
}

static int geometry_compare_pointers(const void *left, const void *right) {
   uintptr_t a = *(const uintptr_t *)left;
   uintptr_t b = *(const uintptr_t *)right;

   return a < b ? -1 : (a > b ? 1 : 0);
}

static uint32_t geometry_count_unique(uintptr_t *values, uint32_t count) {
   if (count == 0) {
      return 0;
   }

   qsort(values, count, sizeof(values[0]), geometry_compare_pointers);

   uint32_t unique = 1;

   for (uint32_t index = 1; index < count; index += 1) {
      unique += values[index] != values[index - 1] ? 1 : 0;
   }

   return unique;
}

static void geometry_hex(const uint8_t *data, size_t count, char *out, size_t size) {
   size_t length = 0;

   for (size_t index = 0; index < count && length + 3 < size; index += 1) {
      length += (size_t)snprintf(out + length, size - length, "%02x", data[index]);
   }

   out[length < size ? length : size - 1] = 0;
}

static void geometry_floats(const uint8_t *data, size_t count, char *out, size_t size) {
   size_t length = 0;

   for (size_t index = 0; index + 4 <= count && length + 14 < size; index += 4) {
      float value;

      memcpy(&value, data + index, sizeof(value));
      length += (size_t)snprintf(out + length, size - length, "%s%.4g", index == 0 ? "" : ",",
                                 (double)value);
   }

   out[length < size ? length : size - 1] = 0;
}

static const char *geometry_storage_name(uint8_t storage) {
   switch (storage) {
      case MTLStorageModeShared: return "shared";
      case MTLStorageModeManaged: return "managed";
      case MTLStorageModePrivate: return "private";
      default: return "other";
   }
}

static void geometry_write_draw(uint32_t number, const PSGeometryDraw *draw) {
   char line[1400];
   char text[256];
   size_t length = 0;

   length += (size_t)snprintf(
      line + length, sizeof(line) - length,
      "DRAW pass=%d n=%u pipe=%p %s prim=%u count=%u inst=%u baseV=%d", draw->pass, number,
      (void *)draw->pipeline, draw->indexed ? "indexed" : "arrays", draw->primitive, draw->count,
      draw->instances, draw->base_vertex);

   if (draw->indexed) {
      length += (size_t)snprintf(
         line + length, sizeof(line) - length, " ib=%p+%u len=%u %s type=%s first=[",
         (void *)draw->index_buffer, draw->index_offset, draw->index_length,
         geometry_storage_name(draw->index_storage),
         draw->index_type == MTLIndexTypeUInt16 ? "u16" : "u32");

      for (uint8_t index = 0; index < draw->first_index_count; index += 1) {
         length += (size_t)snprintf(line + length, sizeof(line) - length, "%s%u",
                                    index == 0 ? "" : ",", draw->first_indices[index]);
      }

      length += (size_t)snprintf(line + length, sizeof(line) - length, "]");
   }

   for (uint8_t index = 0; index < draw->vertex_count; index += 1) {
      const PSGeometryVertexRecord *slot = &draw->vertex[index];

      length += (size_t)snprintf(
         line + length, sizeof(line) - length, " | vb%u=%p+%u len=%u %s", slot->slot,
         (void *)slot->buffer, slot->offset, slot->length, geometry_storage_name(slot->storage));

      if (slot->has_sample) {
         geometry_floats(slot->sample, kVertexSampleBytes, text, sizeof(text));
         length += (size_t)snprintf(line + length, sizeof(line) - length, " f=[%s]", text);
      }
   }

   ps_diag_write(kGeometryLogPath, line);

   for (uint8_t index = 0; index < draw->byte_count; index += 1) {
      const PSGeometryByteRecord *bytes = &draw->bytes[index];
      char hex[kByteSampleBytes * 2 + 1];
      char floats[400];

      geometry_hex(bytes->data, kByteSampleBytes, hex, sizeof(hex));
      geometry_floats(bytes->data, kByteSampleBytes, floats, sizeof(floats));
      snprintf(line, sizeof(line), "BYTES pass=%d n=%u slot=%u len=%u f=[%s] hex=%s", draw->pass,
               number, bytes->slot, bytes->length, floats, hex);
      ps_diag_write(kGeometryLogPath, line);
   }
}

static void geometry_write_report(unsigned long long frame) {
   uint32_t seen_passes = atomic_load(&g_pass_count);
   uint32_t passes = seen_passes < kMaxPasses ? seen_passes : kMaxPasses;
   uint32_t seen_records = atomic_load(&g_record_count);
   uint32_t records = seen_records < kMaxRecords ? seen_records : kMaxRecords;
   char line[900];

   uint32_t indexed = 0;

   for (uint32_t index = 0; index < records; index += 1) {
      indexed += g_records[index].indexed;
   }

   snprintf(line, sizeof(line),
            "SNAPSHOT frame=%llu passes=%u draws=%u indexed=%u orphanDraws=%u recordsDropped=%u "
            "pipelinesKnown=%lu",
            frame, seen_passes, seen_records, indexed, atomic_load(&g_orphan_draws),
            seen_records > records ? seen_records - records : 0,
            (unsigned long)g_pipeline_summaries.count);
   ps_diag_write(kGeometryLogPath, line);

   uintptr_t *scratch = (uintptr_t *)malloc(sizeof(uintptr_t) * (records > 0 ? records : 1));

   if (scratch == NULL) {
      return;
   }

   for (uint32_t pass_index = 0; pass_index < passes; pass_index += 1) {
      const PSGeometryPass *pass = &g_passes[pass_index];
      char color_name[24];
      char depth_name[24];
      uint32_t vertex_count = 0;
      uint32_t index_count = 0;
      uint32_t shared = 0;
      uint32_t managed = 0;
      uint32_t private_count = 0;

      for (uint32_t index = 0; index < records; index += 1) {
         const PSGeometryDraw *draw = &g_records[index];

         if (draw->pass != (int32_t)pass_index) {
            continue;
         }

         for (uint8_t slot = 0; slot < draw->vertex_count; slot += 1) {
            shared += draw->vertex[slot].storage == MTLStorageModeShared ? 1 : 0;
            managed += draw->vertex[slot].storage == MTLStorageModeManaged ? 1 : 0;
            private_count += draw->vertex[slot].storage == MTLStorageModePrivate ? 1 : 0;
         }
      }

      uint32_t found = 0;

      for (uint32_t index = 0; index < records; index += 1) {
         if (g_records[index].pass == (int32_t)pass_index && g_records[index].vertex_count > 0) {
            scratch[found] = g_records[index].vertex[0].buffer;
            found += 1;
         }
      }

      vertex_count = geometry_count_unique(scratch, found);
      found = 0;

      for (uint32_t index = 0; index < records; index += 1) {
         if (g_records[index].pass == (int32_t)pass_index && g_records[index].indexed) {
            scratch[found] = g_records[index].index_buffer;
            found += 1;
         }
      }

      index_count = geometry_count_unique(scratch, found);
      geometry_format_text(pass->color_format, color_name, sizeof(color_name));
      geometry_format_text(pass->depth_format, depth_name, sizeof(depth_name));
      snprintf(line, sizeof(line),
               "PASS %u rt=%ux%u color=%s x%u depth=%s samples=%u type=%u draws=%u instanced=%u "
               "tris=%llu uniqueVB0=%u uniqueIB=%u vbSlots(shared=%u managed=%u private=%u)",
               pass_index, pass->width, pass->height, color_name, pass->color_count, depth_name,
               pass->samples, pass->texture_type, pass->draws, pass->instanced_draws,
               (unsigned long long)pass->triangles, vertex_count, index_count, shared, managed,
               private_count);
      ps_diag_write(kGeometryLogPath, line);
   }

   free(scratch);

   // The three passes that drew the most triangles are the ones a ray tracer would
   // build from, so their pipelines and first draws are spelled out.
   for (int rank = 0; rank < 3; rank += 1) {
      int best = -1;
      uint64_t best_triangles = 0;

      for (uint32_t pass_index = 0; pass_index < passes; pass_index += 1) {
         bool taken = g_passes[pass_index].draws == UINT32_MAX;

         if (!taken && g_passes[pass_index].triangles > best_triangles) {
            best = (int)pass_index;
            best_triangles = g_passes[pass_index].triangles;
         }
      }

      if (best < 0) {
         break;
      }

      uintptr_t pipelines[64];
      uint32_t pipeline_draws[64];
      uint32_t pipeline_count = 0;

      for (uint32_t index = 0; index < records; index += 1) {
         const PSGeometryDraw *draw = &g_records[index];

         if (draw->pass != best) {
            continue;
         }

         uint32_t match = pipeline_count;

         for (uint32_t known = 0; known < pipeline_count; known += 1) {
            if (pipelines[known] == draw->pipeline) {
               match = known;

               break;
            }
         }

         if (match == pipeline_count && pipeline_count < 64) {
            pipelines[pipeline_count] = draw->pipeline;
            pipeline_draws[pipeline_count] = 0;
            pipeline_count += 1;
         }

         if (match < pipeline_count) {
            pipeline_draws[match] += 1;
         }
      }

      for (uint32_t shown = 0; shown < 8 && shown < pipeline_count; shown += 1) {
         uint32_t top = shown;

         for (uint32_t candidate = shown + 1; candidate < pipeline_count; candidate += 1) {
            if (pipeline_draws[candidate] > pipeline_draws[top]) {
               top = candidate;
            }
         }

         uintptr_t swap_pipeline = pipelines[shown];
         uint32_t swap_draws = pipeline_draws[shown];

         pipelines[shown] = pipelines[top];
         pipeline_draws[shown] = pipeline_draws[top];
         pipelines[top] = swap_pipeline;
         pipeline_draws[top] = swap_draws;

         snprintf(line, sizeof(line), "PIPE pass=%d %p draws=%u %s", best,
                  (void *)pipelines[shown], pipeline_draws[shown],
                  geometry_pipeline_text(pipelines[shown]).UTF8String);
         ps_diag_write(kGeometryLogPath, line);
      }

      uint32_t written = 0;
      uint32_t instanced_written = 0;

      for (uint32_t index = 0; index < records; index += 1) {
         const PSGeometryDraw *draw = &g_records[index];

         if (draw->pass != best) {
            continue;
         }

         bool first_ten = written < 10;
         bool first_instanced = draw->instances > 1 && instanced_written < 3;

         if (first_ten || first_instanced) {
            geometry_write_draw(index, draw);
            written += first_ten ? 1 : 0;
            instanced_written += first_instanced ? 1 : 0;
         }
      }

      g_passes[best].draws = UINT32_MAX;
   }
}

void ps_geometry_capture_frame(void) {
   if (!ps_geometry_capture_enabled()) {
      return;
   }

   if (atomic_exchange(&g_capturing, false) && g_records != NULL) {
      geometry_write_report(g_frame_number);
   }

   g_frame_number += 1;
   g_counter_frames += 1;
   g_counter_draws += atomic_exchange(&g_frame_draws, 0);
   g_counter_triangles += atomic_exchange(&g_frame_triangles, 0);
   g_counter_encoders += atomic_exchange(&g_frame_encoders, 0);
   g_counter_indirect += atomic_exchange(&g_frame_indirect, 0);
   g_counter_executes += atomic_exchange(&g_frame_executes, 0);

   if (g_counter_frames >= kCounterReportFrames) {
      char line[320];
      double frames = (double)g_counter_frames;

      snprintf(line, sizeof(line),
               "FRAMES frame=%llu perFrame draws=%.0f triangles=%.0f encoders=%.1f indirect=%.1f "
               "executeCommands=%.1f",
               g_frame_number, (double)g_counter_draws / frames,
               (double)g_counter_triangles / frames, (double)g_counter_encoders / frames,
               (double)g_counter_indirect / frames, (double)g_counter_executes / frames);
      ps_diag_write(kGeometryLogPath, line);
      g_counter_frames = 0;
      g_counter_draws = 0;
      g_counter_triangles = 0;
      g_counter_encoders = 0;
      g_counter_indirect = 0;
      g_counter_executes = 0;
   }

   if (ps_geometry_frame_is_snapshot(g_frame_number)) {
      if (g_records == NULL) {
         g_records = (PSGeometryDraw *)calloc(kMaxRecords, sizeof(PSGeometryDraw));
      }

      atomic_store(&g_pass_count, 0);
      atomic_store(&g_record_count, 0);
      atomic_store(&g_orphan_draws, 0);
      memset(g_passes, 0, sizeof(g_passes));
      atomic_store(&g_capturing, g_records != NULL);
   }
}
