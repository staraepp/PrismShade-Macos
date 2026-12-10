#import "PSDepthResolveProbe.h"

#import "PSDiagnostics.h"

#include <ctype.h>
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <atomic>

namespace {

constexpr float kAcceptedError = 0.01f;
constexpr NSUInteger kProbeSize = 8;
constexpr int64_t kProbeTimeoutNanoseconds = 3LL * NSEC_PER_SEC;
constexpr size_t kRememberedProbeCount = 16;

// The fragment writes one sample of every pixel (sample 1); the clear covers the others.
NSString *const kProbeShaderSource = @
   "#include <metal_stdlib>\n"
   "using namespace metal;\n"
   "struct ProbeOutput {\n"
   "   float depth [[depth(any)]];\n"
   "   uint coverage [[sample_mask]];\n"
   "};\n"
   "vertex float4 probe_vertex(uint vertex_index [[vertex_id]]) {\n"
   "   float2 corner = float2(vertex_index == 1 ? 3.0 : -1.0, vertex_index == 2 ? 3.0 : -1.0);\n"
   "   return float4(corner, 0.0, 1.0);\n"
   "}\n"
   "fragment ProbeOutput probe_fragment(constant float &written [[buffer(0)]]) {\n"
   "   ProbeOutput output;\n"
   "   output.depth = written;\n"
   "   output.coverage = 2;\n"
   "   return output;\n"
   "}\n"
   "fragment float probe_read(depth2d<float> resolved [[texture(0)]], constant uint2 &center [[buffer(0)]]) {\n"
   "   return resolved.read(center);\n"
   "}\n";

struct RememberedProbe {
   uint64_t device_id;
   MTLPixelFormat format;
   NSUInteger sample_count;
   BOOL verified;
};

os_unfair_lock g_remembered_lock = OS_UNFAIR_LOCK_INIT;
RememberedProbe g_remembered[kRememberedProbeCount];
size_t g_remembered_count = 0;

bool format_has_stencil(MTLPixelFormat format) {
   return format == MTLPixelFormatDepth32Float_Stencil8 || format == MTLPixelFormatDepth24Unorm_Stencil8;
}

bool format_is_probed(MTLPixelFormat format) {
   return format == MTLPixelFormatDepth32Float || format_has_stencil(format);
}

// 24-bit depth exists only on Intel and AMD GPUs; asking an Apple GPU for such a texture
// is a Metal validation failure, not a nil.
bool device_has_format(id<MTLDevice> device, MTLPixelFormat format) {
   bool needs_24_bit_depth = format == MTLPixelFormatDepth24Unorm_Stencil8;

   return !needs_24_bit_depth || ![device supportsFamily:MTLGPUFamilyApple1];
}

PSDepthResolveProbe not_run(const char *reason) {
   PSDepthResolveProbe probe;
   memset(&probe, 0, sizeof(probe));
   snprintf(probe.reason, sizeof(probe.reason), "%s", reason);

   return probe;
}

id<MTLTexture> make_probe_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger sample_count, bool multisample) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                         width:kProbeSize
                                                                                        height:kProbeSize
                                                                                     mipmapped:NO];
   descriptor.storageMode = MTLStorageModePrivate;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

   if (multisample) {
      descriptor.textureType = MTLTextureType2DMultisample;
      descriptor.sampleCount = sample_count;
   }

   return [device newTextureWithDescriptor:descriptor];
}

