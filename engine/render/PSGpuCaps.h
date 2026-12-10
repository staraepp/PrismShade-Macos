#pragma once

#import <Metal/Metal.h>

// Apple silicon GPUs share memory with the CPU. Intel and AMD GPUs on macOS do not
// accept Shared textures at all (buffers are fine), so a texture the CPU writes
// there is Managed.
static inline BOOL ps_gpu_is_apple_family(id<MTLDevice> device) {
   return [device supportsFamily:MTLGPUFamilyApple1];
}

static inline MTLStorageMode ps_cpu_written_texture_storage(id<MTLDevice> device) {
   return ps_gpu_is_apple_family(device) ? MTLStorageModeShared : MTLStorageModeManaged;
}
