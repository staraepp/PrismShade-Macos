#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Describes how the runtime entered the client process. Loaders fill this in;
// the runtime only records it and never branches on it.
typedef struct {
   const char *loader_name;
} PSRuntimeStartInfo;

// Stable runtime entry point. Every loader, whatever its delivery mechanism,
// ends by calling this once inside the client process. Repeated calls are
// ignored, so a loader that can trigger more than one entry path stays safe.
// Returns nonzero when the runtime is running.
int ps_runtime_start(const PSRuntimeStartInfo *start_info);

#ifdef __cplusplus
}
#endif
