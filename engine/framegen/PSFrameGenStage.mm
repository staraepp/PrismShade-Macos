#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <ImageIO/ImageIO.h>
#include <sys/stat.h>
#include <unistd.h>

#include <ApplicationServices/ApplicationServices.h>
#include <atomic>
#include <os/lock.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "PSDiagnostics.h"
#include "PSFrameGenStage.h"
#include "PSFrameGenStageMath.h"

// Marker files and the dump folder of the stage's checks, as the Performance build names them.
#define PS_DIAG_FLAG_FRAMEGEN_DUMP "/tmp/prismshade_framegen_dump"
#define PS_DIAG_DIRECTORY_FRAMEGEN "/tmp/prismshade_framegen_dump_out"
#define PS_DIAG_FLAG_FRAMEGEN_BURST "/tmp/prismshade_framegen_burst"
#define PS_DIAG_FLAG_FRAMEGEN_SHARP "/tmp/prismshade_framegen_sharp"
#define PS_DIAG_FLAG_FRAMEGEN_NEAREST "/tmp/prismshade_framegen_nearest"

namespace {

constexpr int kIntervalWindow = 8;
constexpr int kMinimumIntervals = 4;
constexpr double kLongestGapSeconds = 1.0;
constexpr double kHitchRatio = 2.5;
constexpr int kHitchesBeforeNewPace = 4;
constexpr unsigned long long kDefaultReportEvery = 300;
constexpr unsigned long kMostPixels = 16000000;
constexpr NSUInteger kBlockSide = 8;
constexpr NSUInteger kMatchLanes = 32;
constexpr int kLumaLevels = 5;

// The block matching runs from the coarsest luma level to the finest. A level searches around the
// vectors its parent level found, so its reach adds to theirs: the whole search reaches 202 pixels
// of the full frame. The finest level must be the half size one, whose 8 pixel blocks are the 16
// pixel blocks the refinement works from.
struct MatchLevel {
   int luma_level;
   float scale;
   int radius;
};

constexpr MatchLevel kMatchLevels[kLumaLevels] = {
   {4, 32.0f, 4},
   {3, 16.0f, 3},
   {2, 8.0f, 2},
   {1, 4.0f, 2},
   {0, 2.0f, 1}
};
constexpr int kSlots = 5;
constexpr double kAbandonedSeconds = 1.0;
constexpr double kIdleSeconds = 0.3;
constexpr double kBridgeRatio = 2.0;
constexpr double kLeastLeadRefreshes = 1.5;
constexpr double kStartLeadRefreshes = 2.5;
constexpr double kShortestLeadRefreshes = 2.0;
constexpr double kMostLeadRefreshes = 4.0;
constexpr int kFlipsBeforeShorterLead = 600;
constexpr int kLateFlipsToLengthen = 4;
constexpr double kPhaseGain = 0.1;
constexpr double kMostPhaseStep = 0.001;
constexpr double kLongestWaitSeconds = 0.05;
constexpr int kMostInFlight = 3;
constexpr double kFlipPeriodSmoothing = 0.1;
constexpr double kLeaveWaitSeconds = 0.1;
constexpr double kStalledSeconds = 0.3;
constexpr double kShownRateWindowSeconds = 0.5;
constexpr double kReadyLagRise = 0.25;
constexpr double kReadyLagFall = 0.02;
constexpr int kUnshownPicturesToGiveUp = 30;
constexpr double kFirstBackOffSeconds = 2.0;
constexpr double kLongestBackOffSeconds = 30.0;
constexpr double kHealthySecondsToForgive = 60.0;
constexpr int kPickNothing = 0;
constexpr int kPickIdle = 1;
constexpr int kPickFrames = 2;

struct MatchParameters {
   uint32_t blocks[2];
   uint32_t parent_blocks[2];
   float scale;
   int32_t radius;
   int32_t has_parent;
   int32_t padding;
};

// The camera flow pass's argument, laid out as the shader's CameraParameters.
struct CameraParameters {
   float now[16];
   float before[16];
   float frame[2];
   float padding[2];
};

NSString *const kSource = @R"MSL(
#include <metal_stdlib>
using namespace metal;

constant float3 kLuma = float3(0.299, 0.587, 0.114);

struct MatchParameters {
   uint2 blocks;
   uint2 parentBlocks;
   float scale;
   int radius;
   int hasParent;
   int padding;
};

kernel void ps_fg_luma_from_color(texture2d<float, access::read> source [[texture(0)]],
                                  texture2d<float, access::write> target [[texture(1)]],
                                  uint2 gid [[thread_position_in_grid]]) {
   uint2 size = uint2(target.get_width(), target.get_height());
   if (gid.x >= size.x || gid.y >= size.y) {
      return;
   }

   uint2 limit = uint2(source.get_width() - 1, source.get_height() - 1);
   uint2 base = gid * 2;
   float sum = 0.0;

   for (uint y = 0; y < 2; y++) {
      for (uint x = 0; x < 2; x++) {
         sum += dot(source.read(min(base + uint2(x, y), limit)).rgb, kLuma);
      }
   }

   target.write(float4(sum * 0.25, 0.0, 0.0, 1.0), gid);
}

kernel void ps_fg_luma_from_luma(texture2d<float, access::read> source [[texture(0)]],
                                 texture2d<float, access::write> target [[texture(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
   uint2 size = uint2(target.get_width(), target.get_height());
   if (gid.x >= size.x || gid.y >= size.y) {
      return;
   }

   uint2 limit = uint2(source.get_width() - 1, source.get_height() - 1);
   uint2 base = gid * 2;
   float sum = 0.0;

   for (uint y = 0; y < 2; y++) {
      for (uint x = 0; x < 2; x++) {
         sum += source.read(min(base + uint2(x, y), limit)).r;
      }
   }

   target.write(float4(sum * 0.25, 0.0, 0.0, 1.0), gid);
}

// Mean absolute luma difference between the current frame's block, held in own_pixels, and the
// previous frame's block moved by the displacement.
static float block_cost(threadgroup const float *own_pixels, texture2d<float, access::read> previous,
                        int2 origin, int2 displacement, int2 size) {
   float sum = 0.0;

   for (int y = 0; y < 8; y++) {
      for (int x = 0; x < 8; x++) {
         int2 here = min(origin + int2(x, y), size - 1);
         int2 there = clamp(here + displacement, int2(0), size - 1);

         sum += abs(own_pixels[y * 8 + x] - previous.read(uint2(there)).r);
      }
   }

   return sum * (1.0 / 64.0);
}

// A block that its parent's vector already matches this well keeps that vector.
constant float kSettledCost = 0.01;
constant float kStepPenalty = 0.003;
constant float kBorrowedPenalty = 0.002;
constant float kAnchorMargin = 0.003;

// The vector found for a block points from the current frame to the same content in the previous
// one, in pixels of the full frame. One threadgroup of 32 lanes takes a block. The candidates are the
// vectors of the parent block and of the three neighbours of it nearest this block, and no motion,
// each searched a small way around; a vector that two of them share is tried once. The lanes try
// every 32nd candidate and their bests are merged the way a single pass over the candidates in order
// would pick: the lowest cost, and the first of equals. A block with no content to tell one vector
// from another keeps its parent's, where a search from nothing would settle on no motion and every
// finer level would start from it.
kernel void ps_fg_match(texture2d<float, access::read> current [[texture(0)]],
                        texture2d<float, access::read> previous [[texture(1)]],
                        texture2d<float, access::read> parent [[texture(2)]],
                        texture2d<float, access::write> flow [[texture(3)]],
                        constant MatchParameters &parameters [[buffer(0)]],
                        uint2 block [[threadgroup_position_in_grid]],
                        uint lane [[thread_index_in_threadgroup]]) {
   threadgroup float own_pixels[64];
   threadgroup float lane_cost[32];
   threadgroup uint lane_candidate[32];
   threadgroup int2 centers[5];
   threadgroup uint center_count;

   if (block.x >= parameters.blocks.x || block.y >= parameters.blocks.y) {
      return;
   }

   int2 size = int2(current.get_width(), current.get_height());
   int2 origin = int2(block) * 8;

   for (uint index = lane; index < 64; index += 32) {
      int2 here = min(origin + int2(int(index % 8), int(index / 8)), size - 1);

      own_pixels[index] = current.read(uint2(here)).r;
   }

   if (lane == 0) {
      int2 found[5];
      uint count = 0;
      uint tries = parameters.hasParent != 0 ? 5 : 1;

      for (uint which = 0; which < tries; which++) {
         int2 center = int2(0);

         if (parameters.hasParent != 0 && which < 4) {
            int2 own = int2(block / 2);
            int2 toward = int2((block.x & 1u) != 0 ? 1 : -1, (block.y & 1u) != 0 ? 1 : -1);
            int2 other = own + int2((which & 1u) != 0 ? toward.x : 0, (which & 2u) != 0 ? toward.y : 0);

            other = clamp(other, int2(0), int2(parameters.parentBlocks) - 1);
            center = int2(round(parent.read(uint2(other)).xy / parameters.scale));
         }

         bool is_new = true;

         for (uint known = 0; known < count; known++) {
            is_new = is_new && any(found[known] != center);
         }

         if (is_new) {
            found[count] = center;
            count += 1;
         }
      }

      for (uint index = 0; index < count; index++) {
         centers[index] = found[index];
      }

      center_count = count;
   }

   threadgroup_barrier(mem_flags::mem_threadgroup);

   float partial = 0.0;

   for (uint index = lane; index < 64; index += 32) {
      int2 here = min(origin + int2(int(index % 8), int(index / 8)), size - 1);
      int2 there = clamp(here + centers[0], int2(0), size - 1);

      partial += abs(own_pixels[index] - previous.read(uint2(there)).r);
   }

   float anchor_cost = simd_sum(partial) * (1.0 / 64.0);
   bool is_settled = parameters.hasParent != 0 && anchor_cost < kSettledCost;

   if (is_settled) {
      if (lane == 0) {
         flow.write(float4(float2(centers[0]) * parameters.scale, 0.0, 0.0), block);
      }

      return;
   }

   int side = 2 * parameters.radius + 1;
   uint per_center = uint(side * side);
   uint count = per_center * center_count;
   float best = 1.0e9;
   uint best_candidate = 0xffffffffu;

   for (uint candidate = lane; candidate < count; candidate += 32) {
      uint which = candidate / per_center;
      uint offset = candidate % per_center;
      int dx = int(offset % uint(side)) - parameters.radius;
      int dy = int(offset / uint(side)) - parameters.radius;
      float penalty = kStepPenalty * float(abs(dx) + abs(dy)) + (which == 0 ? 0.0 : kBorrowedPenalty);
      float cost = block_cost(own_pixels, previous, origin, centers[which] + int2(dx, dy), size) + penalty;

      if (cost < best) {
         best = cost;
         best_candidate = candidate;
      }
   }

   lane_cost[lane] = best;
   lane_candidate[lane] = best_candidate;

   threadgroup_barrier(mem_flags::mem_threadgroup);

   if (lane != 0) {
      return;
   }

   float lowest = lane_cost[0];
   uint winner = lane_candidate[0];

   for (uint other = 1; other < 32; other++) {
      bool is_lower = lane_cost[other] < lowest;
      bool is_first_of_equals = lane_cost[other] == lowest && lane_candidate[other] < winner;

      if (is_lower || is_first_of_equals) {
         lowest = lane_cost[other];
         winner = lane_candidate[other];
      }
   }

   uint winner_which = winner / per_center;
   uint winner_offset = winner % per_center;
   int2 best_displacement = centers[winner_which] + int2(int(winner_offset % uint(side)) - parameters.radius,
                                                         int(winner_offset / uint(side)) - parameters.radius);
   bool anchor_is_as_good = anchor_cost <= lowest + kAnchorMargin;

   if (anchor_is_as_good) {
      best_displacement = centers[0];
   }

   flow.write(float4(float2(best_displacement) * parameters.scale, 0.0, 0.0), block);
}

// The camera of a frame is sixteen floats: position and horizontal focal length, right axis and
// vertical focal length, up axis and near plane, forward axis and a flag.
struct CameraParameters {
   float4 now[4];
   float4 before[4];
   float2 frame;
   float2 padding;
};

// The motion every still surface has, from the scene depth and the two cameras: where this pixel's
// surface was on the previous frame's screen, minus where it is, in pixels of the full frame, the way
// a block vector reads. The third channel is one when the surface lies in front of the previous
// camera, so that it was on that screen at all. The depth is the game's own, reversed, so the
// distance along the view axis is the near plane over it.
kernel void ps_fg_camera_flow(texture2d<float, access::sample> depth [[texture(0)]],
                              texture2d<float, access::write> flow [[texture(1)]],
                              constant CameraParameters &camera [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
   if (gid.x >= flow.get_width() || gid.y >= flow.get_height()) {
      return;
   }

   constexpr sampler point_sampler(filter::nearest, address::clamp_to_edge);

   float2 uv = (float2(gid) + 0.5) / float2(flow.get_width(), flow.get_height());
   float raw = depth.sample(point_sampler, uv).r;
   float surface_distance = min(camera.now[2].w / max(raw, 1.0e-6), 100000.0);
   float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
   float3 ray = camera.now[3].xyz + ndc.x * camera.now[1].xyz / camera.now[0].w
                + ndc.y * camera.now[2].xyz / camera.now[1].w;
   float3 relative = camera.now[0].xyz + ray * surface_distance - camera.before[0].xyz;
   float previous_distance = dot(relative, camera.before[3].xyz);
   float2 previous_ndc = float2(dot(relative, camera.before[1].xyz) * camera.before[0].w,
                                dot(relative, camera.before[2].xyz) * camera.before[1].w)
                         / max(previous_distance, 1.0e-3);
   float2 previous_uv = float2(0.5 + 0.5 * previous_ndc.x, 0.5 - 0.5 * previous_ndc.y);
   bool is_in_front = previous_distance > camera.before[2].w;

   flow.write(float4((previous_uv - uv) * camera.frame, is_in_front ? 1.0 : 0.0, 0.0), gid);
}

// How far the two frames disagree around a pixel of the half size frame when the content moves by a
// vector, summed over three by three pixels. The vector is in pixels of the full frame.
static float agreement_cost(texture2d<float, access::sample> current,
                            texture2d<float, access::sample> previous, float2 position, float2 vector) {
   constexpr sampler linear_sampler(filter::linear, address::clamp_to_edge, coord::pixel);
   constexpr sampler point_sampler(filter::nearest, address::clamp_to_edge, coord::pixel);

   float2 shift = vector * 0.5;
   float cost = 0.0;

   for (int dy = -1; dy <= 1; dy++) {
      for (int dx = -1; dx <= 1; dx++) {
         float2 at = position + float2(dx, dy);

         cost += abs(current.sample(point_sampler, at).r - previous.sample(linear_sampler, at + shift).r);
      }
   }

   return cost;
}

// The camera's vector is taken over the best block vector when it explains the two frames about as
// well, which is the margin per pixel of the three by three. A glossy floor shows reflections that
// move differently from the floor and a flat one gives block matching nothing to hold, so the
// camera's vector is only ever one candidate and never the answer by itself.
constant float kCameraBias = 0.002;

// A vector for every pixel of the half size frame. The finest blocks are sixteen pixels across, so a
// block's vector carries over a motion edge into the content beside it. Each pixel takes, of the
// vectors of the four blocks nearest to it and of the camera's when there is one, the one under which
// the two frames agree best around it. This runs once for a pair of game frames, and the pictures
// made from the pair only look the vector up.
kernel void ps_fg_refine(texture2d<float, access::sample> current [[texture(0)]],
                         texture2d<float, access::sample> previous [[texture(1)]],
                         texture2d<float, access::sample> flow [[texture(2)]],
                         texture2d<float, access::write> dense [[texture(3)]],
                         texture2d<float, access::sample> camera_flow [[texture(4)]],
                         constant int &uses_camera [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
   if (gid.x >= dense.get_width() || gid.y >= dense.get_height()) {
      return;
   }

   constexpr sampler point_sampler(filter::nearest, address::clamp_to_edge, coord::pixel);

   float2 position = float2(gid) + 0.5;
   float2 base = floor(position / 8.0 - 0.5);
   float2 vectors[4];

   for (int index = 0; index < 4; index++) {
      vectors[index] = flow.sample(point_sampler, base + float2(index & 1, index >> 1) + 0.5).xy;
   }

   float4 camera_sample = camera_flow.sample(point_sampler, position);
   float2 camera_vector = camera_sample.xy;
   bool has_camera = uses_camera != 0 && camera_sample.z > 0.5;
   bool is_agreed = all(vectors[1] == vectors[0]) && all(vectors[2] == vectors[0])
                    && all(vectors[3] == vectors[0]);
   bool is_camera_agreed = !has_camera || all(camera_vector == vectors[0]);

   if (is_agreed && is_camera_agreed) {
      dense.write(float4(vectors[0], 0.0, 0.0), gid);

      return;
   }

   float best_cost = 1.0e9;
   float2 best_vector = vectors[0];

   for (int index = 0; index < 4; index++) {
      bool is_repeat = false;

      for (int earlier = 0; earlier < index; earlier++) {
         is_repeat = is_repeat || all(vectors[earlier] == vectors[index]);
      }

      if (is_repeat) {
         continue;
      }

      float cost = agreement_cost(current, previous, position, vectors[index]);

      if (cost < best_cost) {
         best_cost = cost;
         best_vector = vectors[index];
      }
   }

   if (has_camera) {
      float camera_cost = agreement_cost(current, previous, position, camera_vector);

      if (camera_cost <= best_cost + 9.0 * kCameraBias) {
         best_vector = camera_vector;
      }
   }

   dense.write(float4(best_vector, 0.0, 0.0), gid);
}

// The vector is looked up this many times again where the content came from.
constant int kVectorPasses = 2;

// How the warp trades a smooth picture for a sharp one: half the width of the stretch of the way over
// which the two frames share the picture, and the difference between what the two frames show where a
// vector says they agree, below which the vector is trusted and above which the nearer frame stands in.
struct WarpLook {
   float band;
   float trust_low;
   float trust_high;
};

// The picture a fraction of the way from the previous frame to the current one. Content at an
// output pixel was, in the current frame, the remaining share of its vector back from where it is
// and, in the previous frame, the fraction of its vector forward. The vector is the pixel's own, not
// a blend of its neighbours', which sits between two motions and matches neither, and it is the one
// at the place the content came from, because the vector that stands where the content lands is
// often a different surface's. Where the two frames disagree the vector is not to be trusted and the
// nearer frame stands in. The frames share the picture over the middle of the way only, so near
// either end it is that frame's own content, and a vector that is wrong shows no ghost of the other
// frame there. At zero this is the previous frame and at one the current one, whatever the vectors
// say. The alpha is always one: the stage's layer is laid over the game's, and whatever the game
// left in its own alpha must not show the game through.
kernel void ps_fg_warp(texture2d<float, access::sample> current [[texture(0)]],
                       texture2d<float, access::sample> previous [[texture(1)]],
                       texture2d<float, access::sample> flow [[texture(2)]],
                       texture2d<float, access::write> output [[texture(3)]],
                       constant float &fraction [[buffer(0)]],
                       constant WarpLook &look [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
   if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
      return;
   }

   constexpr sampler linear_sampler(filter::linear, address::clamp_to_edge, coord::pixel);
   constexpr sampler point_sampler(filter::nearest, address::clamp_to_edge, coord::pixel);

   float2 position = float2(gid) + 0.5;
   float2 vector = flow.sample(point_sampler, position / 2.0).xy;

   for (int pass = 0; pass < kVectorPasses; pass++) {
      float2 source = position - (1.0 - fraction) * vector;

      vector = flow.sample(point_sampler, source / 2.0).xy;
   }

   float4 from_current = current.sample(linear_sampler, position - (1.0 - fraction) * vector);
   float4 from_previous = previous.sample(linear_sampler, position + fraction * vector);
   float mismatch = dot(abs(from_current.rgb - from_previous.rgb), kLuma);
   float trust = 1.0 - smoothstep(look.trust_low, look.trust_high, mismatch);
   float4 nearer = fraction >= 0.5 ? current.sample(linear_sampler, position)
                                   : previous.sample(linear_sampler, position);
   float share = smoothstep(0.5 - look.band, 0.5 + look.band, fraction);
   float4 blended = mix(from_previous, from_current, share);

   output.write(float4(mix(nearer, blended, trust).rgb, 1.0), gid);
}
)MSL";

}


enum EntryState {
   kFree = 0,
   kCapturing = 1,
   kReady = 2
};

struct Entry {
   double time;
   unsigned long long sequence;
   unsigned long long previous_sequence;
   int state;
   int pins;
   int previous;
   bool has_flow;
   bool has_camera;
   float camera[16];
};

struct Pick {
   id<MTLTexture> current;
   id<MTLTexture> previous;
   id<MTLTexture> flow;
   float fraction;
   int first;
   int second;
   unsigned long long first_sequence;
   unsigned long long second_sequence;
   double first_time;
   double second_time;
};

static os_unfair_lock g_stats_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_ring_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_shown_lock = OS_UNFAIR_LOCK_INIT;
static double g_shown_window_start = 0.0;
static unsigned long long g_shown_window_outputs = 0;
static double g_shown_rate = 0.0;

static double g_intervals[kIntervalWindow];
static int g_interval_count = 0;
static int g_interval_next = 0;
static int g_hitch_streak = 0;
static double g_last_present_time = 0.0;
static bool g_running = false;
static std::atomic<double> g_mean{0.0};

static PSFrameGenHost g_host = {NULL, NULL};

static id<MTLComputePipelineState> g_luma_from_color = nil;
static id<MTLComputePipelineState> g_luma_from_luma = nil;
static id<MTLComputePipelineState> g_match = nil;
static id<MTLComputePipelineState> g_refine = nil;
static id<MTLComputePipelineState> g_camera_flow_pipeline = nil;
static id<MTLComputePipelineState> g_warp = nil;
static std::atomic<bool> g_pipelines_ready{false};

static NSUInteger g_width = 0;
static NSUInteger g_height = 0;
static MTLPixelFormat g_format = MTLPixelFormatInvalid;
static id<MTLTexture> g_history[kSlots];
static id<MTLTexture> g_luma[kSlots][kLumaLevels];
static id<MTLTexture> g_vectors[kSlots];
static id<MTLTexture> g_block_flow[kLumaLevels];
static id<MTLTexture> g_camera_flow = nil;
static id<MTLTexture> g_output = nil;

static Entry g_entries[kSlots];
static unsigned long long g_next_sequence = 1;
static int g_last_slot = -1;

static std::atomic<bool> g_presenting{false};
static std::atomic<unsigned long> g_generation{0};
static os_unfair_lock g_flip_lock = OS_UNFAIR_LOCK_INIT;
static double g_flip_period = 0.0;
static int g_in_flight = 0;
static double g_lead_refreshes = kStartLeadRefreshes;
static int g_on_time_flips = 0;
static double g_flip_last_seen = 0.0;
static int g_consecutive_late = 0;
static double g_grid_next = 0.0;
static dispatch_semaphore_t g_exit_signal = NULL;
static CAMetalLayer *g_game_layer = nil;
static CAMetalLayer *g_stage_layer = nil;
static id<MTLCommandQueue> g_stage_queue = nil;

static std::atomic<double> g_ready_lag{0.0};
static std::atomic<double> g_last_output_time{0.0};
static std::atomic<int> g_unshown_streak{0};
static double g_presenting_since = 0.0;
static double g_resume_time = 0.0;
static double g_back_off_until = 0.0;
static double g_change_wanted_since = 0.0;
static double g_running_since = 0.0;
static double g_back_off_seconds = kFirstBackOffSeconds;
static double g_last_give_up_time = 0.0;

static std::atomic<unsigned long long> g_captured{0};
static std::atomic<unsigned long long> g_camera_frames{0};
static std::atomic<unsigned long long> g_outputs{0};
static std::atomic<unsigned long long> g_held{0};
static std::atomic<unsigned long long> g_late{0};
static std::atomic<unsigned long long> g_skipped_pool{0};
static std::atomic<unsigned long long> g_idle_ticks{0};
static std::atomic<unsigned long long> g_flips_late{0};
static std::atomic<unsigned long long> g_flips_early{0};
static std::atomic<unsigned long long> g_missed_ticks{0};
static double g_drawable_wait_total = 0.0;
static double g_drawable_wait_worst = 0.0;
static unsigned long long g_drawable_wait_samples = 0;
static double g_cap_wait_total = 0.0;
static std::atomic<double> g_reported_delay{0.0};
static double g_work_milliseconds_total = 0.0;
static unsigned long long g_work_samples = 0;
static double g_output_milliseconds_total = 0.0;
static unsigned long long g_output_samples = 0;

static void write_line(const char *format, ...) {
   char line[320];
   va_list arguments;

   va_start(arguments, format);
   vsnprintf(line, sizeof(line), format, arguments);
   va_end(arguments);
   ps_diag_write("/tmp/prismshade_framegen.txt", line);
}

static double uptime_seconds(void) {
   return CACurrentMediaTime();
}

constexpr int kDumpSets = 6;
constexpr double kDumpSpacingSeconds = 0.4;
constexpr double kDumpDelaySeconds = 5.0;
constexpr int kBurstFrames = 8;
constexpr int kBursts = 3;
constexpr double kBurstSpacingSeconds = 1.0;

// The marker and the directory, moved into PS_DIAG_DIRECTORY when a test sets it so that a test run
// never answers to the marker of a game that is being investigated.
static void diagnostic_path(const char *path, char *out, size_t size) {
   const char *directory = getenv("PS_DIAG_DIRECTORY");
   const char *temporary = "/tmp/";
   size_t temporary_length = strlen(temporary);
   bool is_redirected = directory != NULL && directory[0] != '\0'
                        && strncmp(path, temporary, temporary_length) == 0;

   if (is_redirected) {
      snprintf(out, size, "%s/%s", directory, path + temporary_length);
   } else {
      snprintf(out, size, "%s", path);
   }
}

static void write_texture_png(id<MTLTexture> texture, NSString *path) {
   NSUInteger width = texture.width;
   NSUInteger height = texture.height;
   NSMutableData *bytes = [NSMutableData dataWithLength:width * height * 4];

   [texture getBytes:bytes.mutableBytes
         bytesPerRow:width * 4
          fromRegion:MTLRegionMake2D(0, 0, width, height)
         mipmapLevel:0];

   CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
   CGContextRef context = CGBitmapContextCreate(bytes.mutableBytes, width, height, 8, width * 4, space,
                                                kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
   CGImageRef image = context != NULL ? CGBitmapContextCreateImage(context) : NULL;
   CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);

   if (image != NULL && destination != NULL) {
      CGImageDestinationAddImage(destination, image, NULL);
      CGImageDestinationFinalize(destination);
   }

   if (destination != NULL) {
      CFRelease(destination);
   }

   if (image != NULL) {
      CGImageRelease(image);
   }

   if (context != NULL) {
      CGContextRelease(context);
   }

   CGColorSpaceRelease(space);
}

static id<MTLTexture> shared_copy_target(id<MTLTexture> source) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat
                                                         width:source.width
                                                        height:source.height
                                                     mipmapped:NO];

   descriptor.storageMode = MTLStorageModeShared;
   descriptor.usage = MTLTextureUsageShaderRead;

   return [source.device newTextureWithDescriptor:descriptor];
}

constexpr int kTimelinePictures = 1024;
constexpr int kTimelineFrames = 512;
constexpr double kTimelineWriteDelaySeconds = 0.5;

// What the presenter did with each picture it made, in the display's clock: the flip it planned for,
// the moment of the game it chose to show there, when it was made, when the display reported it and the
// GPU's start and end for it, with the two game frames it came from. A report says how often the
// display flipped late, never which pictures, and a recording of the screen adds its own load.
struct TimelinePicture {
   unsigned long long number;
   double flip;
   double moment;
   double made_at;
   double presented_at;
   double gpu_start;
   double gpu_end;
   unsigned long long first_sequence;
   unsigned long long second_sequence;
   double first_time;
   double second_time;
   float fraction;
   int look;
   bool is_late;
};

// A game frame as the stage saw it: when the game presented it, when its analysis was done on the
// CPU's clock and on the GPU's, and whether the camera's vector was a candidate for it.
struct TimelineFrame {
   unsigned long long sequence;
   unsigned long long previous_sequence;
   double captured_at;
   double ready_at;
   double gpu_end;
   bool uses_camera;
};

static os_unfair_lock g_timeline_lock = OS_UNFAIR_LOCK_INIT;
static TimelinePicture g_timeline_pictures[kTimelinePictures];
static TimelineFrame g_timeline_frames[kTimelineFrames];
static unsigned long long g_timeline_picture_count = 0;
static unsigned long long g_timeline_frame_count = 0;

// The number the picture is known by, which the display's and the GPU's reports find it again with.
static unsigned long long timeline_note_picture(TimelinePicture picture) {
   os_unfair_lock_lock(&g_timeline_lock);

   unsigned long long number = g_timeline_picture_count++;

   picture.number = number;
   g_timeline_pictures[number % kTimelinePictures] = picture;
   os_unfair_lock_unlock(&g_timeline_lock);

   return number;
}

static void timeline_note_presented(unsigned long long number, double presented_at) {
   os_unfair_lock_lock(&g_timeline_lock);

   TimelinePicture &picture = g_timeline_pictures[number % kTimelinePictures];

   if (picture.number == number) {
      picture.presented_at = presented_at;
   }

   os_unfair_lock_unlock(&g_timeline_lock);
}

static void timeline_note_gpu(unsigned long long number, double gpu_start, double gpu_end) {
   os_unfair_lock_lock(&g_timeline_lock);

   TimelinePicture &picture = g_timeline_pictures[number % kTimelinePictures];

   if (picture.number == number) {
      picture.gpu_start = gpu_start;
      picture.gpu_end = gpu_end;
   }

   os_unfair_lock_unlock(&g_timeline_lock);
}

static void timeline_note_frame(TimelineFrame frame) {
   os_unfair_lock_lock(&g_timeline_lock);
   g_timeline_frames[g_timeline_frame_count % kTimelineFrames] = frame;
   g_timeline_frame_count += 1;
   os_unfair_lock_unlock(&g_timeline_lock);
}

// The pictures and frames still held, oldest first, as lines of words and numbers in
// PS_DIAG_DIRECTORY_FRAMEGEN/timeline.txt. Times are seconds after the first picture's flip, which the
// first line gives on the clock of the machine; a picture the display never reported has -1 for its
// presented time and one whose GPU time never came has zeros.
static void write_timeline(void) {
   char directory[1024];

   diagnostic_path(PS_DIAG_DIRECTORY_FRAMEGEN, directory, sizeof(directory));

   NSString *folder = [NSString stringWithUTF8String:directory];
   NSMutableString *text = [NSMutableString string];

   os_unfair_lock_lock(&g_timeline_lock);

   unsigned long long picture_end = g_timeline_picture_count;
   unsigned long long frame_end = g_timeline_frame_count;
   unsigned long long picture_start = picture_end > kTimelinePictures ? picture_end - kTimelinePictures : 0;
   unsigned long long frame_start = frame_end > kTimelineFrames ? frame_end - kTimelineFrames : 0;
   double base = picture_end > picture_start ? g_timeline_pictures[picture_start % kTimelinePictures].flip : 0.0;

   [text appendFormat:@"base %.4f pictures %llu frames %llu\n", base, picture_end - picture_start,
                      frame_end - frame_start];

   for (unsigned long long number = picture_start; number < picture_end; number++) {
      const TimelinePicture &picture = g_timeline_pictures[number % kTimelinePictures];
      bool is_presented = picture.presented_at > 0.0;
      bool has_gpu_time = picture.gpu_end > 0.0;

      [text appendFormat:@"picture %llu flip %.4f moment %.4f made %.4f presented %.4f fraction %.4f "
                         @"first %llu %.4f second %llu %.4f late %d gpu %.4f %.4f look %d\n",
                         picture.number, picture.flip - base, picture.moment - base, picture.made_at - base,
                         is_presented ? picture.presented_at - base : -1.0, picture.fraction,
                         picture.first_sequence, picture.first_time - base, picture.second_sequence,
                         picture.second_time - base, picture.is_late ? 1 : 0,
                         has_gpu_time ? picture.gpu_start - base : 0.0,
                         has_gpu_time ? picture.gpu_end - base : 0.0, picture.look];
   }

   for (unsigned long long number = frame_start; number < frame_end; number++) {
      const TimelineFrame &frame = g_timeline_frames[number % kTimelineFrames];

      [text appendFormat:@"frame %llu previous %llu captured %.4f ready %.4f gpu_end %.4f camera %d\n",
                         frame.sequence, frame.previous_sequence, frame.captured_at - base,
                         frame.ready_at - base, frame.gpu_end - base, frame.uses_camera ? 1 : 0];
   }

   os_unfair_lock_unlock(&g_timeline_lock);

   [[NSFileManager defaultManager] createDirectoryAtPath:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
   [text writeToFile:[folder stringByAppendingPathComponent:@"timeline.txt"]
          atomically:YES
            encoding:NSUTF8StringEncoding
               error:nil];
   write_line("FRAMEGEN timeline of the last %llu pictures saved to %s",
              picture_end - picture_start, folder.UTF8String);
}

// Written a moment after a set is saved, so the display has reported the last pictures in it.
static void write_timeline_soon(void) {
   dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTimelineWriteDelaySeconds * NSEC_PER_SEC)),
                  dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                     write_timeline();
                  });
}

