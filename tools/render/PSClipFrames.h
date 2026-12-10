#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <cstddef>
#include <cstdint>
#include <string>

#include "PSClipFormat.h"
#include "PSClipReader.h"

// What prismshade-render's commands share to put a recorded frame on the GPU and draw
// effects onto it with the frame's depth, clip planes and time.

struct PSClipGpu {
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   id<MTLComputePipelineState> unpack_depth = nil;
   MPSImageLanczosScale *scale = nil;
   id<MTLTexture> scene = nil;  // the recorded frame, with effects drawn onto it
   id<MTLTexture> depth_codes = nil;  // depth.mov's frame
   id<MTLTexture> depth = nil;  // Roblox's depth values again
   id<MTLTexture> scaled = nil;  // the scaled size, when scaling down
   uint64_t epoch = 0;
};

// The device, the depth decoder and the recorded frame's textures. When `width` and
// `height` differ from the crop, a Lanczos scale from the crop of the frame into them.
bool ps_clip_gpu_make(PSClipGpu &gpu, const PSClipInfo &info, uint32_t width, uint32_t height, uint32_t crop_width,
                      uint32_t crop_height, std::string &problem);

// One decoded recorded frame, held while effects prime on it.
struct PSClipDecoded {
   CVPixelBufferRef color = nullptr;
   CVPixelBufferRef depth = nullptr;
   uint32_t index = UINT32_MAX;

   ~PSClipDecoded() {
      release();
   }

   void release() {
      CVPixelBufferRelease(color);
      CVPixelBufferRelease(depth);
      color = nullptr;
      depth = nullptr;
      index = UINT32_MAX;
   }
};

// Decodes recorded frame `index`, the one after the last decoded. False at the end of
// the movies, with `problem` set when they are unreadable.
bool ps_clip_decode(PSClipReader &reader, uint32_t index, PSClipDecoded &decoded, std::string &problem);

bool ps_clip_upload(CVPixelBufferRef buffer, id<MTLTexture> texture, const char *name, std::string &problem);

// Draws the effects onto recorded frame `index`, already uploaded, with its depth,
// clip planes and time, and scales it down when there is a scaled size. While effects
// prime, time stands still, so "timeout" techniques and "pingpong" values do not
// move on frames that are not kept.
bool ps_clip_render(PSClipGpu &gpu, const PSClip &clip, uint32_t index, bool effects, bool priming, double max_frame_ms,
                    bool &encoded, std::string &problem);

// Every technique the preset turns on has built or failed, the last frame drew every
// one that built, and the pipelines that give effects depth are ready when frames have
// it. `ready` counts the techniques that built.
bool ps_clip_effects_settled(bool encoded, bool needs_depth, id<MTLDevice> device, size_t &ready);