void encode_resolve_pass(id<MTLCommandBuffer> buffer, id<MTLRenderPipelineState> pipeline,
                         id<MTLDepthStencilState> depth_state, id<MTLTexture> multisample_depth,
                         id<MTLTexture> resolve, MTLMultisampleDepthResolveFilter filter) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.depthAttachment.texture = multisample_depth;
   pass.depthAttachment.loadAction = MTLLoadActionClear;
   pass.depthAttachment.clearDepth = PS_DEPTH_RESOLVE_PROBE_CLEARED;
   pass.depthAttachment.storeAction = MTLStoreActionStoreAndMultisampleResolve;
   pass.depthAttachment.resolveTexture = resolve;
   pass.depthAttachment.depthResolveFilter = filter;

   if (format_has_stencil(multisample_depth.pixelFormat)) {
      pass.stencilAttachment.texture = multisample_depth;
      pass.stencilAttachment.loadAction = MTLLoadActionClear;
      pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
   }

   float written = PS_DEPTH_RESOLVE_PROBE_WRITTEN;
   id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:pipeline];
   [encoder setDepthStencilState:depth_state];
   [encoder setFragmentBytes:&written length:sizeof(written) atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// The centre texel of the resolve, read the way the effects runtime reads depth (a
// depth2d sample into a float target), so the number means the same for every depth
// format, which a raw blit of a packed 24-bit format would not.
void encode_center_readback(id<MTLCommandBuffer> buffer, id<MTLRenderPipelineState> read_pipeline,
                            id<MTLTexture> resolve, id<MTLTexture> read_target, id<MTLBuffer> destination,
                            NSUInteger offset) {
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.colorAttachments[0].texture = read_target;
   pass.colorAttachments[0].loadAction = MTLLoadActionClear;
   pass.colorAttachments[0].clearColor = MTLClearColorMake(-1.0, 0.0, 0.0, 0.0);
   pass.colorAttachments[0].storeAction = MTLStoreActionStore;

   uint32_t center[2] = {kProbeSize / 2, kProbeSize / 2};
   id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
   [encoder setRenderPipelineState:read_pipeline];
   [encoder setFragmentTexture:resolve atIndex:0];
   [encoder setFragmentBytes:center length:sizeof(center) atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];

   id<MTLBlitCommandEncoder> blit = [buffer blitCommandEncoder];
   [blit copyFromTexture:read_target
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(1, 1, 1)
                toBuffer:destination
       destinationOffset:offset
  destinationBytesPerRow:sizeof(float)
destinationBytesPerImage:sizeof(float)];
   [blit endEncoding];
}

id<MTLTexture> make_read_target(id<MTLDevice> device) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                         width:1
                                                                                        height:1
                                                                                     mipmapped:NO];
   descriptor.storageMode = MTLStorageModePrivate;
   descriptor.usage = MTLTextureUsageRenderTarget;

   return [device newTextureWithDescriptor:descriptor];
}

}

BOOL ps_depth_resolve_probe_accepts(float max_resolved, float min_resolved) {
   bool max_returned_written = fabsf(max_resolved - PS_DEPTH_RESOLVE_PROBE_WRITTEN) <= kAcceptedError;
   bool min_returned_cleared = fabsf(min_resolved - PS_DEPTH_RESOLVE_PROBE_CLEARED) <= kAcceptedError;

   return max_returned_written && min_returned_cleared;
}