// Asked for once a picture is made, and answers yes for a few pictures about half way between two
// game frames once the marker file is kDumpDelaySeconds old, which leaves time to set the scene up
// after touching it. The last set removes the marker.
static bool dump_wanted(float fraction) {
   static double last_dump = 0.0;
   static int sets = 0;

   bool is_between = fraction > 0.3f && fraction < 0.7f;
   char marker[1024];

   diagnostic_path(PS_DIAG_FLAG_FRAMEGEN_DUMP, marker, sizeof(marker));

   struct stat marker_status;

   bool has_marker = is_between && stat(marker, &marker_status) == 0;
   bool is_aged = has_marker && difftime(time(NULL), marker_status.st_mtime) >= kDumpDelaySeconds;
   double now = uptime_seconds();

   if (!is_aged || now - last_dump < kDumpSpacingSeconds) {
      return false;
   }

   last_dump = now;
   sets += 1;

   if (sets >= kDumpSets) {
      unlink(marker);
      sets = 0;
   }

   write_timeline_soon();

   return true;
}

// Copies the two game frames, the vectors and the picture into textures the CPU can read, in the
// picture's own command buffer behind the warp, and writes them out when it has run. The vectors are
// what the warp read, so the picture can be made again from the files alone. The details are lines of
// text saved beside them.
static void dump_picture(id<MTLCommandBuffer> command_buffer, id<MTLTexture> previous,
                         id<MTLTexture> current, id<MTLTexture> flow, id<MTLTexture> picture,
                         float fraction, NSString *details) {
   static unsigned long long set_number = 0;
   char directory[1024];

   bool is_readable_format = previous.pixelFormat == MTLPixelFormatBGRA8Unorm
                             && picture.pixelFormat == previous.pixelFormat;

   if (!is_readable_format) {
      return;
   }

   diagnostic_path(PS_DIAG_DIRECTORY_FRAMEGEN, directory, sizeof(directory));

   NSString *folder = [NSString stringWithUTF8String:directory];

   [[NSFileManager defaultManager] createDirectoryAtPath:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];

   NSArray<id<MTLTexture>> *sources = @[previous, current, picture, flow];
   NSMutableArray<id<MTLTexture>> *copies = [NSMutableArray array];
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   for (id<MTLTexture> source in sources) {
      id<MTLTexture> copy = shared_copy_target(source);

      [blit copyFromTexture:source toTexture:copy];
      [copies addObject:copy];
   }

   [blit endEncoding];

   unsigned long long number = set_number++;

   // Encoding the pictures takes long enough to hold up the queue that runs the completion handlers, so
   // it is done on a queue of its own.
   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> __unused finished) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         NSArray<NSString *> *names = @[@"previous", @"current", @"picture"];

         for (NSUInteger index = 0; index < names.count; index++) {
            NSString *name = [NSString stringWithFormat:@"set%llu_%@.png", number, names[index]];

            write_texture_png(copies[index], [folder stringByAppendingPathComponent:name]);
         }

         id<MTLTexture> vectors = copies[3];
         NSMutableData *vector_bytes = [NSMutableData dataWithLength:vectors.width * vectors.height * 4];

         [vectors getBytes:vector_bytes.mutableBytes
               bytesPerRow:vectors.width * 4
                fromRegion:MTLRegionMake2D(0, 0, vectors.width, vectors.height)
               mipmapLevel:0];
         [vector_bytes writeToFile:[folder stringByAppendingPathComponent:[NSString stringWithFormat:@"set%llu_vectors.raw", number]]
                        atomically:YES];

         NSString *note = [NSString stringWithFormat:@"fraction=%.4f\nvectors=%lux%lu rg16float\n%@",
                                                      fraction, (unsigned long)vectors.width,
                                                      (unsigned long)vectors.height, details];

         [note writeToFile:[folder stringByAppendingPathComponent:[NSString stringWithFormat:@"set%llu.txt", number]]
                atomically:YES
                  encoding:NSUTF8StringEncoding
                     error:nil];
         write_line("FRAMEGEN dumped set %llu at fraction %.3f to %s", number, fraction,
                    folder.UTF8String);
      });
   }];
}

