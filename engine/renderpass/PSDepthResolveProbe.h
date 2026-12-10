#pragma once

#import <Metal/Metal.h>

#ifdef __cplusplus
extern "C" {
#endif

// The depth the probe clears every sample to, and the depth it writes to one sample of each pixel.
// A resolve that honours the Max filter returns the written value; Min and sample 0 return the
// cleared one.
#define PS_DEPTH_RESOLVE_PROBE_CLEARED 0.2f
#define PS_DEPTH_RESOLVE_PROBE_WRITTEN 0.8f

typedef struct {
   BOOL ran;
   float max_resolved;
   float min_resolved;
   char reason[96];
} PSDepthResolveProbe;

// True when a Max resolve returned the written depth and a Min resolve of the same samples
// returned the cleared one, so the readback separates the two filters.
BOOL ps_depth_resolve_probe_accepts(float max_resolved, float min_resolved);

// Renders a small multisample depth target, resolves it once with Max and once with Min, and
// reads both back through a depth sample, as the effects read depth. Blocks until the GPU
// finishes or a few seconds pass. Depth32Float, Depth32Float_Stencil8 and, on GPUs that have
// it, Depth24Unorm_Stencil8 are probed.
PSDepthResolveProbe ps_depth_resolve_probe_run(id<MTLDevice> device, MTLPixelFormat format, NSUInteger sample_count);

// Whether the Max depth resolve may be forced on a game pass with this depth format and sample
// count. The probe runs once per device, format and sample count and its outcome is logged and
// remembered; a probe that could not run or did not pass answers NO, so the pass stays untouched.
BOOL ps_depth_resolve_max_verified(id<MTLDevice> device, MTLPixelFormat format, NSUInteger sample_count);

// Whether an PS_DEPTH_RESOLVE_FILTER value, or the text of the request file, asks for the
// first-sample filter. Only "sample0" does, optionally followed by white space such as the newline
// echo adds; anything else, including no value, keeps Max.
BOOL ps_depth_resolve_filter_value_is_sample0(const char *value);

// Whether an PS_DEPTH_RESOLVE_FILTER value asks to follow the request file instead of fixing the
// filter for the whole launch. Only the exact text "file" does.
BOOL ps_depth_resolve_filter_value_follows_file(const char *value);

// The filter the hook gives the game's depth resolve: Max, the verified default, unless the launch
// sets PS_DEPTH_RESOLVE_FILTER. "sample0" fixes the first-sample filter; "file" follows
// /tmp/prismshade_depth_filter, rechecked a few times a second, so one session can show the same
// scene under both resolves. Sample0 is a comparison aid that reproduces how a host reading only
// sample 0 of a multisampled depth sees Roblox. Not a supported setting: edges resolve to the wrong
// side of reversed-Z.
MTLMultisampleDepthResolveFilter ps_depth_resolve_game_filter(void);

#ifdef __cplusplus
}
#endif