PSDepthResolveProbe ps_depth_resolve_probe_run(id<MTLDevice> device, MTLPixelFormat format, NSUInteger sample_count) {
   @autoreleasepool {
      if (device == nil) {
         return not_run("no device");
      }

      if (!format_is_probed(format)) {
         return not_run("this depth format is not probed");
      }

      if (!device_has_format(device, format)) {
         return not_run("this GPU has no 24-bit depth format");
      }

      if (sample_count < 2 || ![device supportsTextureSampleCount:sample_count]) {
         return not_run("the device does not support this sample count");
      }

      NSError *error = nil;
      id<MTLLibrary> library = [device newLibraryWithSource:kProbeShaderSource options:nil error:&error];

      if (library == nil) {
         return not_run("the probe shader did not compile");
      }

      MTLRenderPipelineDescriptor *pipeline_descriptor = [MTLRenderPipelineDescriptor new];
      pipeline_descriptor.vertexFunction = [library newFunctionWithName:@"probe_vertex"];
      pipeline_descriptor.fragmentFunction = [library newFunctionWithName:@"probe_fragment"];
      pipeline_descriptor.rasterSampleCount = sample_count;
      pipeline_descriptor.depthAttachmentPixelFormat = format;

      if (format_has_stencil(format)) {
         pipeline_descriptor.stencilAttachmentPixelFormat = format;
      }

      id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:pipeline_descriptor
                                                                                   error:&error];

      MTLRenderPipelineDescriptor *read_descriptor = [MTLRenderPipelineDescriptor new];
      read_descriptor.vertexFunction = pipeline_descriptor.vertexFunction;
      read_descriptor.fragmentFunction = [library newFunctionWithName:@"probe_read"];
      read_descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
      id<MTLRenderPipelineState> read_pipeline = [device newRenderPipelineStateWithDescriptor:read_descriptor
                                                                                        error:&error];

      MTLDepthStencilDescriptor *depth_descriptor = [MTLDepthStencilDescriptor new];
      depth_descriptor.depthCompareFunction = MTLCompareFunctionAlways;
      depth_descriptor.depthWriteEnabled = YES;
      id<MTLDepthStencilState> depth_state = [device newDepthStencilStateWithDescriptor:depth_descriptor];

      id<MTLTexture> multisample_depth = make_probe_texture(device, format, sample_count, true);
      id<MTLTexture> max_resolve = make_probe_texture(device, format, sample_count, false);
      id<MTLTexture> min_resolve = make_probe_texture(device, format, sample_count, false);
      id<MTLTexture> max_read = make_read_target(device);
      id<MTLTexture> min_read = make_read_target(device);
      id<MTLBuffer> readback = [device newBufferWithLength:sizeof(float) * 2 options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> queue = [device newCommandQueue];

      bool resources_made = pipeline != nil && read_pipeline != nil && depth_state != nil && multisample_depth != nil
         && max_resolve != nil && min_resolve != nil && max_read != nil && min_read != nil && readback != nil
         && queue != nil;

      if (!resources_made) {
         return not_run("the probe resources could not be created");
      }

      memset(readback.contents, 0xFF, readback.length);

      id<MTLCommandBuffer> buffer = [queue commandBuffer];
      encode_resolve_pass(buffer, pipeline, depth_state, multisample_depth, max_resolve,
                          MTLMultisampleDepthResolveFilterMax);
      encode_resolve_pass(buffer, pipeline, depth_state, multisample_depth, min_resolve,
                          MTLMultisampleDepthResolveFilterMin);
      encode_center_readback(buffer, read_pipeline, max_resolve, max_read, readback, 0);
      encode_center_readback(buffer, read_pipeline, min_resolve, min_read, readback, sizeof(float));

      dispatch_semaphore_t finished = dispatch_semaphore_create(0);
      [buffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
         (void)completed;
         dispatch_semaphore_signal(finished);
      }];
      [buffer commit];

      long timed_out = dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, kProbeTimeoutNanoseconds));

      if (timed_out != 0) {
         return not_run("the GPU did not finish the probe in time");
      }

      if (buffer.status == MTLCommandBufferStatusError) {
         return not_run("the GPU reported an error for the probe");
      }

      const float *values = static_cast<const float *>(readback.contents);
      PSDepthResolveProbe probe;
      memset(&probe, 0, sizeof(probe));
      probe.ran = YES;
      probe.max_resolved = values[0];
      probe.min_resolved = values[1];

      return probe;
   }
}

BOOL ps_depth_resolve_max_verified(id<MTLDevice> device, MTLPixelFormat format, NSUInteger sample_count) {
   uint64_t device_id = device.registryID;

   os_unfair_lock_lock(&g_remembered_lock);

   for (size_t index = 0; index < g_remembered_count; index++) {
      const RememberedProbe &known = g_remembered[index];
      bool same_probe = known.device_id == device_id && known.format == format && known.sample_count == sample_count;

      if (same_probe) {
         BOOL verified = known.verified;
         os_unfair_lock_unlock(&g_remembered_lock);

         return verified;
      }
   }

   os_unfair_lock_unlock(&g_remembered_lock);

   PSDepthResolveProbe probe = ps_depth_resolve_probe_run(device, format, sample_count);
   BOOL verified = probe.ran && ps_depth_resolve_probe_accepts(probe.max_resolved, probe.min_resolved);
   char line[256];

   if (verified) {
      snprintf(line, sizeof(line),
               "DEPTHRESOLVE max filter verified on %s: fmt=%lu samples=%lu max=%.4f min=%.4f",
               device.name.UTF8String, (unsigned long)format, (unsigned long)sample_count,
               probe.max_resolved, probe.min_resolved);
   } else if (probe.ran) {
      snprintf(line, sizeof(line),
               "DEPTHRESOLVE max filter failed on %s: fmt=%lu samples=%lu max=%.4f min=%.4f (expected %.1f and %.1f); "
               "the game's depth pass stays untouched and depth effects are off",
               device.name.UTF8String, (unsigned long)format, (unsigned long)sample_count,
               probe.max_resolved, probe.min_resolved, PS_DEPTH_RESOLVE_PROBE_WRITTEN,
               PS_DEPTH_RESOLVE_PROBE_CLEARED);
   } else {
      snprintf(line, sizeof(line),
               "DEPTHRESOLVE max filter unavailable on %s: fmt=%lu samples=%lu: %s; the game's depth pass stays "
               "untouched and depth effects are off",
               device.name.UTF8String, (unsigned long)format, (unsigned long)sample_count, probe.reason);
   }

   ps_diag_write("/tmp/prismshade_depth.txt", line);

   os_unfair_lock_lock(&g_remembered_lock);

   if (g_remembered_count < kRememberedProbeCount) {
      g_remembered[g_remembered_count++] = {device_id, format, sample_count, verified};
   }

   os_unfair_lock_unlock(&g_remembered_lock);

   return verified;
}