// What the game's present noted about the frame being captured, which is only valid until the next
// present notes its own: the depth texture, whether this frame's chain made a fresh copy of it, and
// the camera.
static id<MTLTexture> g_scene_depth = nil;
static unsigned long long g_scene_depth_copies_seen = 0;
static bool g_scene_depth_is_fresh = false;
static float g_scene_camera[16];
static bool g_scene_has_camera = false;

void ps_framegen_note_scene(void *depth_texture_ref, unsigned long long depth_copies,
                            const float *camera) {
   g_scene_depth = (__bridge id<MTLTexture>)depth_texture_ref;
   g_scene_depth_is_fresh = g_scene_depth != nil && depth_copies != g_scene_depth_copies_seen;
   g_scene_depth_copies_seen = depth_copies;
   g_scene_has_camera = camera != NULL;

   if (camera != NULL) {
      memcpy(g_scene_camera, camera, sizeof(g_scene_camera));
   }
}

const char *ps_framegen_shader_source(void) {
   return kSource.UTF8String;
}

static os_unfair_lock g_burst_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray *g_burst_frames = nil;
static NSMutableArray *g_burst_depths = nil;
static NSMutableArray<NSString *> *g_burst_notes = nil;
static NSMutableArray<NSNumber *> *g_burst_times = nil;
static int g_burst_pending = 0;
static int g_burst_finished = 0;
static double g_burst_last_frame = 0.0;

// Asked for once per captured game frame. Yes for kBurstFrames frames in a row, kBursts times
// kBurstSpacingSeconds apart, once the marker file is kDumpDelaySeconds old. The last run removes it.
static bool burst_wants_frame(double captured_at, id<MTLTexture> real) {
   if (real.pixelFormat != MTLPixelFormatBGRA8Unorm) {
      return false;
   }

   os_unfair_lock_lock(&g_burst_lock);

   bool is_collecting = g_burst_frames != nil;
   bool has_room = is_collecting && g_burst_frames.count < kBurstFrames;
   double last_frame = g_burst_last_frame;

   os_unfair_lock_unlock(&g_burst_lock);

   if (is_collecting) {
      return has_room;
   }

   char marker[1024];

   diagnostic_path(PS_DIAG_FLAG_FRAMEGEN_BURST, marker, sizeof(marker));

   struct stat marker_status;

   bool has_marker = stat(marker, &marker_status) == 0;
   bool is_aged = has_marker && difftime(time(NULL), marker_status.st_mtime) >= kDumpDelaySeconds;
   bool is_spaced = captured_at - last_frame >= kBurstSpacingSeconds;

   return is_aged && is_spaced;
}

// Writes a finished run on a queue of its own, one frame at a time so that the frames not yet
// written are the only ones held. burst<N>.txt has a line for each frame: its number, its seconds
// after the first, and what the game's present noted of it: the camera as a flag and sixteen floats and
// the depth copy's size, with the depth itself beside the frame as burst<N>_depth<I>.f32, raw floats.
static void write_burst(NSMutableArray *frames, NSMutableArray *depths, NSArray<NSString *> *notes,
                        NSArray<NSNumber *> *times, int number) {
   char directory[1024];

   diagnostic_path(PS_DIAG_DIRECTORY_FRAMEGEN, directory, sizeof(directory));

   NSString *folder = [NSString stringWithUTF8String:directory];

   [[NSFileManager defaultManager] createDirectoryAtPath:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      NSMutableString *note = [NSMutableString string];
      double first = times.firstObject.doubleValue;

      for (NSUInteger index = 0; index < frames.count; index++) {
         @autoreleasepool {
            NSString *name = [NSString stringWithFormat:@"burst%d_frame%lu.png", number, (unsigned long)index];

            write_texture_png(frames[index], [folder stringByAppendingPathComponent:name]);
            frames[index] = [NSNull null];

            id depth = depths[index];

            if ([depth conformsToProtocol:@protocol(MTLTexture)]) {
               id<MTLTexture> texture = depth;
               NSMutableData *bytes = [NSMutableData dataWithLength:texture.width * texture.height * sizeof(float)];
               NSString *depth_name = [NSString stringWithFormat:@"burst%d_depth%lu.f32", number, (unsigned long)index];

               [texture getBytes:bytes.mutableBytes
                     bytesPerRow:texture.width * sizeof(float)
                      fromRegion:MTLRegionMake2D(0, 0, texture.width, texture.height)
                     mipmapLevel:0];
               [bytes writeToFile:[folder stringByAppendingPathComponent:depth_name] atomically:NO];
               depths[index] = [NSNull null];
            }

            [note appendFormat:@"%lu %.4f %@\n", (unsigned long)index, times[index].doubleValue - first, notes[index]];
         }
      }

      [note writeToFile:[folder stringByAppendingPathComponent:[NSString stringWithFormat:@"burst%d.txt", number]]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:nil];
      write_line("FRAMEGEN burst %d saved %lu frames over %.0f ms to %s", number, (unsigned long)times.count,
                 (times.lastObject.doubleValue - first) * 1000.0, folder.UTF8String);
   });
}

static void burst_frame_copied(void) {
   NSMutableArray *frames = nil;
   NSMutableArray *depths = nil;
   NSMutableArray<NSString *> *notes = nil;
   NSMutableArray<NSNumber *> *times = nil;
   int number = 0;
   bool is_last_run = false;

   os_unfair_lock_lock(&g_burst_lock);
   g_burst_pending -= 1;

   bool is_complete = g_burst_pending == 0 && g_burst_frames.count == kBurstFrames;

   if (is_complete) {
      frames = g_burst_frames;
      depths = g_burst_depths;
      notes = g_burst_notes;
      times = g_burst_times;
      number = g_burst_finished;
      g_burst_frames = nil;
      g_burst_depths = nil;
      g_burst_notes = nil;
      g_burst_times = nil;
      g_burst_finished += 1;
      is_last_run = g_burst_finished >= kBursts;

      if (is_last_run) {
         g_burst_finished = 0;
      }
   }

   os_unfair_lock_unlock(&g_burst_lock);

   if (!is_complete) {
      return;
   }

   if (is_last_run) {
      char marker[1024];

      diagnostic_path(PS_DIAG_FLAG_FRAMEGEN_BURST, marker, sizeof(marker));
      unlink(marker);
   }

   write_burst(frames, depths, notes, times, number);
}

// Adds the game frame to the run being kept, copied into a texture the CPU can read by the blit that
// copies it into the ring, with the depth and the camera the present noted when it has them. The run is
// written when every copy in it has run.
static void burst_keep_frame(id<MTLBlitCommandEncoder> blit, id<MTLCommandBuffer> command_buffer,
                             id<MTLTexture> real, double captured_at) {
   id<MTLTexture> copy = shared_copy_target(real);

   [blit copyFromTexture:real toTexture:copy];

   id depth_copy = [NSNull null];
   NSMutableString *note = [NSMutableString string];

   if (g_scene_depth_is_fresh && g_scene_depth.pixelFormat == MTLPixelFormatR32Float) {
      id<MTLTexture> shared_depth = shared_copy_target(g_scene_depth);

      [blit copyFromTexture:g_scene_depth toTexture:shared_depth];
      depth_copy = shared_depth;
   }

   [note appendFormat:@"camera %d", g_scene_has_camera ? 1 : 0];

   for (int index = 0; index < 16; index++) {
      [note appendFormat:@" %.6f", g_scene_has_camera ? g_scene_camera[index] : 0.0f];
   }

   bool has_depth = depth_copy != [NSNull null];

   [note appendFormat:@" depth %lu %lu", has_depth ? (unsigned long)g_scene_depth.width : 0UL,
                      has_depth ? (unsigned long)g_scene_depth.height : 0UL];

   os_unfair_lock_lock(&g_burst_lock);

   if (g_burst_frames == nil) {
      g_burst_frames = [NSMutableArray array];
      g_burst_depths = [NSMutableArray array];
      g_burst_notes = [NSMutableArray array];
      g_burst_times = [NSMutableArray array];
   }

   [g_burst_frames addObject:copy];
   [g_burst_depths addObject:depth_copy];
   [g_burst_notes addObject:note];
   [g_burst_times addObject:@(captured_at)];
   g_burst_pending += 1;
   g_burst_last_frame = captured_at;
   os_unfair_lock_unlock(&g_burst_lock);

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> __unused finished) {
      burst_frame_copied();
   }];
}