namespace {

constexpr const char *kFilterRequestPath = "/tmp/prismshade_depth_filter";
constexpr uint64_t kFilterRecheckNanoseconds = 250ULL * NSEC_PER_MSEC;

std::atomic<bool> g_filter_follows_file{false};
std::atomic<bool> g_filter_is_sample0{false};
std::atomic<uint64_t> g_filter_checked_at{0};

void log_filter(const char *filter, const char *reason) {
   char line[192];

   snprintf(line, sizeof(line), "DEPTHRESOLVE comparison aid: the game's depth resolve is now the %s filter (%s)",
            filter, reason);
   ps_diag_write("/tmp/prismshade_depth.txt", line);
}

void follow_request_file_when_due() {
   uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
   uint64_t checked = g_filter_checked_at.load(std::memory_order_relaxed);
   bool due = now - checked >= kFilterRecheckNanoseconds;

   if (!due || !g_filter_checked_at.compare_exchange_strong(checked, now)) {
      return;
   }

   char text[16] = {0};
   FILE *file = fopen(kFilterRequestPath, "r");

   if (file != NULL) {
      fread(text, 1, sizeof(text) - 1, file);
      fclose(file);
   }

   bool wanted = ps_depth_resolve_filter_value_is_sample0(text);
   bool previous = g_filter_is_sample0.exchange(wanted);

   if (wanted != previous) {
      log_filter(wanted ? "first-sample" : "Max", "request file");
   }
}

}  // namespace

BOOL ps_depth_resolve_filter_value_is_sample0(const char *value) {
   static const char kRequest[] = "sample0";
   size_t length = sizeof(kRequest) - 1;

   if (value == NULL || strncmp(value, kRequest, length) != 0) {
      return NO;
   }

   for (const char *rest = value + length; *rest != '\0'; rest++) {
      if (!isspace((unsigned char)*rest)) {
         return NO;
      }
   }

   return YES;
}

BOOL ps_depth_resolve_filter_value_follows_file(const char *value) {
   return value != NULL && strcmp(value, "file") == 0;
}

MTLMultisampleDepthResolveFilter ps_depth_resolve_game_filter(void) {
   static dispatch_once_t decided;

   dispatch_once(&decided, ^{
      const char *requested = getenv("PS_DEPTH_RESOLVE_FILTER");

      if (ps_depth_resolve_filter_value_follows_file(requested)) {
         g_filter_follows_file.store(true);
         log_filter("Max", "following /tmp/prismshade_depth_filter, PS_DEPTH_RESOLVE_FILTER=file");
      } else if (ps_depth_resolve_filter_value_is_sample0(requested)) {
         g_filter_is_sample0.store(true);
         log_filter("first-sample", "PS_DEPTH_RESOLVE_FILTER=sample0");
      }
   });

   if (g_filter_follows_file.load(std::memory_order_relaxed)) {
      follow_request_file_when_due();
   }

   return g_filter_is_sample0.load(std::memory_order_relaxed) ? MTLMultisampleDepthResolveFilterSample0
                                                               : MTLMultisampleDepthResolveFilterMax;
}