// PrismShade: the menu's Frame generation switch drives the stage instead of PS_FRAMEGEN.
static std::atomic<int> g_wanted{0};

void ps_framegen_set_wanted(int wanted) {
   g_wanted.store(wanted != 0 ? 1 : 0);
}

int ps_framegen_enabled(void) {
   return g_wanted.load();
}

void ps_framegen_set_host(PSFrameGenHost host) {
   g_host = host;
}

static double refresh_period(void) {
   static double period = 1.0 / 60.0;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      double hertz = 0.0;
      const char *override_value = getenv("PS_FRAMEGEN_DISPLAY_HZ");

      if (override_value != NULL) {
         hertz = atof(override_value);
      } else {
         CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());

         if (mode != NULL) {
            hertz = CGDisplayModeGetRefreshRate(mode);
            CGDisplayModeRelease(mode);
         }
      }

      bool plausible = hertz >= 24.0 && hertz <= 360.0;

      // PrismShade: pictures are planned at 60 a second at most. On a 165 Hz display the stage
      // planned one every 6.1 ms, about 60 a second reached the screen, most of them late, and the
      // frames waiting behind them added about 100 ms of delay.
      bool is_overridden = override_value != NULL;
      double planned = plausible && !is_overridden ? fmin(hertz, 60.0) : hertz;

      period = plausible ? 1.0 / planned : 1.0 / 60.0;
   });

   return period;
}

// The rate pictures are made at. It is the display's unless PS_FRAMEGEN_OUTPUT_HZ names a faster
// one, which the launcher sets when the frame rate is unlocked: the stage layer then stops waiting
// for the display, each picture goes to the screen as it is made, and a slower display shows torn
// slices of several of them.
static double output_period(void) {
   static double period = 0.0;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      const char *requested = getenv("PS_FRAMEGEN_OUTPUT_HZ");
      double hertz = requested != NULL ? atof(requested) : 0.0;
      bool is_plausible = hertz >= 24.0 && hertz <= 360.0;
      bool is_faster = is_plausible && 1.0 / hertz < 0.9 * refresh_period();

      period = is_faster ? 1.0 / hertz : refresh_period();
   });

   return period;
}

static double mean_interval(void);

// A stall is left out of the average, so one hitch does not make the next normal gap look short.
// Several long gaps in a row are the game settling at a slower pace, which starts the average over.
static void note_interval(double interval) {
   bool usable = interval > 0.0 && interval < kLongestGapSeconds;

   if (!usable) {
      g_interval_count = 0;
      g_interval_next = 0;
      g_hitch_streak = 0;

      return;
   }

   double mean = mean_interval();
   bool is_hitch = mean > 0.0 && interval > mean * kHitchRatio;

   if (is_hitch) {
      g_hitch_streak += 1;

      if (g_hitch_streak < kHitchesBeforeNewPace) {
         return;
      }

      g_interval_count = 0;
      g_interval_next = 0;
   }

   g_hitch_streak = 0;
   g_intervals[g_interval_next] = interval;
   g_interval_next = (g_interval_next + 1) % kIntervalWindow;

   if (g_interval_count < kIntervalWindow) {
      g_interval_count += 1;
   }
}

static double mean_interval(void) {
   if (g_interval_count < kMinimumIntervals) {
      return 0.0;
   }

   double sum = 0.0;

   for (int index = 0; index < g_interval_count; index++) {
      sum += g_intervals[index];
   }

   return sum / (double)g_interval_count;
}

static void build_pipelines(id<MTLDevice> device) {
   CFTimeInterval started = CACurrentMediaTime();
   NSError *error = nil;
   id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];

   if (library == nil) {
      write_line("FRAMEGEN shaders failed: %s", error.localizedDescription.UTF8String);

      return;
   }

   NSDictionary<NSString *, NSString *> *names = @{
      @"luma_from_color": @"ps_fg_luma_from_color",
      @"luma_from_luma": @"ps_fg_luma_from_luma",
      @"match": @"ps_fg_match",
      @"refine": @"ps_fg_refine",
      @"camera_flow": @"ps_fg_camera_flow",
      @"warp": @"ps_fg_warp"
   };
   NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *built = [NSMutableDictionary dictionary];

   for (NSString *key in names) {
      id<MTLFunction> function = [library newFunctionWithName:names[key]];
      id<MTLComputePipelineState> state = function != nil
         ? [device newComputePipelineStateWithFunction:function error:&error]
         : nil;

      if (state == nil) {
         write_line("FRAMEGEN pipeline %s failed: %s", key.UTF8String,
                    error.localizedDescription.UTF8String);

         return;
      }

      built[key] = state;
   }

   g_luma_from_color = built[@"luma_from_color"];
   g_luma_from_luma = built[@"luma_from_luma"];
   g_match = built[@"match"];
   g_refine = built[@"refine"];
   g_camera_flow_pipeline = built[@"camera_flow"];
   g_warp = built[@"warp"];
   g_pipelines_ready.store(true);
   write_line("FRAMEGEN shaders built in %.1f ms", (CACurrentMediaTime() - started) * 1000.0);
}

// The shaders take a few hundred milliseconds to build, which the game must not wait for, so they
// are built beside it from the first present on and the stage starts when they are done.
static bool pipelines_are_ready(id<MTLDevice> device) {
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
         build_pipelines(device);
      });
   });

   return g_pipelines_ready.load();
}

static id<MTLTexture> make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width,
                                   NSUInteger height, NSString *label) {
   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                         width:width
                                                        height:height
                                                     mipmapped:NO];

   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
   descriptor.storageMode = MTLStorageModePrivate;

   id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];

   texture.label = label;

   return texture;
}

static NSUInteger half_of(NSUInteger value) {
   return (value + 1) / 2;
}

static NSUInteger blocks_for(NSUInteger value) {
   return (value + kBlockSide - 1) / kBlockSide;
}

static void reset_ring(void) {
   os_unfair_lock_lock(&g_ring_lock);

   for (int slot = 0; slot < kSlots; slot++) {
      g_entries[slot].state = kFree;
      g_entries[slot].previous = -1;
      g_entries[slot].has_flow = false;
      g_entries[slot].has_camera = false;
   }

   g_last_slot = -1;
   os_unfair_lock_unlock(&g_ring_lock);
}

static void stop_presenting(void);

static bool ensure_resources(id<MTLTexture> real) {
   bool same = g_history[0] != nil && g_width == real.width && g_height == real.height
               && g_format == real.pixelFormat;

   if (same) {
      return true;
   }

   unsigned long pixels = (unsigned long)real.width * (unsigned long)real.height;

   if (pixels > kMostPixels) {
      return false;
   }

   stop_presenting();
   reset_ring();

   id<MTLDevice> device = real.device;
   NSUInteger level_widths[kLumaLevels];
   NSUInteger level_heights[kLumaLevels];
   NSUInteger width = real.width;
   NSUInteger height = real.height;

   for (int level = 0; level < kLumaLevels; level++) {
      width = half_of(width);
      height = half_of(height);
      level_widths[level] = width;
      level_heights[level] = height;
   }

   for (int slot = 0; slot < kSlots; slot++) {
      g_history[slot] = make_texture(device, real.pixelFormat, real.width, real.height,
                                     @"PrismShade frame generation history");
      g_vectors[slot] = make_texture(device, MTLPixelFormatRG16Float, level_widths[0],
                                     level_heights[0], @"PrismShade frame generation vectors");

      for (int level = 0; level < kLumaLevels; level++) {
         g_luma[slot][level] = make_texture(device, MTLPixelFormatR8Unorm, level_widths[level],
                                            level_heights[level], @"PrismShade frame generation luma");
      }
   }

   for (int level = 0; level < kLumaLevels; level++) {
      g_block_flow[level] = make_texture(device, MTLPixelFormatRG16Float,
                                         blocks_for(level_widths[level]),
                                         blocks_for(level_heights[level]),
                                         @"PrismShade frame generation block flow");
   }

   g_camera_flow = make_texture(device, MTLPixelFormatRGBA16Float, level_widths[0], level_heights[0],
                                @"PrismShade frame generation camera flow");
   g_output = make_texture(device, real.pixelFormat, real.width, real.height,
                           @"PrismShade frame generation output");
   g_width = real.width;
   g_height = real.height;
   g_format = real.pixelFormat;
   write_line("FRAMEGEN resources %lux%lu format %lu", (unsigned long)g_width,
              (unsigned long)g_height, (unsigned long)g_format);

   return true;
}

// The slot a new capture goes into: one that holds nothing, or failing that the oldest frame that
// is neither the newest nor in the presenter's hands. A capture that was reserved and never run
// is given up on after a second.
static int reserve_slot(double now) {
   os_unfair_lock_lock(&g_ring_lock);

   int chosen = -1;
   double oldest = 0.0;

   for (int slot = 0; slot < kSlots; slot++) {
      Entry &entry = g_entries[slot];
      bool abandoned = entry.state == kCapturing && now - entry.time > kAbandonedSeconds;
      bool is_free = (entry.state == kFree || abandoned) && entry.pins == 0;
      bool is_old_frame = entry.state == kReady && entry.pins == 0 && slot != g_last_slot;

      if (is_free) {
         chosen = slot;

         break;
      }

      if (is_old_frame && (chosen < 0 || entry.time < oldest)) {
         chosen = slot;
         oldest = entry.time;
      }
   }

   if (chosen >= 0) {
      Entry &entry = g_entries[chosen];
      int previous = g_last_slot;
      bool previous_alive = previous >= 0 && g_entries[previous].state != kFree;

      entry.time = now;
      entry.sequence = g_next_sequence++;
      entry.state = kCapturing;
      entry.previous = previous_alive ? previous : -1;
      entry.previous_sequence = previous_alive ? g_entries[previous].sequence : 0;
      entry.has_flow = previous_alive;
      entry.has_camera = false;
      g_last_slot = chosen;
   }

   os_unfair_lock_unlock(&g_ring_lock);

   return chosen;
}

static bool two_frames_can_be_played(void) {
   os_unfair_lock_lock(&g_ring_lock);

   bool found = false;

   for (int slot = 0; slot < kSlots && !found; slot++) {
      Entry &entry = g_entries[slot];
      bool chained = entry.state == kReady && entry.has_flow && entry.previous >= 0
                     && g_entries[entry.previous].state == kReady
                     && g_entries[entry.previous].sequence == entry.previous_sequence;

      found = chained;
   }

   os_unfair_lock_unlock(&g_ring_lock);

   return found;
}

static double newest_ready_time(void) {
   os_unfair_lock_lock(&g_ring_lock);

   double newest = 0.0;

   for (int slot = 0; slot < kSlots; slot++) {
      if (g_entries[slot].state == kReady && g_entries[slot].time > newest) {
         newest = g_entries[slot].time;
      }
   }

   os_unfair_lock_unlock(&g_ring_lock);

   return newest;
}

// The ready frames in time order, the pair around the moment, and the pair held for the caller
// until unpin. Frames that were not matched against each other have no motion between them, so
// the one the moment has reached is shown as it is.
static int pick_frames(double moment, double longest_bridge, Pick *pick, bool *late) {
   os_unfair_lock_lock(&g_ring_lock);

   int slots[kSlots];
   double times[kSlots];
   int count = 0;

   for (int slot = 0; slot < kSlots; slot++) {
      if (g_entries[slot].state != kReady) {
         continue;
      }

      int place = count;

      while (place > 0 && times[place - 1] > g_entries[slot].time) {
         times[place] = times[place - 1];
         slots[place] = slots[place - 1];
         place -= 1;
      }

      times[place] = g_entries[slot].time;
      slots[place] = slot;
      count += 1;
   }

   if (count < 2) {
      os_unfair_lock_unlock(&g_ring_lock);

      return kPickNothing;
   }

   double newest = times[count - 1];

   *late = moment >= newest;

   if (moment - newest > kIdleSeconds) {
      os_unfair_lock_unlock(&g_ring_lock);

      return kPickIdle;
   }

   int index = 0;
   double fraction = 0.0;

   ps_framegen_playout(times, count, moment, longest_bridge, &index, &fraction);

   int earlier = slots[index];
   int later = slots[index + 1];
   bool chained = g_entries[later].has_flow
                  && g_entries[later].previous_sequence == g_entries[earlier].sequence;
   int first = earlier;
   int second = later;

   if (!chained) {
      int shown = moment >= times[index + 1] ? later : earlier;

      first = shown;
      second = shown;
      fraction = 0.0;
   }

   g_entries[first].pins += 1;

   if (second != first) {
      g_entries[second].pins += 1;
   }

   pick->current = g_history[second];
   pick->previous = g_history[first];
   pick->flow = g_vectors[second];
   pick->fraction = (float)fraction;
   pick->first = first;
   pick->second = second;
   pick->first_sequence = g_entries[first].sequence;
   pick->second_sequence = g_entries[second].sequence;
   pick->first_time = g_entries[first].time;
   pick->second_time = g_entries[second].time;
   os_unfair_lock_unlock(&g_ring_lock);

   return kPickFrames;
}

static void unpin(int first, int second) {
   os_unfair_lock_lock(&g_ring_lock);
   g_entries[first].pins -= 1;

   if (second != first) {
      g_entries[second].pins -= 1;
   }

   os_unfair_lock_unlock(&g_ring_lock);
}

// How long frames take from the game's present to being ready, smoothed so that a frame or two
// that took long moves it a little and a GPU that is behind for good moves it all the way, and it
// comes back down over a second or two once the GPU catches up.
static void note_ready_lag(double lag) {
   double current = g_ready_lag.load();
   double rate = lag > current ? kReadyLagRise : kReadyLagFall;

   g_ready_lag.store(current + rate * (lag - current));
}

static void publish(int slot, unsigned long long sequence) {
   os_unfair_lock_lock(&g_ring_lock);

   Entry &entry = g_entries[slot];
   bool is_published = entry.state == kCapturing && entry.sequence == sequence;
   double lag = is_published ? uptime_seconds() - entry.time : 0.0;

   if (is_published) {
      entry.state = kReady;
   }

   os_unfair_lock_unlock(&g_ring_lock);

   if (is_published) {
      note_ready_lag(lag);
   }
}

static unsigned long long report_every(void) {
   static unsigned long long every = kDefaultReportEvery;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      const char *value = getenv("PS_FRAMEGEN_REPORT_EVERY");
      long parsed = value != NULL ? atol(value) : 0;

      every = parsed > 0 ? (unsigned long long)parsed : kDefaultReportEvery;
   });

   return every;
}

static void note_gpu_time(id<MTLCommandBuffer> finished, double *total, unsigned long long *samples) {
   bool timed = finished.GPUEndTime > finished.GPUStartTime;

   if (!timed) {
      return;
   }

   os_unfair_lock_lock(&g_stats_lock);
   *total += (finished.GPUEndTime - finished.GPUStartTime) * 1000.0;
   *samples += 1;
   os_unfair_lock_unlock(&g_stats_lock);
}

// The pictures are planned on a grid one refresh apart, and the grid is not moved to chase each
// flip: a picture the display shows a refresh late, because the machine was busy, leaves the pictures
// after it evenly spaced in the game's time, where a plan that followed the flips would skip. The
// flips pull the grid gently toward the display, so it neither drifts away from the display's phase
// nor takes a refresh to find it.
static double plan_flip(double now, double nominal_period, bool advance) {
   double least = now + kLeastLeadRefreshes * nominal_period;

   os_unfair_lock_lock(&g_flip_lock);

   double period = g_flip_period > 0.0 ? g_flip_period : nominal_period;
   double flip = g_grid_next > 0.0 ? g_grid_next : now + g_lead_refreshes * nominal_period;

   while (flip < least) {
      flip += period;
   }

   if (advance) {
      g_grid_next = flip + period;
   }

   os_unfair_lock_unlock(&g_flip_lock);

   return flip;
}

static int pictures_in_flight(void) {
   os_unfair_lock_lock(&g_flip_lock);

   int pending = g_in_flight;

   os_unfair_lock_unlock(&g_flip_lock);

   return pending;
}

// How long before a flip its picture is made. The display takes two refreshes to show a picture on
// a quiet machine and more on a busy one, so the lead grows by half a refresh when several pictures
// in a row come up late, and shrinks again after ten seconds in which none did.
static double current_lead_refreshes(void) {
   os_unfair_lock_lock(&g_flip_lock);

   double lead = g_lead_refreshes;

   os_unfair_lock_unlock(&g_flip_lock);

   return lead;
}

// A flip the display reports. Gaps far from a refresh are the display skipping or the window being
// covered, and say nothing about its rate.
static void note_flip(unsigned long generation, double flipped_at, double planned_at,
                      double nominal_period) {
   if (g_generation.load() != generation) {
      return;
   }

   if (flipped_at > 0.0) {
      g_unshown_streak.store(0);
   } else {
      g_unshown_streak.fetch_add(1);
   }

   os_unfair_lock_lock(&g_flip_lock);
   g_in_flight -= 1;

   // Pictures that go to the screen the moment they are made have no display grid to follow, so
   // the grid keeps its own period and the lead stays where it started.
   bool follows_display = nominal_period >= 0.9 * refresh_period();

   if (flipped_at > 0.0 && follows_display) {
      double error = flipped_at - planned_at;
      bool is_late = error > 0.5 * nominal_period;

      if (is_late) {
         g_flips_late.fetch_add(1);
         g_on_time_flips = 0;
         g_consecutive_late += 1;
      } else {
         g_on_time_flips += 1;
         g_consecutive_late = 0;
      }

      if (error < -0.5 * nominal_period) {
         g_flips_early.fetch_add(1);
      }

      if (g_consecutive_late >= kLateFlipsToLengthen) {
         g_consecutive_late = 0;
         g_lead_refreshes = fmin(g_lead_refreshes + 0.5, kMostLeadRefreshes);
      } else if (g_on_time_flips >= kFlipsBeforeShorterLead) {
         g_on_time_flips = 0;
         g_lead_refreshes = fmax(g_lead_refreshes - 0.5, kShortestLeadRefreshes);
      }

      double correction = kPhaseGain * error;

      g_grid_next += fmax(-kMostPhaseStep, fmin(kMostPhaseStep, correction));

      if (g_flip_last_seen > 0.0) {
         double gap = flipped_at - g_flip_last_seen;
         bool is_one_refresh = gap > 0.5 * nominal_period && gap < 1.5 * nominal_period;

         if (is_one_refresh) {
            g_flip_period = g_flip_period > 0.0
                               ? g_flip_period + kFlipPeriodSmoothing * (gap - g_flip_period)
                               : gap;
         }
      }

      g_flip_last_seen = flipped_at;
   }

   if (g_flip_period <= 0.0) {
      g_flip_period = nominal_period;
   }

   os_unfair_lock_unlock(&g_flip_lock);
}

static void write_report(void) {
   os_unfair_lock_lock(&g_stats_lock);

   double work = g_work_samples > 0 ? g_work_milliseconds_total / (double)g_work_samples : 0.0;
   double output = g_output_samples > 0 ? g_output_milliseconds_total / (double)g_output_samples : 0.0;
   double wait_mean = g_drawable_wait_samples > 0
                         ? g_drawable_wait_total / (double)g_drawable_wait_samples
                         : 0.0;
   double wait_worst = g_drawable_wait_worst;
   double cap_wait = g_cap_wait_total;

   g_work_milliseconds_total = 0.0;
   g_work_samples = 0;
   g_output_milliseconds_total = 0.0;
   g_output_samples = 0;
   g_drawable_wait_total = 0.0;
   g_drawable_wait_worst = 0.0;
   g_drawable_wait_samples = 0;
   g_cap_wait_total = 0.0;
   os_unfair_lock_unlock(&g_stats_lock);
   write_line("FRAMEGEN captured=%llu camera=%llu outputs=%llu held=%llu late=%llu skipped_pool=%llu idle=%llu "
              "missed=%llu flips_late=%llu flips_early=%llu size=%lux%lu gap=%.1f ms delay=%.1f ms gpu=%.2f/%.2f ms "
              "drawable_wait=%.1f/%.1f ms cap_wait=%.0f ms ready=%.1f ms shown=%.0f lead=%.1f",
              g_captured.load(), g_camera_frames.load(), g_outputs.load(), g_held.load(), g_late.load(),
              g_skipped_pool.load(), g_idle_ticks.load(), g_missed_ticks.load(),
              g_flips_late.load(), g_flips_early.load(),
              (unsigned long)g_width, (unsigned long)g_height, g_mean.load() * 1000.0,
              g_reported_delay.load() * 1000.0, work, output, wait_mean * 1000.0,
              wait_worst * 1000.0, cap_wait * 1000.0, g_ready_lag.load() * 1000.0,
              ps_framegen_shown_per_second(),
              current_lead_refreshes());
}

// The stage's layer lies over the game's with the same size, format and colours. Anything that no
// longer matches is set again, because setting a property that has not changed would throw away the
// layer's drawables. Another window's layer can take the game's place, so the stage's layer is
// laid over whichever one is live.
static CAMetalLayer *prepare_stage_layer(CAMetalLayer *game) {
   [CATransaction begin];
   [CATransaction setDisableActions:YES];

   if (g_stage_layer == nil) {
      g_stage_layer = [CAMetalLayer layer];
      g_stage_layer.name = @"PrismShade frame generation";
      g_stage_layer.framebufferOnly = NO;
      g_stage_layer.opaque = NO;
      g_stage_layer.allowsNextDrawableTimeout = YES;
      g_stage_layer.presentsWithTransaction = NO;
   }

   CAMetalLayer *stage = g_stage_layer;
   CGSize size = CGSizeMake((CGFloat)g_width, (CGFloat)g_height);

   if (stage.device != game.device) {
      stage.device = game.device;
   }

   if (stage.pixelFormat != g_format) {
      stage.pixelFormat = g_format;
   }

   if (!CGSizeEqualToSize(stage.drawableSize, size)) {
      stage.drawableSize = size;
   }

   if (stage.contentsScale != game.contentsScale) {
      stage.contentsScale = game.contentsScale;
   }

   if (!CGRectEqualToRect(stage.frame, game.bounds)) {
      stage.frame = game.bounds;
   }

   if (stage.colorspace != game.colorspace) {
      stage.colorspace = game.colorspace;
   }

   // Waiting for the display unless pictures are made faster than it refreshes: they are planned a
   // period apart, and with sync off they would tear and lose that spacing when the game's layer is
   // unlocked.
   BOOL waits_for_display = output_period() >= 0.9 * refresh_period();

   if (stage.displaySyncEnabled != waits_for_display) {
      stage.displaySyncEnabled = waits_for_display;
   }

   if (stage.superlayer != game) {
      [stage removeFromSuperlayer];
      [game addSublayer:stage];
   }

   stage.hidden = NO;
   [CATransaction commit];

   return stage;
}

static void hide_stage_layer(void) {
   if (g_stage_layer == nil) {
      return;
   }

   [CATransaction begin];
   [CATransaction setDisableActions:YES];
   g_stage_layer.hidden = YES;
   [CATransaction commit];
}

struct WarpLook {
   float band;
   float trust_low;
   float trust_high;
};

enum Look {
   kLookNormal = 0,
   kLookSharp = 1,
   kLookNearest = 2
};

// A trust range below anything the two frames can differ by makes the nearer frame always stand in.
constexpr WarpLook kLooks[] = {{0.25f, 0.08f, 0.25f}, {0.02f, 0.04f, 0.12f}, {0.25f, -2.0f, -1.0f}};
constexpr const char *kLookNames[] = {"normal", "sharp", "nearest"};
constexpr double kLookCheckSeconds = 0.25;

int ps_framegen_warp_look(int index, float *band, float *trust_low, float *trust_high) {
   bool exists = index >= 0 && index < (int)(sizeof(kLooks) / sizeof(kLooks[0]));

   if (!exists) {
      return 0;
   }

   *band = kLooks[index].band;
   *trust_low = kLooks[index].trust_low;
   *trust_high = kLooks[index].trust_high;

   return 1;
}

// The warp's look, changed while a game runs by the two marker files, which are looked for a few
// times a second rather than for every picture. Only the presenter's thread asks.
static int current_look(void) {
   static double checked_at = 0.0;
   static int look = kLookNormal;

   double now = uptime_seconds();

   if (now - checked_at < kLookCheckSeconds) {
      return look;
   }

   checked_at = now;

   char sharp_marker[1024];
   char nearest_marker[1024];
   struct stat marker_status;

   diagnostic_path(PS_DIAG_FLAG_FRAMEGEN_SHARP, sharp_marker, sizeof(sharp_marker));
   diagnostic_path(PS_DIAG_FLAG_FRAMEGEN_NEAREST, nearest_marker, sizeof(nearest_marker));

   bool wants_nearest = stat(nearest_marker, &marker_status) == 0;
   bool wants_sharp = stat(sharp_marker, &marker_status) == 0;
   int wanted = wants_nearest ? kLookNearest : (wants_sharp ? kLookSharp : kLookNormal);

   if (wanted != look) {
      look = wanted;
      write_line("FRAMEGEN look %s", kLookNames[look]);
   }

   return look;
}

// One picture on the stage's layer, to be on the display at the given time: the moment it shows is
// a delay behind that time, placed between the two captured frames around it.
static void show_picture(double flip, double period, double *delay, id drawable,
                         unsigned long generation) {
   double mean = g_mean.load();
   double target_delay = ps_framegen_target_delay(mean, period, current_lead_refreshes() * period,
                                                  g_ready_lag.load());

   if (*delay < 0.0) {
      double newest = newest_ready_time();

      if (newest <= 0.0) {
         return;
      }

      *delay = flip > newest ? flip - newest : 0.0;
   }

   if (target_delay > 0.0) {
      *delay = ps_framegen_settle_delay(*delay, target_delay, period);
   }

   g_reported_delay.store(*delay);

   Pick pick = {};
   bool late = false;
   int found = pick_frames(flip - *delay, mean * kBridgeRatio, &pick, &late);

   if (found != kPickFrames) {
      return;
   }

   id<MTLTexture> target = [(id<CAMetalDrawable>)drawable texture];
   id<MTLCommandBuffer> command_buffer = [g_stage_queue commandBuffer];
   bool fits = target != nil && target.width == g_width && target.height == g_height;

   if (command_buffer == nil || !fits) {
      unpin(pick.first, pick.second);

      return;
   }

   command_buffer.label = @"PrismShade frame generation output";

   // The warp writes the drawable itself when the drawable takes shader writes, which saves a full
   // frame copy for every picture; a drawable that does not gets the picture copied in.
   bool writes_directly = (target.usage & MTLTextureUsageShaderWrite) != 0
                          && target.pixelFormat == g_format;
   static dispatch_once_t reported_path;

   dispatch_once(&reported_path, ^{
      write_line("FRAMEGEN pictures are %s the drawable",
                 writes_directly ? "written into" : "copied into");
   });

   float fraction = pick.fraction;
   int look_index = current_look();
   TimelinePicture record = {};

   record.flip = flip;
   record.moment = flip - *delay;
   record.made_at = uptime_seconds();
   record.first_sequence = pick.first_sequence;
   record.second_sequence = pick.second_sequence;
   record.first_time = pick.first_time;
   record.second_time = pick.second_time;
   record.fraction = fraction;
   record.is_late = late;
   record.look = look_index;

   unsigned long long picture_number = timeline_note_picture(record);
   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];

   encoder.label = @"PrismShade frame generation warp";
   [encoder setComputePipelineState:g_warp];
   [encoder setTexture:pick.current atIndex:0];
   [encoder setTexture:pick.previous atIndex:1];
   [encoder setTexture:pick.flow atIndex:2];
   [encoder setTexture:writes_directly ? target : g_output atIndex:3];
   [encoder setBytes:&fraction length:sizeof(fraction) atIndex:0];

   WarpLook look = kLooks[look_index];

   [encoder setBytes:&look length:sizeof(look) atIndex:1];
   [encoder dispatchThreads:MTLSizeMake(g_width, g_height, 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
   [encoder endEncoding];

   if (dump_wanted(fraction)) {
      NSString *details = [NSString stringWithFormat:@"picture=%llu first=%llu second=%llu late=%d look=%s\n",
                                                      picture_number, pick.first_sequence,
                                                      pick.second_sequence, late ? 1 : 0,
                                                      kLookNames[look_index]];

      dump_picture(command_buffer, pick.previous, pick.current, pick.flow,
                   writes_directly ? target : g_output, fraction, details);
   }

   if (!writes_directly) {
      id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

      blit.label = @"PrismShade frame generation present copy";
      [blit copyFromTexture:g_output toTexture:target];
      [blit endEncoding];
   }
   bool is_unsynced = output_period() < 0.9 * refresh_period();

   g_host.queue_present((__bridge void *)command_buffer, (__bridge void *)drawable,
                        is_unsynced ? 0.0 : flip - 0.8 * period);
   os_unfair_lock_lock(&g_flip_lock);
   g_in_flight += 1;
   os_unfair_lock_unlock(&g_flip_lock);

   [(id<MTLDrawable>)drawable addPresentedHandler:^(id<MTLDrawable> presented) {
      timeline_note_presented(picture_number, presented.presentedTime);
      note_flip(generation, presented.presentedTime, flip, period);
   }];

   int first = pick.first;
   int second = pick.second;

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      unpin(first, second);
      timeline_note_gpu(picture_number, finished.GPUStartTime, finished.GPUEndTime);
      note_gpu_time(finished, &g_output_milliseconds_total, &g_output_samples);
   }];
   [command_buffer commit];

   unsigned long long outputs = g_outputs.fetch_add(1) + 1;

   g_last_output_time.store(uptime_seconds());

   if (late) {
      g_late.fetch_add(1);
   }

   if (fraction == 0.0f && pick.first == pick.second) {
      g_held.fetch_add(1);
   }

   if (outputs % report_every() == 0) {
      write_report();
   }
}

// The display's clock is the flips it reports, not a timer of ours: a picture is made a lead before
// the flip it is expected to land on, and the moment it shows is chosen for that flip. A timer would
// drift against the display, and the pictures would bunch and gap in the game's time while the
// display kept showing one a refresh. The layer's wait for a free drawable keeps the stage from
// running ahead of a display that has fallen behind.
static void presenter_main(unsigned long generation, dispatch_semaphore_t exit_signal) {
   double period = output_period();
   double delay = -1.0;

   while (g_presenting.load() && g_generation.load() == generation) {
      @autoreleasepool {
         double lead = current_lead_refreshes() * period;
         double wake = plan_flip(uptime_seconds(), period, false) - lead;
         double now = uptime_seconds();

         if (wake > now) {
            [NSThread sleepForTimeInterval:wake - now];
         }

         double flip = plan_flip(uptime_seconds(), period, true);

         double waited = 0.0;

         while (pictures_in_flight() >= kMostInFlight && waited < kLongestWaitSeconds
                && g_presenting.load() && g_generation.load() == generation) {
            [NSThread sleepForTimeInterval:0.001];
            waited += 0.001;
         }

         double newest = newest_ready_time();
         bool has_news = newest > 0.0 && flip - (delay > 0.0 ? delay : 0.0) - newest <= kIdleSeconds;

         if (!has_news) {
            g_idle_ticks.fetch_add(1);
            [NSThread sleepForTimeInterval:period];

            continue;
         }

         CAMetalLayer *game = g_game_layer;
         CAMetalLayer *stage = game != nil ? prepare_stage_layer(game) : nil;
         double asked_at = uptime_seconds();
         void *retained = stage != nil && g_host.next_drawable != NULL
                             ? g_host.next_drawable((__bridge void *)stage)
                             : NULL;
         double wait = uptime_seconds() - asked_at;
         id drawable = (__bridge_transfer id)retained;
         bool still_wanted = g_presenting.load() && g_generation.load() == generation;

         os_unfair_lock_lock(&g_stats_lock);
         g_drawable_wait_total += wait;
         g_drawable_wait_samples += 1;
         g_drawable_wait_worst = wait > g_drawable_wait_worst ? wait : g_drawable_wait_worst;
         g_cap_wait_total += waited;
         os_unfair_lock_unlock(&g_stats_lock);

         if (drawable != nil && still_wanted) {
            show_picture(flip, period, &delay, drawable, generation);
         } else if (still_wanted) {
            g_missed_ticks.fetch_add(1);
         }
      }
   }

   dispatch_semaphore_signal(exit_signal);
}

static void start_presenting(CAMetalLayer *game, id<MTLCommandQueue> game_queue) {
   if (g_host.next_drawable == NULL || g_host.queue_present == NULL) {
      return;
   }

   if (g_stage_queue == nil) {
      g_stage_queue = [game_queue.device newCommandQueue];
      g_stage_queue.label = @"PrismShade frame generation";
   }

   g_game_layer = game;
   prepare_stage_layer(game);

   unsigned long generation = g_generation.fetch_add(1) + 1;
   dispatch_semaphore_t exit_signal = dispatch_semaphore_create(0);

   g_exit_signal = exit_signal;
   os_unfair_lock_lock(&g_flip_lock);
   g_flip_period = 0.0;
   g_flip_last_seen = 0.0;
   g_grid_next = 0.0;
   g_in_flight = 0;
   g_lead_refreshes = kStartLeadRefreshes;
   g_on_time_flips = 0;
   g_consecutive_late = 0;
   os_unfair_lock_unlock(&g_flip_lock);
   g_presenting_since = uptime_seconds();
   os_unfair_lock_lock(&g_shown_lock);
   g_shown_window_start = g_presenting_since;
   g_shown_window_outputs = g_outputs.load();
   g_shown_rate = 0.0;
   os_unfair_lock_unlock(&g_shown_lock);
   g_last_output_time.store(0.0);
   g_unshown_streak.store(0);

   bool was_healthy = g_presenting_since - g_last_give_up_time > kHealthySecondsToForgive;

   g_back_off_seconds = was_healthy ? kFirstBackOffSeconds : g_back_off_seconds;
   g_presenting.store(true);

   NSThread *thread = [[NSThread alloc] initWithBlock:^{
      presenter_main(generation, exit_signal);
   }];

   thread.name = @"PrismShade frame generation";
   thread.qualityOfService = NSQualityOfServiceUserInteractive;
   [thread start];
   write_line("FRAMEGEN presenting at %.1f ms", output_period() * 1000.0);
}

// Waits a few frames for the presenter to leave. One that is stuck in the layer's wait for a
// drawable is left behind: it checks the generation when it wakes and exits without drawing.
static void stop_presenting(void) {
   if (!g_presenting.load()) {
      return;
   }

   g_presenting.store(false);
   g_generation.fetch_add(1);

   if (g_exit_signal != NULL) {
      dispatch_semaphore_wait(g_exit_signal, dispatch_time(DISPATCH_TIME_NOW,
                                                           (int64_t)(kLeaveWaitSeconds * NSEC_PER_SEC)));
   }

   hide_stage_layer();
   reset_ring();
   write_line("FRAMEGEN stopped presenting");
}

// The stage has shown nothing for longer than a game that kept presenting could excuse, or the
// display has not shown a run of its pictures, as when its window is covered. The game's own present
// is dropped while the stage presents, so a stage that has stopped leaves a frozen picture, and the
// way out is to give the display back to the game's own frames and try again after a pause that
// doubles each time it happens soon after the last.
static bool stage_has_given_up(double now) {
   double quiet_since = fmax(g_last_output_time.load(), fmax(g_presenting_since, g_resume_time));
   bool is_silent = now - quiet_since > kStalledSeconds;
   bool is_unseen = g_unshown_streak.load() >= kUnshownPicturesToGiveUp;

   if (!is_silent && !is_unseen) {
      return false;
   }

   g_back_off_until = now + g_back_off_seconds;
   g_last_give_up_time = now;
   write_line("FRAMEGEN gave up, %s, trying again in %.0f s",
              is_unseen ? "the display is not showing its pictures" : "no picture was made",
              g_back_off_seconds);
   g_back_off_seconds = fmin(g_back_off_seconds * 2.0, kLongestBackOffSeconds);

   return true;
}

double ps_framegen_shown_per_second(void) {
   os_unfair_lock_lock(&g_shown_lock);

   if (!g_presenting.load()) {
      g_shown_window_start = 0.0;
      g_shown_rate = 0.0;
   } else if (g_shown_window_start > 0.0) {
      double now = uptime_seconds();

      if (now - g_shown_window_start >= kShownRateWindowSeconds) {
         g_shown_rate = (double)(g_outputs.load() - g_shown_window_outputs) / (now - g_shown_window_start);
         g_shown_window_start = now;
         g_shown_window_outputs = g_outputs.load();
      }
   }

   double result = g_shown_rate;

   os_unfair_lock_unlock(&g_shown_lock);

   return result;
}

PSFrameGenPlan ps_framegen_begin(void *real_texture_ref, void *layer_ref, void *queue_ref) {
   PSFrameGenPlan plan = {0, 0, 0};
   bool has_arguments = real_texture_ref != NULL && layer_ref != NULL && queue_ref != NULL;

   if (!ps_framegen_enabled() || !has_arguments) {
      // PrismShade: the switch can go off while the stage is showing; its layer goes with it.
      if (!ps_framegen_enabled() && g_running) {
         g_running = false;
         stop_presenting();
      }

      return plan;
   }

   id<MTLTexture> real = (__bridge id<MTLTexture>)real_texture_ref;
   CAMetalLayer *layer = (__bridge CAMetalLayer *)layer_ref;
   id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ref;
   bool shaders_ready = pipelines_are_ready(real.device);
   double now = uptime_seconds();
   double interval = g_last_present_time > 0.0 ? now - g_last_present_time : 0.0;

   g_last_present_time = now;
   note_interval(interval);

   double mean = mean_interval();
   double period = refresh_period();
   bool was_running = g_running;
   bool is_backing_off = now < g_back_off_until;

   if (interval >= kStalledSeconds) {
      g_resume_time = now;
   }

   g_mean.store(mean);
   bool is_wanted = !is_backing_off && ps_framegen_should_run(g_running ? 1 : 0, mean, period) != 0;

   if (is_backing_off || is_wanted == g_running) {
      g_change_wanted_since = 0.0;
   } else if (g_change_wanted_since == 0.0) {
      g_change_wanted_since = now;
   }

   bool is_allowed = is_backing_off
                     || (g_change_wanted_since > 0.0
                         && ps_framegen_may_change(g_running ? 1 : 0, now - g_change_wanted_since,
                                                   now - g_running_since) != 0);

   if (is_allowed && is_wanted != g_running) {
      g_running = is_wanted;
      g_change_wanted_since = 0.0;
      g_running_since = now;
   }

   if (g_running != was_running) {
      write_line("FRAMEGEN %s gap=%.1f ms refresh=%.1f ms", g_running ? "on" : "off", mean * 1000.0,
                 period * 1000.0);
   }

   if (!g_running) {
      stop_presenting();

      return plan;
   }

   if (g_game_layer != layer) {
      stop_presenting();
      g_game_layer = layer;
   }

   if (g_presenting.load() && stage_has_given_up(now)) {
      g_running = false;
      stop_presenting();

      return plan;
   }

   bool ready = shaders_ready && ensure_resources(real);

   if (!ready) {
      return plan;
   }

   int slot = reserve_slot(now);

   if (slot < 0) {
      g_skipped_pool.fetch_add(1);
      plan.drop = g_presenting.load() ? 1 : 0;

      return plan;
   }

   plan.capture = 1;
   plan.slot = slot;
   g_captured.fetch_add(1);

   if (!g_presenting.load() && two_frames_can_be_played()) {
      start_presenting(layer, queue);
   }

   plan.drop = g_presenting.load() ? 1 : 0;

   return plan;
}

static void dispatch_grid(id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> state,
                          NSUInteger width, NSUInteger height) {
   [encoder setComputePipelineState:state];
   [encoder dispatchThreads:MTLSizeMake(width, height, 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

static void dispatch_match(id<MTLComputeCommandEncoder> encoder, id<MTLTexture> current,
                           id<MTLTexture> previous, id<MTLTexture> parent, id<MTLTexture> flow,
                           float scale, int radius, bool has_parent) {
   MatchParameters parameters;

   parameters.blocks[0] = (uint32_t)flow.width;
   parameters.blocks[1] = (uint32_t)flow.height;
   parameters.parent_blocks[0] = (uint32_t)parent.width;
   parameters.parent_blocks[1] = (uint32_t)parent.height;
   parameters.scale = scale;
   parameters.radius = radius;
   parameters.has_parent = has_parent ? 1 : 0;
   parameters.padding = 0;

   [encoder setTexture:current atIndex:0];
   [encoder setTexture:previous atIndex:1];
   [encoder setTexture:parent atIndex:2];
   [encoder setTexture:flow atIndex:3];
   [encoder setBytes:&parameters length:sizeof(parameters) atIndex:0];
   [encoder setComputePipelineState:g_match];
   [encoder dispatchThreadgroups:MTLSizeMake(flow.width, flow.height, 1)
           threadsPerThreadgroup:MTLSizeMake(kMatchLanes, 1, 1)];
}

void ps_framegen_encode_frame(void *command_buffer_ref, void *real_texture_ref, int slot) {
   id<MTLCommandBuffer> command_buffer = (__bridge id<MTLCommandBuffer>)command_buffer_ref;
   id<MTLTexture> real = (__bridge id<MTLTexture>)real_texture_ref;

   os_unfair_lock_lock(&g_ring_lock);

   unsigned long long sequence = g_entries[slot].sequence;
   unsigned long long previous_sequence = g_entries[slot].previous_sequence;
   double captured_at = g_entries[slot].time;
   int previous = g_entries[slot].previous;
   bool has_flow = g_entries[slot].has_flow;

   g_entries[slot].has_camera = g_scene_has_camera;
   memcpy(g_entries[slot].camera, g_scene_camera, sizeof(g_scene_camera));

   // The camera's motion needs this frame's depth, which only a frame whose chain ran has, and a
   // camera for both frames of the pair.
   bool has_scene = g_scene_has_camera && g_scene_depth_is_fresh
                    && g_scene_depth.pixelFormat == MTLPixelFormatR32Float;
   bool uses_camera = has_flow && has_scene && previous >= 0 && g_entries[previous].has_camera;
   CameraParameters camera = {};

   if (uses_camera) {
      memcpy(camera.now, g_scene_camera, sizeof(camera.now));
      memcpy(camera.before, g_entries[previous].camera, sizeof(camera.before));
      camera.frame[0] = (float)real.width;
      camera.frame[1] = (float)real.height;
   }

   os_unfair_lock_unlock(&g_ring_lock);

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   blit.label = @"PrismShade frame generation capture";
   [blit copyFromTexture:real toTexture:g_history[slot]];

   if (burst_wants_frame(captured_at, real)) {
      burst_keep_frame(blit, command_buffer, real, captured_at);
   }

   [blit endEncoding];

   id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];

   encoder.label = @"PrismShade frame generation analysis";

   [encoder setTexture:g_history[slot] atIndex:0];
   [encoder setTexture:g_luma[slot][0] atIndex:1];
   dispatch_grid(encoder, g_luma_from_color, g_luma[slot][0].width, g_luma[slot][0].height);

   for (int level = 1; level < kLumaLevels; level++) {
      [encoder setTexture:g_luma[slot][level - 1] atIndex:0];
      [encoder setTexture:g_luma[slot][level] atIndex:1];
      dispatch_grid(encoder, g_luma_from_luma, g_luma[slot][level].width,
                    g_luma[slot][level].height);
   }

   if (has_flow) {
      for (int step = 0; step < kLumaLevels; step++) {
         MatchLevel level = kMatchLevels[step];
         bool has_parent = step > 0;
         // The coarsest level has no parent and never reads it, but a texture is still bound.
         int parent_level = has_parent ? kMatchLevels[step - 1].luma_level : level.luma_level - 1;

         dispatch_match(encoder, g_luma[slot][level.luma_level], g_luma[previous][level.luma_level],
                        g_block_flow[parent_level], g_block_flow[level.luma_level], level.scale,
                        level.radius, has_parent);
      }

      if (uses_camera) {
         [encoder setTexture:g_scene_depth atIndex:0];
         [encoder setTexture:g_camera_flow atIndex:1];
         [encoder setBytes:&camera length:sizeof(camera) atIndex:0];
         dispatch_grid(encoder, g_camera_flow_pipeline, g_camera_flow.width, g_camera_flow.height);
         g_camera_frames.fetch_add(1);
      }

      int camera_flag = uses_camera ? 1 : 0;

      [encoder setTexture:g_luma[slot][0] atIndex:0];
      [encoder setTexture:g_luma[previous][0] atIndex:1];
      [encoder setTexture:g_block_flow[0] atIndex:2];
      [encoder setTexture:g_vectors[slot] atIndex:3];
      [encoder setTexture:g_camera_flow atIndex:4];
      [encoder setBytes:&camera_flag length:sizeof(camera_flag) atIndex:0];
      dispatch_grid(encoder, g_refine, g_vectors[slot].width, g_vectors[slot].height);
   }

   [encoder endEncoding];
   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      publish(slot, sequence);

      TimelineFrame frame = {sequence, previous_sequence, captured_at, uptime_seconds(),
                             finished.GPUEndTime, uses_camera};

      timeline_note_frame(frame);
      note_gpu_time(finished, &g_work_milliseconds_total, &g_work_samples);
   }];
}
