#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include <sys/stat.h>

#include "PSFXRender.h"
#include "PSFXRuntime.h"
#include "PSFXSafety.h"
#include "PSFXUniforms.h"

// Drives the ReShade FX runtime the way the injected renderer does, on
// synthetic frames, and checks the behaviour a game session depends on:
// preset effects become ready and change the image, a repeated scene is not
// processed twice, resizes, reloads, preset switches and technique toggles
// from another thread keep rendering, a broken effect fails alone, and the
// render call stays cheap while the whole library compiles in the background.
//
//   prismshade_fx_runtime_check --effects <dir> [--effects <dir> ...]
//                               [--technique Name@File.fx ...] [--timeout seconds]
//                               [--gpu-fault] [--max-frame-ms 250]
//
// Outside the fault scenario, the first GPU error or the first frame slower
// than --max-frame-ms (250 by default, 0 turns it off) ends the run at once.
//
// --gpu-fault adds a scenario that hangs the GPU on purpose. macOS recovers
// from one hang, but repeated hangs have taken a whole Mac down, so run it
// alone, once, with nothing else using the GPU.
//
// Every search path is recursive. The run uses a scratch HOME so the devs'
// own ReShade.ini and presets are never touched.

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

struct Options {
   std::vector<fs::path> effects;
   std::vector<std::string> techniques;
   double timeout_seconds = 240.0;
   bool gpu_fault = false;
   double max_frame_ms = 250.0;
};

// The runtime's log; this check runs as the game would, so it writes there.
const fs::path kEffectsLog = "/tmp/prismshade_fx.txt";

int g_failures = 0;

// Hard cap: outside the fault scenario, the first GPU error or the first frame
// slower than this ends the run at once, before a runaway effect can stall the
// display. Zero turns the cap off, as the fault scenario needs.
double g_max_frame_ms = 250.0;
double g_worst_frame_ms = 0.0;
std::vector<double> g_render_call_ms;

void check(bool condition, const std::string &what) {
   printf("%s %s\n", condition ? "PASS" : "FAIL", what.c_str());
   fflush(stdout);
   g_failures += condition ? 0 : 1;
}

struct Frame {
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   id<MTLTexture> scene = nil;
   id<MTLTexture> depth = nil;
   PSFXClipPlanes clip = {0.1f, 3000.0f};
   uint64_t epoch = 1;
   double max_render_ms = 0.0;
   unsigned gpu_errors = 0;
};

void make_targets(Frame &frame, NSUInteger width, NSUInteger height) {
   MTLTextureDescriptor *color = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGB10A2Unorm
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
   color.storageMode = MTLStorageModeShared;
   color.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   frame.scene = [frame.device newTextureWithDescriptor:color];

   MTLTextureDescriptor *depth = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
   depth.storageMode = MTLStorageModePrivate;
   depth.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   frame.depth = [frame.device newTextureWithDescriptor:depth];
}

// A gradient scene over reversed-Z depth that falls off toward the top, so
// depth-aware effects have geometry to react to.
void fill_frame(Frame &frame) {
   NSUInteger width = frame.scene.width;
   NSUInteger height = frame.scene.height;
   std::vector<uint32_t> pixels(width * height);

   for (NSUInteger y = 0; y < height; y++) {
      for (NSUInteger x = 0; x < width; x++) {
         uint32_t red = static_cast<uint32_t>(1023 * x / std::max<NSUInteger>(width - 1, 1));
         uint32_t green = static_cast<uint32_t>(1023 * y / std::max<NSUInteger>(height - 1, 1));
         uint32_t blue = ((x / 64 + y / 64) & 1) != 0 ? 800u : 200u;
         pixels[y * width + x] = red | (green << 10) | (blue << 20) | (3u << 30);
      }
   }

   [frame.scene replaceRegion:MTLRegionMake2D(0, 0, width, height)
                  mipmapLevel:0
                    withBytes:pixels.data()
                  bytesPerRow:width * 4];

   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
   pass.depthAttachment.texture = frame.depth;
   pass.depthAttachment.loadAction = MTLLoadActionClear;
   pass.depthAttachment.clearDepth = 0.05;
   pass.depthAttachment.storeAction = MTLStoreActionStore;
   [[command_buffer renderCommandEncoderWithDescriptor:pass] endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];
}

// The scene's center pixel as 10-bit red, green and blue.
void center_pixel(const Frame &frame, uint32_t rgb[3]) {
   uint32_t pixel = 0;
   MTLRegion center = MTLRegionMake2D(frame.scene.width / 2, frame.scene.height / 2, 1, 1);

   [frame.scene getBytes:&pixel bytesPerRow:4 fromRegion:center mipmapLevel:0];
   rgb[0] = pixel & 1023u;
   rgb[1] = (pixel >> 10) & 1023u;
   rgb[2] = (pixel >> 20) & 1023u;
}

uint64_t scene_checksum(const Frame &frame) {
   NSUInteger width = frame.scene.width;
   NSUInteger height = frame.scene.height;
   std::vector<uint32_t> pixels(width * height);
   uint64_t hash = 1469598103934665603ull;

   [frame.scene getBytes:pixels.data() bytesPerRow:width * 4 fromRegion:MTLRegionMake2D(0, 0, width, height)
             mipmapLevel:0];

   for (uint32_t pixel : pixels) {
      hash = (hash ^ pixel) * 1099511628211ull;
   }

   return hash;
}

// One game frame: the scene is rendered (a new epoch), then graded.
bool render_frame(Frame &frame, bool new_scene = true) {
   if (new_scene) {
      frame.epoch++;
   }

   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   Clock::time_point start = Clock::now();
   bool encoded = ps_fx_render(command_buffer, PSFXStage::before_ui, frame.scene, frame.depth, frame.clip, frame.epoch);
   double elapsed = std::chrono::duration<double, std::milli>(Clock::now() - start).count();

   frame.max_render_ms = std::max(frame.max_render_ms, elapsed);
   g_render_call_ms.push_back(elapsed);
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   double gpu_ms = (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1000.0;
   bool failed = command_buffer.status == MTLCommandBufferStatusError;

   g_worst_frame_ms = std::max(g_worst_frame_ms, gpu_ms);

   if (failed) {
      frame.gpu_errors++;
      printf("GPU error: %s\n", command_buffer.error.localizedDescription.UTF8String);
   }

   if (g_max_frame_ms > 0.0 && (failed || gpu_ms > g_max_frame_ms)) {
      printf("HARD CAP: stopping, %s (frame %.1f ms on the GPU, cap %.0f ms)\n",
             failed ? "the GPU reported an error" : "a frame was too slow", gpu_ms, g_max_frame_ms);
      fflush(stdout);
      exit(3);
   }

   return encoded;
}

// A game frame whose effects run after the UI: the composite's command buffer
// snapshots depth, and the present runs the effects on that snapshot.
bool render_frame_after_ui(Frame &frame) {
   frame.epoch++;

   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   id<MTLTexture> snapshot = frame.depth != nil ? ps_fx_snapshot_depth(command_buffer, frame.depth) : nil;
   bool encoded = ps_fx_render(command_buffer, PSFXStage::after_ui, frame.scene, snapshot, frame.clip, frame.epoch);

   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   if (command_buffer.status == MTLCommandBufferStatusError) {
      frame.gpu_errors++;
      printf("GPU error: %s\n", command_buffer.error.localizedDescription.UTF8String);
   }

   return encoded;
}

// Distances in studs the depth distance effects expect, left to right in four
// bands below a tenth of sky.
constexpr float kBandStuds[4] = {1.0f, 12.0f, 150.0f, 400.0f};

// Roblox's reversed-Z value for a distance, under the clip planes the encode
// reads it with.
float roblox_depth_for(float studs, PSFXClipPlanes clip) {
   return (clip.near_plane * clip.far_plane / studs - clip.near_plane) / (clip.far_plane - clip.near_plane);
}

// A depth texture holding kBandStuds in four bands, with sky in the top tenth,
// as Roblox writes depth.
id<MTLTexture> make_distance_depth(const Frame &frame) {
   NSUInteger width = frame.scene.width;
   NSUInteger height = frame.scene.height;
   std::vector<float> values(width * height);

   for (NSUInteger y = 0; y < height; y++) {
      for (NSUInteger x = 0; x < width; x++) {
         bool sky = y < height / 10;
         NSUInteger band = std::min<NSUInteger>(x * 4 / width, 3);
         values[y * width + x] = sky ? 0.0f : roblox_depth_for(kBandStuds[band], frame.clip);
      }
   }

   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                         width:width
                                                                                        height:height
                                                                                     mipmapped:NO];
   descriptor.storageMode = MTLStorageModePrivate;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   id<MTLTexture> depth = [frame.device newTextureWithDescriptor:descriptor];
   id<MTLBuffer> buffer = [frame.device newBufferWithBytes:values.data()
                                                    length:values.size() * sizeof(float)
                                                   options:MTLResourceStorageModeShared];
   id<MTLCommandBuffer> command_buffer = [frame.queue commandBuffer];
   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];

   [blit copyFromBuffer:buffer
            sourceOffset:0
       sourceBytesPerRow:width * sizeof(float)
     sourceBytesPerImage:values.size() * sizeof(float)
              sourceSize:MTLSizeMake(width, height, 1)
               toTexture:depth
        destinationSlice:0
        destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
   [blit endEncoding];
   [command_buffer commit];
   [command_buffer waitUntilCompleted];

   return depth;
}

// The channels of the RGB10A2 scene the depth distance effects write.
constexpr unsigned kRedShift = 0;
constexpr unsigned kBlueShift = 20;

// The distance an effect read over the band's distance, from the red channel
// the depth distance effects write: 0.5 when exact, 0.1 more or less per 2%.
// The depth-of-field copy moves the previous effect's red into blue.
double distance_ratio_at(const Frame &frame, NSUInteger x, NSUInteger y, bool &ran, unsigned shift = kRedShift) {
   uint32_t pixel = 0;

   [frame.scene getBytes:&pixel bytesPerRow:4 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
   ran = ((pixel >> 10) & 1023u) > 1000u;

   return 1.0 + (((pixel >> shift) & 1023u) / 1023.0 - 0.5) / 5.0;
}

// Checks what an effect read in the sky and in each band up to `bands`
// against what it expected there, within half a percent.
void check_bands(const Frame &frame, const std::string &what, size_t bands, unsigned shift = kRedShift) {
   NSUInteger width = frame.scene.width;
   NSUInteger height = frame.scene.height;
   bool ran = false;
   double sky = distance_ratio_at(frame, width / 2, height / 20, ran, shift);

   check(ran && std::abs(sky - 1.0) <= 0.005, what + ": the sky reads as expected (" + std::to_string(sky) + ")");

   for (size_t band = 0; band < bands; band++) {
      NSUInteger x = (2 * band + 1) * width / 8;
      double ratio = distance_ratio_at(frame, x, height / 2, ran, shift);

      check(ran && std::abs(ratio - 1.0) <= 0.005,
            what + ": the " + std::to_string(static_cast<int>(kBandStuds[band])) + "-stud band reads "
               + std::to_string(ratio) + " of what was expected");
   }
}

std::vector<std::string> g_expected;

// Every technique the check enabled exists, is enabled and is ready. A
// technique only exists once its effect compiled, so a list that merely has
// no pending entries is not enough.
bool all_enabled_ready() {
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();

   for (const std::string &expected : g_expected) {
      auto found = std::find_if(techniques.begin(), techniques.end(), [&expected](const PSFXTechniqueView &view) {
         return view.name + "@" + view.effect_name == expected;
      });

      if (found == techniques.end() || !found->enabled || found->status != PSFXEffectStatus::ready) {
         return false;
      }
   }

   return !g_expected.empty();
}

// Renders until every expected technique is ready at the frame's size and a
// frame carried effects, as frames keep arriving in a game while effects
// compile. Ready code alone is not enough: a new frame size is adopted only
// once it has held for a moment, and new effects wait for the startup guard
// file before their first frame.
bool render_until_ready(Frame &frame, double timeout_seconds) {
   Clock::time_point start = Clock::now();

   while (std::chrono::duration<double>(Clock::now() - start).count() < timeout_seconds) {
      bool encoded = render_frame(frame);
      PSFXRuntimeSummary summary = ps_fx_summary();
      bool at_frame_size = summary.frame_width == frame.scene.width && summary.frame_height == frame.scene.height;

      if (encoded && at_frame_size && all_enabled_ready()) {
         printf("  ready after %.2f s\n", std::chrono::duration<double>(Clock::now() - start).count());

         return true;
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(16));
   }

   return false;
}

void print_status() {
   PSFXRuntimeSummary summary = ps_fx_summary();

   printf("  effects=%zu techniques=%zu enabled=%zu compiling=%zu failed=%zu frames=%llu skipped=%llu bypass='%s'\n",
          summary.effect_count, summary.technique_count, summary.enabled_count, summary.compiling_count,
          summary.failed_count, static_cast<unsigned long long>(summary.frames_rendered),
          static_cast<unsigned long long>(summary.frames_skipped_repeat), summary.bypass_reason.c_str());

   for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
      if (technique.enabled) {
         printf("  %s@%s status=%d\n", technique.name.c_str(), technique.effect_name.c_str(),
                static_cast<int>(technique.status));
      }
   }
}

void write_text(const fs::path &path, const std::string &text) {
   std::ofstream stream(path, std::ios::binary | std::ios::trunc);
   stream << text;
}

std::string search_path_list(const std::vector<fs::path> &paths) {
   std::string list;

   for (const fs::path &path : paths) {
      list += (list.empty() ? "" : ",") + path.u8string() + "/**";
   }

   return list;
}

bool parse(int argc, char **argv, Options &options) {
   for (int index = 1; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (argument == "--effects" && has_value) {
         options.effects.push_back(argv[++index]);
      } else if (argument == "--technique" && has_value) {
         options.techniques.push_back(argv[++index]);
      } else if (argument == "--gpu-fault") {
         options.gpu_fault = true;
      } else if (argument == "--max-frame-ms" && has_value) {
         options.max_frame_ms = atof(argv[++index]);
      } else if (argument == "--timeout" && has_value) {
         options.timeout_seconds = atof(argv[++index]);
      } else {
         fprintf(stderr, "unknown argument %s\n", argument.c_str());

         return false;
      }
   }

   return !options.effects.empty() && !options.techniques.empty();
}

}  // namespace

int main(int argc, char **argv) {
   @autoreleasepool {
      Options options;

      if (!parse(argc, argv, options)) {
         fprintf(stderr, "usage: prismshade_fx_runtime_check --effects <dir> --technique Name@File.fx ...\n");

         return 2;
      }

      fs::path home = fs::temp_directory_path() / ("ps_fx_runtime_" + std::to_string(getpid()));
      fs::path support = home / "Library" / "Application Support" / "PrismShade" / "reshade";
      fs::path broken_directory = home / "broken";
      std::error_code error;

      fs::create_directories(support, error);
      fs::create_directories(broken_directory, error);
      setenv("HOME", home.c_str(), 1);

      // A broken effect and a duplicate name sit in the search path on purpose.
      write_text(broken_directory / "Broken_Syntax.fx", "technique Broken { pass { VertexShader = Nope; } }\n");
      write_text(broken_directory / "Unterminated.fx", "#include \"Missing_Header.fxh\"\nfloat4 f( {\n");

      // Paints the scene green when the effects get depth, red when not.
      write_text(broken_directory / "Depth_Ready.fx",
                 "uniform bool HasDepth < source = \"bufready_depth\"; >;\n"
                 "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
                 "                  out float2 texcoord : TEXCOORD)\n"
                 "{\n"
                 "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
                 "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
                 "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
                 "}\n"
                 "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
                 "{\n"
                 "   return HasDepth ? float4(0.0, 1.0, 0.0, 1.0) : float4(1.0, 0.0, 0.0, 1.0);\n"
                 "}\n"
                 "technique DepthReady { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");

      // Paints the frame grey by Level. Pad is declared only above 1500 pixels wide, so the
      // uniform layout depends on the frame size: Level sits at byte 0 below it and at byte
      // 4 above it, with Pad at 0 holding 0.9, which Level must never be read as.
      write_text(broken_directory / "Layout_Size.fx",
                 "#if BUFFER_WIDTH > 1500\n"
                 "uniform float Pad < ui_label = \"Pad\"; > = 0.9;\n"
                 "#define PAD_TERM (Pad * 0.0)\n"
                 "#else\n"
                 "#define PAD_TERM 0.0\n"
                 "#endif\n"
                 "uniform float Level < ui_label = \"Level\"; > = 0.5;\n"
                 "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
                 "                  out float2 texcoord : TEXCOORD)\n"
                 "{\n"
                 "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
                 "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
                 "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
                 "}\n"
                 "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
                 "{\n"
                 "   return float4(Level + PAD_TERM, Level, Level, 1.0);\n"
                 "}\n"
                 "technique LayoutBySize { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");

      // Reads depth with ReShade.fxh's linearization and writes how far the
      // distance it gets is from the band's (see distance_ratio_at). The three
      // copies differ only in the definitions the preset gives them.
      std::string depth_distance_source =
         "#ifndef RESHADE_DEPTH_INPUT_IS_REVERSED\n"
         "   #define RESHADE_DEPTH_INPUT_IS_REVERSED 1\n"
         "#endif\n"
         "#ifndef RESHADE_DEPTH_INPUT_IS_LOGARITHMIC\n"
         "   #define RESHADE_DEPTH_INPUT_IS_LOGARITHMIC 0\n"
         "#endif\n"
         "#ifndef RESHADE_DEPTH_MULTIPLIER\n"
         "   #define RESHADE_DEPTH_MULTIPLIER 1\n"
         "#endif\n"
         "#ifndef RESHADE_DEPTH_LINEARIZATION_FAR_PLANE\n"
         "   #define RESHADE_DEPTH_LINEARIZATION_FAR_PLANE 1000.0\n"
         "#endif\n"
         "texture DepthTex : DEPTH;\n"
         "sampler Depth { Texture = DepthTex; MagFilter = POINT; MinFilter = POINT; };\n"
         "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
         "                  out float2 texcoord : TEXCOORD)\n"
         "{\n"
         "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
         "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
         "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
         "}\n"
         "// ReShade.fxh's GetLinearizedDepth without its texcoord transforms.\n"
         "float LinearDepth(float2 texcoord)\n"
         "{\n"
         "   float depth = tex2Dlod(Depth, float4(texcoord, 0, 0)).x * RESHADE_DEPTH_MULTIPLIER;\n"
         "#if RESHADE_DEPTH_INPUT_IS_LOGARITHMIC\n"
         "   const float C = 0.01;\n"
         "   depth = (exp(depth * log(C + 1.0)) - 1.0) / C;\n"
         "#endif\n"
         "#if RESHADE_DEPTH_INPUT_IS_REVERSED\n"
         "   depth = 1 - depth;\n"
         "#endif\n"
         "   const float N = 1.0;\n"
         "   depth /= RESHADE_DEPTH_LINEARIZATION_FAR_PLANE - depth * (RESHADE_DEPTH_LINEARIZATION_FAR_PLANE - N);\n"
         "   return depth;\n"
         "}\n"
         "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
         "{\n"
         "   float band = texcoord.x * 4.0;\n"
         "   float expected = band < 1.0 ? 1.0 : (band < 2.0 ? 12.0 : (band < 3.0 ? 150.0 : 400.0));\n"
         "   expected = texcoord.y < 0.1 ? RESHADE_DEPTH_LINEARIZATION_FAR_PLANE : expected;\n"
         "   float studs = LinearDepth(texcoord) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;\n"
         "   return float4(saturate(0.5 + (studs / expected - 1.0) * 5.0), 1.0, 0.0, 1.0);\n"
         "}\n"
         "technique DepthDistance { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n";

      // Compares the depth it samples with Roblox's own value for each band, as
      // make_distance_depth wrote it, the sky being 0.
      write_text(broken_directory / "Depth_Raw.fx",
                 "texture DepthTex : DEPTH;\n"
                 "sampler Depth { Texture = DepthTex; MagFilter = POINT; MinFilter = POINT; };\n"
                 "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
                 "                  out float2 texcoord : TEXCOORD)\n"
                 "{\n"
                 "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
                 "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
                 "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
                 "}\n"
                 "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
                 "{\n"
                 "   float band = texcoord.x * 4.0;\n"
                 "   float studs = band < 1.0 ? 1.0 : (band < 2.0 ? 12.0 : (band < 3.0 ? 150.0 : 400.0));\n"
                 "   float expected = (0.1 * 3000.0 / studs - 0.1) / (3000.0 - 0.1);\n"
                 "   float raw = tex2Dlod(Depth, float4(texcoord, 0, 0)).x;\n"
                 "   float ratio = texcoord.y < 0.1 ? 1.0 + raw : raw / expected;\n"
                 "   return float4(saturate(0.5 + (ratio - 1.0) * 5.0), 1.0, 0.0, 1.0);\n"
                 "}\n"
                 "technique DepthRaw { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");
      // Paints the whole frame magenta. The OS_ copy is blocked (PSFXBlocklist.cpp); the
      // other shows the paint would be seen if the blocked one ran.
      std::string paint_source =
         "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
         "                  out float2 texcoord : TEXCOORD)\n"
         "{\n"
         "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
         "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
         "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
         "}\n"
         "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
         "{\n"
         "   return float4(1.0, 0.0, 1.0, 1.0);\n"
         "}\n";
      write_text(broken_directory / "OneShot_Blocked.fx",
                 paint_source + "technique OS_Paint { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");
      write_text(broken_directory / "OneShot_Allowed.fx",
                 paint_source + "technique Paint { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");
      // Turns itself on with its `enabled` annotation and leaves the frame as it was. The
      // guard file below names it.
      // Its Fade uniform keeps its name, type and place when PS_FX_QUARANTINE_CHECK is
      // defined, and changes its label and default.
      write_text(broken_directory / "Forced_Copy.fx",
                 "#if PS_FX_QUARANTINE_CHECK\n"
                 "uniform float Fade < ui_label = \"Fade after\"; > = 0.75;\n"
                 "#else\n"
                 "uniform float Fade < ui_label = \"Fade before\"; > = 0.25;\n"
                 "#endif\n"
                 "texture BackBufferTex : COLOR;\n"
                 "sampler BackBuffer { Texture = BackBufferTex; MagFilter = POINT; MinFilter = POINT; };\n"
                 "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
                 "                  out float2 texcoord : TEXCOORD)\n"
                 "{\n"
                 "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
                 "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
                 "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
                 "}\n"
                 "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
                 "{\n"
                 "   return tex2Dlod(BackBuffer, float4(texcoord, 0, 0)) + Fade * 0.0;\n"
                 "}\n"
                 "technique ForcedCopy < enabled = true; >\n"
                 "{ pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");
      // Paints the frame magenta while its bool is on, which the preset binds to P.
      write_text(broken_directory / "Uniform_Key.fx",
                 "uniform bool PaintOn < ui_label = \"Paint\"; > = false;\n"
                 "texture BackBufferTex : COLOR;\n"
                 "sampler BackBuffer { Texture = BackBufferTex; MagFilter = POINT; MinFilter = POINT; };\n"
                 "void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position,\n"
                 "                  out float2 texcoord : TEXCOORD)\n"
                 "{\n"
                 "   texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
                 "   texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
                 "   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
                 "}\n"
                 "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
                 "{\n"
                 "   return PaintOn ? float4(1.0, 0.0, 1.0, 1.0) : tex2Dlod(BackBuffer, float4(texcoord, 0, 0));\n"
                 "}\n"
                 "technique KeyPaint { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");
      write_text(broken_directory / "Depth_Distance.fx", depth_distance_source);
      write_text(broken_directory / "Depth_Distance_Far.fx", depth_distance_source);
      write_text(broken_directory / "Depth_Distance_Log.fx", depth_distance_source);

      // Named as a depth-of-field effect, which reads distance in every preset
      // (ADR 0011). It also keeps the previous effect's red in blue, so one
      // frame shows what both read; techniques no preset lists run in label
      // order, so DepthThroughLens runs after DepthRaw.
      std::string depth_of_field_source = depth_distance_source;
      std::string distance_output = "return float4(saturate(0.5 + (studs / expected - 1.0) * 5.0), 1.0, 0.0, 1.0);";
      size_t output_at = depth_of_field_source.find(distance_output);

      if (output_at != std::string::npos) {
         depth_of_field_source.replace(output_at, distance_output.size(),
                                       "float previous = tex2Dlod(BackBuffer, float4(texcoord, 0, 0)).r;\n"
                                       "   return float4(saturate(0.5 + (studs / expected - 1.0) * 5.0), 1.0, previous, 1.0);");
      }

      std::string distance_technique = "technique DepthDistance {";
      size_t technique_at = depth_of_field_source.find(distance_technique);

      if (technique_at != std::string::npos) {
         depth_of_field_source.replace(technique_at, distance_technique.size(), "technique DepthThroughLens {");
      }

      depth_of_field_source = "texture BackBufferTex : COLOR;\n"
                              "sampler BackBuffer { Texture = BackBufferTex; MagFilter = POINT; MinFilter = POINT; };\n"
         + depth_of_field_source;
      write_text(broken_directory / "LightDoF.fx", depth_of_field_source);

      // Has a field of view the measured camera can replace (ADR 0068). With the measured 70
      // degrees it must read distance, and with its own 30 it must read Roblox's depth as on
      // Windows, which that number was tuned on. Green says the angle was one of the two.
      std::string depth_camera_source = depth_distance_source.substr(0, depth_distance_source.find("float4 MainPS"));
      write_text(broken_directory / "Depth_Camera.fx",
                 "uniform float VERTICAL_FOV < ui_min = 1.0; ui_max = 179.0; > = 30.0;\n" + depth_camera_source
                    + "float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
                      "{\n"
                      "   float band = texcoord.x * 4.0;\n"
                      "   float studs = band < 1.0 ? 1.0 : (band < 2.0 ? 12.0 : (band < 3.0 ? 150.0 : 400.0));\n"
                      "   bool sky = texcoord.y < 0.1;\n"
                      "   float ratio = 0.0;\n"
                      "   if (VERTICAL_FOV > 60.0) {\n"
                      "      float expected = sky ? RESHADE_DEPTH_LINEARIZATION_FAR_PLANE : studs;\n"
                      "      ratio = LinearDepth(texcoord) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE / expected;\n"
                      "   } else {\n"
                      "      float raw = tex2Dlod(Depth, float4(texcoord, 0, 0)).x;\n"
                      "      float expected = (0.1 * 3000.0 / studs - 0.1) / (3000.0 - 0.1);\n"
                      "      ratio = sky ? 1.0 + raw : raw / expected;\n"
                      "   }\n"
                      "   bool known_angle = abs(VERTICAL_FOV - 70.0) < 0.01 || abs(VERTICAL_FOV - 30.0) < 0.01;\n"
                      "   return float4(saturate(0.5 + (ratio - 1.0) * 5.0), known_angle ? 1.0 : 0.0, 0.0, 1.0);\n"
                      "}\n"
                      "technique DepthCamera { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }\n");

      g_expected = options.techniques;
      g_max_frame_ms = options.max_frame_ms;
      std::vector<fs::path> search = options.effects;
      search.push_back(broken_directory);

      std::string techniques;

      for (const std::string &technique : options.techniques) {
         techniques += (techniques.empty() ? "" : ",") + technique;
      }

      techniques += ",Broken@Broken_Syntax.fx,OS_Paint@OneShot_Blocked.fx";

      write_text(support / "ReShade.ini",
                 "[GENERAL]\nEffectSearchPaths=" + search_path_list(search)
                    + "\nTextureSearchPaths=" + search_path_list(options.effects)
                    + "\nPresetPath=.\\Presets\\Main.ini"
                    + "\nPreprocessorDefinitions=RESHADE_DEPTH_INPUT_IS_REVERSED=1,"
                      "RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN=0,RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=1000.0\n");
      fs::create_directories(support / "Presets", error);

      // The depth distance copies read depth with the preset's own
      // definitions: a nearer far plane written as an expression, with a
      // multiplier, and a logarithmic curve.
      std::string preset_text = "Techniques=" + techniques + "\n\n"
         + "[Uniform_Key.fx]\n"
           "KeyPaintOn=80,0,0,0\n\n"
           "[Depth_Distance_Far.fx]\n"
           "PreprocessorDefinitions=RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=(250*2),RESHADE_DEPTH_MULTIPLIER=2\n\n"
           "[Depth_Distance_Log.fx]\n"
           "PreprocessorDefinitions=RESHADE_DEPTH_INPUT_IS_LOGARITHMIC=1\n";

      write_text(support / "Presets" / "Main.ini", preset_text);

      // The last technique's effect and Forced_Copy.fx are named in a guard
      // file, as a session that died while they were starting would leave
      // behind. They must start off.
      std::string quarantined_technique = g_expected.size() >= 2 ? g_expected.back() : std::string();
      std::string quarantined_file = quarantined_technique.substr(quarantined_technique.find('@') + 1);
      std::string guard_text = "Forced_Copy.fx\n";

      if (!quarantined_technique.empty()) {
         g_expected.pop_back();
         guard_text += quarantined_file + "\n";
      }

      write_text(support / "fx-startup-guard.txt", guard_text);

      Frame frame;
      frame.device = MTLCreateSystemDefaultDevice();
      frame.queue = [frame.device newCommandQueue];
      make_targets(frame, 1920, 1080);
      fill_frame(frame);

      Clock::time_point started = Clock::now();
      ps_fx_runtime_start();
      double start_ms = std::chrono::duration<double, std::milli>(Clock::now() - started).count();
      check(start_ms < 5000.0, "runtime start returns without waiting on compiles (" + std::to_string(start_ms) + " ms)");

      PSFXRuntimeSummary summary = ps_fx_summary();
      check(summary.effect_count > 0, "effects discovered: " + std::to_string(summary.effect_count));
      check(summary.preset_path.filename() == "Main.ini", "Windows-style PresetPath resolved: " + summary.preset_path.u8string());

      // Scenario: the preset's effects become ready and change the image.
      bool ready = render_until_ready(frame, options.timeout_seconds);
      print_status();
      check(ready, "enabled techniques reach ready or failed");

      fill_frame(frame);
      uint64_t before = scene_checksum(frame);
      bool encoded = render_frame(frame);
      uint64_t after = scene_checksum(frame);
      check(encoded, "a fresh scene is processed");
      check(before != after, "effects changed the scene");

      if (!quarantined_technique.empty()) {
         bool starts_off = false;
         size_t quarantined_id = SIZE_MAX;

         for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
            if (technique.name + "@" + technique.effect_name == quarantined_technique) {
               starts_off = !technique.enabled;
               quarantined_id = technique.index;
            }
         }

         summary = ps_fx_summary();
         printf("  notice: %s\n", summary.fault_notice.c_str());
         check(starts_off, "an effect named in a leftover guard file starts turned off");
         check(summary.fault_notice.find(quarantined_file) != std::string::npos, "the notice names it");

         ps_fx_set_technique_enabled(quarantined_id, true);
         g_expected.push_back(quarantined_technique);
         check(render_until_ready(frame, options.timeout_seconds), "turning it back on brings it back");
      }

      bool broken_failed = false;
      bool others_ready = true;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.enabled) {
            others_ready = others_ready && technique.status == PSFXEffectStatus::ready;
         }
      }

      for (const PSFXEffectView &effect : ps_fx_effects()) {
         if (effect.name == "Broken_Syntax.fx") {
            broken_failed = effect.status == PSFXEffectStatus::failed && !effect.errors.empty();
            printf("  %s: %s\n", effect.name.c_str(), effect.errors.substr(0, 200).c_str());
         }
      }

      check(broken_failed, "a broken effect the preset enables reports failure with errors");
      check(others_ready, "the other enabled effects stay ready next to a broken one");

      // Scenario: a technique named OS_ never runs, whether the preset or the menu turns
      // it on, and the preset keeps listing it. An unblocked copy, Paint, is the control.
      auto find_technique = [](const std::string &name) {
         PSFXTechniqueView found;
         found.index = SIZE_MAX;

         for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
            if (technique.name == name) {
               found = technique;
            }
         }

         return found;
      };
      auto center_is_magenta = [&frame]() {
         uint32_t rgb[3] = {};
         center_pixel(frame, rgb);

         return rgb[0] == 1023 && rgb[1] == 0 && rgb[2] == 1023;
      };
      fs::path preset_file = support / "Presets" / "Main.ini";
      fs::file_time_type preset_written = fs::last_write_time(preset_file, error);

      PSFXTechniqueView blocked = find_technique("OS_Paint");
      check(blocked.index != SIZE_MAX, "the OS_ test technique compiled");
      check(!blocked.enabled && !blocked.blocked.empty(),
            "an OS_ technique the preset turns on stays off: " + blocked.blocked);
      printf("  notice: %s\n", ps_fx_summary().blocked_notice.c_str());
      check(ps_fx_summary().blocked_notice.find("OS_Paint") != std::string::npos, "the notice names it");

      ps_fx_set_technique_enabled(blocked.index, true);
      check(!find_technique("OS_Paint").enabled, "turning it on from the menu leaves it off");

      PSFXTechniqueView control = find_technique("Paint");
      ps_fx_set_technique_enabled(control.index, true);
      g_expected.push_back("Paint@OneShot_Allowed.fx");
      check(render_until_ready(frame, options.timeout_seconds), "the unblocked copy builds");

      // A technique turned on sits out frames until the startup guard names it.
      auto paints_within = [&](int frames) {
         for (int attempt = 0; attempt < frames; attempt++) {
            fill_frame(frame);
            render_frame(frame);

            if (center_is_magenta()) {
               return true;
            }

            std::this_thread::sleep_for(std::chrono::milliseconds(20));
         }

         return false;
      };

      check(paints_within(60), "the unblocked copy paints the frame, so a blocked one would show");

      ps_fx_set_technique_enabled(control.index, false);
      g_expected.pop_back();
      check(!paints_within(60), "the blocked copy never paints the frame");

      bool saved = false;
      std::string saved_preset;

      for (int attempt = 0; attempt < 40 && !saved; attempt++) {
         std::this_thread::sleep_for(std::chrono::milliseconds(100));
         saved = fs::last_write_time(preset_file, error) != preset_written;
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(200));

      if (FILE *file = fopen(preset_file.c_str(), "r")) {
         char buffer[4096];
         size_t length = 0;

         while ((length = fread(buffer, 1, sizeof(buffer), file)) > 0) {
            saved_preset.append(buffer, length);
         }

         fclose(file);
      }

      check(saved, "turning the control on and off saved the preset");
      check(saved_preset.find("OS_Paint@OneShot_Blocked.fx") != std::string::npos,
            "the saved preset still lists the blocked technique");

      // Scenario: a bool uniform's toggle key, P in the preset, turns its value on and
      // off while its effect renders, only with the modifiers the key names, and the
      // preset keeps the value.
      auto press = [](uint32_t key, bool shift) {
         PSFXFrameInputs inputs;
         inputs.key_down[key] = true;
         inputs.key_pressed[key] = true;
         inputs.key_down[0x10] = shift;
         ps_fx_set_input(inputs);
      };
      auto read_preset = [&preset_file]() {
         std::string text;

         if (FILE *file = fopen(preset_file.c_str(), "r")) {
            char buffer[4096];
            size_t length = 0;

            while ((length = fread(buffer, 1, sizeof(buffer), file)) > 0) {
               text.append(buffer, length);
            }

            fclose(file);
         }

         return text;
      };

      PSFXTechniqueView key_paint = find_technique("KeyPaint");
      check(key_paint.index != SIZE_MAX, "the toggle key test technique compiled");
      ps_fx_set_technique_enabled(key_paint.index, true);
      g_expected.push_back("KeyPaint@Uniform_Key.fx");
      check(render_until_ready(frame, options.timeout_seconds), "the toggle key test effect builds");
      check(!paints_within(20), "the uniform starts off");

      press(0x50, true);
      check(!paints_within(20), "Shift+P leaves a uniform bound to P alone");

      press(0x50, false);
      check(paints_within(60), "P turns the uniform on");
      check(ps_fx_save_preset(), "the preset is saved");
      check(read_preset().find("PaintOn=1") != std::string::npos, "the preset keeps the value P set");

      press(0x50, false);
      check(!paints_within(20), "P again turns it off");

      ps_fx_set_technique_enabled(key_paint.index, false);
      ps_fx_set_input(PSFXFrameInputs());
      g_expected.pop_back();

      // Scenario: a technique that turns itself on, in an effect the guard file
      // named, stays off when the effect recompiles; turning it on from the
      // menu brings it back.
      auto effect_status = [](const std::string &name) {
         for (const PSFXEffectView &effect : ps_fx_effects()) {
            if (effect.name == name) {
               return effect.status;
            }
         }

         return PSFXEffectStatus::discovered;
      };
      auto render_while_status = [&](const std::string &name, PSFXEffectStatus status) {
         Clock::time_point waited = Clock::now();

         while (std::chrono::duration<double>(Clock::now() - waited).count() < options.timeout_seconds) {
            render_frame(frame);

            if (effect_status(name) != status) {
               return true;
            }

            std::this_thread::sleep_for(std::chrono::milliseconds(16));
         }

         return false;
      };

      render_while_status("Forced_Copy.fx", PSFXEffectStatus::discovered);
      render_while_status("Forced_Copy.fx", PSFXEffectStatus::compiling);
      check(effect_status("Forced_Copy.fx") == PSFXEffectStatus::compiled, "the forced effect in the guard file compiled");
      check(!find_technique("ForcedCopy").enabled, "its forced technique starts off");

      // Fade's label and default, and its value, set as an edit before the recompile.
      auto read_fade = [](std::string &label, float &value, float &default_value) {
         for (const PSFXEffectView &effect : ps_fx_effects()) {
            if (effect.name != "Forced_Copy.fx") {
               continue;
            }

            ps_fx_edit_uniforms(effect.index, [&](PSFXUniformStore &store) {
               for (size_t variable = 0; variable < store.variables().size(); variable++) {
                  const reshadefx::uniform &info = store.variables()[variable].info;

                  if (info.name == "Fade") {
                     label = std::string(ps_fx_annotation_string(info.annotations, "ui_label"));
                     store.get_floats(variable, &value, 1);
                     default_value = info.initializer_value.as_float[0];
                  }
               }

               return false;
            });
         }
      };
      std::string fade_label;
      float fade_value = 0.0f;
      float fade_default = 0.0f;

      for (const PSFXEffectView &effect : ps_fx_effects()) {
         if (effect.name == "Forced_Copy.fx") {
            ps_fx_edit_uniforms(effect.index, [](PSFXUniformStore &store) {
               for (size_t variable = 0; variable < store.variables().size(); variable++) {
                  if (store.variables()[variable].info.name == "Fade") {
                     float edited = 0.5f;
                     store.set_floats(variable, &edited, 1);
                  }
               }

               return true;
            });
         }
      }

      read_fade(fade_label, fade_value, fade_default);
      check(fade_label == "Fade before" && fade_value == 0.5f, "Fade starts with its first label and the edit");

      ps_fx_set_preset_definitions({{"PS_FX_QUARANTINE_CHECK", "1"}});
      check(effect_status("Forced_Copy.fx") == PSFXEffectStatus::compiling, "a definition change recompiles it");
      check(render_while_status("Forced_Copy.fx", PSFXEffectStatus::compiling), "the recompile finishes");
      check(!find_technique("ForcedCopy").enabled, "its forced technique stays off after the recompile");

      read_fade(fade_label, fade_value, fade_default);
      check(fade_label == "Fade after" && fade_default == 0.75f,
            "a recompile with the same uniform layout takes the new label and default: " + fade_label);
      check(fade_value == 0.5f, "and keeps the edited value");

      ps_fx_set_technique_enabled(find_technique("ForcedCopy").index, true);
      g_expected.push_back("ForcedCopy@Forced_Copy.fx");
      check(render_until_ready(frame, options.timeout_seconds), "turning it on from the menu brings it back");
      g_expected.pop_back();

      // Scenario: the same scene reached again is not processed a second time.
      uint64_t skipped_before = ps_fx_summary().frames_skipped_repeat;
      fill_frame(frame);
      uint64_t once = 0;
      render_frame(frame);
      once = scene_checksum(frame);
      bool repeated = render_frame(frame, false);
      check(!repeated, "a repeated scene is not processed again");
      check(scene_checksum(frame) == once, "a repeated scene is left as it was");
      check(ps_fx_summary().frames_skipped_repeat == skipped_before + 1, "the repeat is counted");

      // Scenario: techniques are timed only while something asks, as the
      // Statistics page does every frame it draws.
      bool can_sample = [frame.device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary];
      auto timed_techniques = [can_sample]() {
         size_t timed = 0;

         for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
            bool has_times = technique.cpu_ms > 0.0 && (technique.gpu_ms > 0.0 || !can_sample);

            if (technique.enabled && has_times) {
               printf("  %s@%s %.3f ms CPU %.3f ms GPU\n", technique.name.c_str(), technique.effect_name.c_str(),
                      technique.cpu_ms, technique.gpu_ms);
               check(technique.gpu_ms <= g_worst_frame_ms, "its GPU time fits within a whole frame's");
               timed++;
            }
         }

         return timed;
      };
      size_t ready_count = 0;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         ready_count += technique.enabled && technique.status == PSFXEffectStatus::ready ? 1 : 0;
      }

      check(timed_techniques() == 0, "techniques have no times while nothing asks");

      for (int index = 0; index < 10; index++) {
         ps_fx_request_technique_times();
         render_frame(frame);
      }

      check(timed_techniques() == ready_count, "every rendered technique has its times while asked");

      if (!can_sample) {
         printf("  this GPU cannot sample timestamps between passes; only CPU times are checked\n");
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(1100));
      render_frame(frame);
      check(timed_techniques() == 0, "times stop a second after the last request");

      // Scenario: the textures of the effects on screen are listed with their
      // memory, as the Statistics page shows them.
      for (const PSFXTextureView &texture : ps_fx_textures()) {
         printf("  texture %s %s, %u mipmap(s), %s, %llu bytes, %zu effect(s)\n", texture.name.c_str(),
                texture.size.c_str(), texture.mipmaps, texture.format.c_str(),
                static_cast<unsigned long long>(texture.bytes), texture.effect_count);
         check(texture.bytes > 0 && texture.effect_count > 0 && !texture.size.empty(),
               "a listed texture has a size, memory and an effect using it");
      }

      // Scenario: effects run at the chosen stage only.
      ps_fx_set_after_ui(true);
      fill_frame(frame);
      uint64_t untouched = scene_checksum(frame);
      bool graded_before_ui = render_frame(frame);
      check(!graded_before_ui, "the grade stage encodes nothing while effects apply after the UI");
      check(scene_checksum(frame) == untouched, "the scene is left as it was at the grade stage");
      ps_fx_set_after_ui(false);
      check(render_frame(frame), "the grade stage runs effects again once they apply before the UI");

      // Scenario: technique toggles from another thread while frames render.
      std::atomic<bool> stop(false);
      std::thread toggler([&stop]() {
         unsigned round = 0;

         while (!stop.load()) {
            std::vector<PSFXTechniqueView> list = ps_fx_techniques();

            if (!list.empty()) {
               const PSFXTechniqueView &pick = list[round % list.size()];
               ps_fx_set_technique_enabled(pick.index, !pick.enabled);
               ps_fx_move_technique(pick.index, (round * 7) % list.size());
               ps_fx_edit_uniforms(pick.effect, [round](PSFXUniformStore &store) {
                  bool changed = false;

                  // Small out-of-range values: presets are never clamped. Huge
                  // loop counts are the extreme-values scenario below.
                  for (size_t index = 0; index < store.variables().size(); index++) {
                     const PSFXVariable &variable = store.variables()[index];

                     if (variable.is_saved() && variable.info.type.is_floating_point()) {
                        float values[16] = {};
                        std::fill(std::begin(values), std::end(values), (round & 1) != 0 ? 1.5f : -0.5f);
                        store.set_floats(index, values, 16);
                        changed = true;
                     }
                  }

                  return changed;
               });
            }

            round++;
            std::this_thread::sleep_for(std::chrono::milliseconds(3));
         }
      });

      frame.max_render_ms = 0.0;
      g_render_call_ms.clear();
      unsigned encoded_frames = 0;

      for (int index = 0; index < 400; index++) {
         encoded_frames += render_frame(frame) ? 1 : 0;
      }

      stop = true;
      toggler.join();
      check(frame.gpu_errors == 0, "no GPU errors while techniques toggle from another thread");
      check(ps_fx_summary().bypass_reason.find("GPU") == std::string::npos, "no GPU-failure bypass");
      std::vector<double> calls = g_render_call_ms;
      std::sort(calls.begin(), calls.end());
      size_t slow_calls = static_cast<size_t>(std::count_if(calls.begin(), calls.end(), [](double ms) { return ms > 2.0; }));
      printf("  render call max %.2f ms while toggling (median %.3f, p99 %.3f, %zu over 2 ms), %u of 400 frames carried effects\n",
             frame.max_render_ms, calls[calls.size() / 2], calls[calls.size() * 99 / 100], slow_calls, encoded_frames);
      check(encoded_frames > 0, "frames carried effects while toggling");

      // Scenario: the frame size changes, as with a window resize. The toggles
      // above were saved into the preset, so pending edits are flushed and the
      // original technique list is written back before it loads again.
      make_targets(frame, 1337, 771);
      fill_frame(frame);
      ps_fx_save_preset();
      write_text(support / "Presets" / "Main.ini", preset_text);
      check(ps_fx_load_preset(support / "Presets" / "Main.ini"), "reload the edited preset");
      ready = render_until_ready(frame, options.timeout_seconds);
      print_status();
      check(ready, "effects are ready again after a resize");
      summary = ps_fx_summary();
      check(summary.frame_width == 1337 && summary.frame_height == 771, "the runtime follows the new frame size");

      // Scenario: save the preset under another name and switch back and forth.
      check(ps_fx_save_preset_as(support / "Presets" / "Copy.ini"), "save preset as");
      check(fs::exists(support / "Presets" / "Copy.ini"), "the copied preset exists");
      check(ps_fx_load_preset(support / "Presets" / "Main.ini"), "switch back to the first preset");
      check(ps_fx_preset_files().size() >= 2, "preset files listed");

      // Scenario: Save As into a folder that doesn't exist fails and leaves the
      // active preset and ReShade.ini as they were.
      auto read_text = [](const fs::path &file) {
         std::ifstream stream(file);
         return std::string((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
      };
      fs::path main_preset = support / "Presets" / "Main.ini";

      check(!ps_fx_save_preset_as(support / "Missing" / "Lost.ini"), "Save As into a missing folder fails");
      check(ps_fx_preset_path() == main_preset, "a failed Save As keeps the active preset");
      check(read_text(support / "ReShade.ini").find("Lost.ini") == std::string::npos,
            "a failed Save As leaves ReShade.ini alone");

      // Scenario: a debounced save that can't be written keeps its edits, so the
      // preset switch that follows writes them before reading the next preset. A
      // folder stands where the preset is written.
      std::string toggled = g_expected.front();
      size_t toggled_index = SIZE_MAX;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.name + "@" + technique.effect_name == toggled) {
            toggled_index = technique.index;
         }
      }

      fs::path kept_preset = support / "Presets" / "Main.ini.kept";
      fs::rename(main_preset, kept_preset, error);
      fs::create_directories(main_preset / "blocking", error);
      ps_fx_set_technique_enabled(toggled_index, false);
      std::this_thread::sleep_for(std::chrono::milliseconds(1600));
      fs::remove_all(main_preset, error);
      fs::rename(kept_preset, main_preset, error);
      check(ps_fx_load_preset(support / "Presets" / "Copy.ini"), "switch presets after a failed save");

      std::string saved_main = read_text(main_preset);
      size_t techniques_at = saved_main.find("Techniques=");
      std::string techniques_line = techniques_at == std::string::npos
         ? std::string()
         : saved_main.substr(techniques_at, saved_main.find('\n', techniques_at) - techniques_at);
      check(!techniques_line.empty() && techniques_line.find(toggled) == std::string::npos,
            "the switch wrote the edit the failed save kept: " + techniques_line);
      check(ps_fx_load_preset(main_preset), "switch back to the first preset again");

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.name + "@" + technique.effect_name == toggled) {
            ps_fx_set_technique_enabled(technique.index, true);
         }
      }

      check(render_until_ready(frame, options.timeout_seconds), "the toggled technique comes back");
      check(ps_fx_save_preset(), "the preset is saved as it was");

      // Scenario: a reload while frames keep rendering.
      std::thread reloader([]() { ps_fx_reload(); });
      frame.max_render_ms = 0.0;

      for (int index = 0; index < 60; index++) {
         render_frame(frame);
      }

      reloader.join();
      printf("  render call max %.2f ms during reload\n", frame.max_render_ms);
      ready = render_until_ready(frame, options.timeout_seconds);
      print_status();
      check(ready, "effects are ready again after a reload");
      check(frame.gpu_errors == 0, "no GPU errors across resize, preset switch and reload");

      // Scenario: definitions change and the effect recompiles.
      ps_fx_set_preset_definitions({{"PS_FX_RUNTIME_CHECK", "1"}});
      ready = render_until_ready(frame, options.timeout_seconds);
      check(ready, "effects are ready again after a preset definition change");

      // Scenario: a second change while the first one's compiles run. Their jobs,
      // now stale, must not clear the newer jobs' compiling marks, or frames queue
      // the same compiles again. Stale jobs log nothing, so from the second change
      // on each effect compiles once. The pauses let the workers start some of the
      // first jobs, which take a few milliseconds here, and frames then come back
      // to back, so one lands while a mark is missing, as the longer compiles of
      // larger effects allow in game.
      int most_compiles = 0;
      bool ready_each_time = true;

      for (int pause_us : {0, 250, 500, 1000, 1500, 2000, 3000}) {
         ps_fx_set_preset_definitions({{"PS_FX_RUNTIME_CHECK", "2"}});
         std::this_thread::sleep_for(std::chrono::microseconds(pause_us));

         std::uintmax_t log_before = fs::file_size(kEffectsLog, error);
         ps_fx_set_preset_definitions({{"PS_FX_RUNTIME_CHECK", "1"}});

         for (Clock::time_point burst_end = Clock::now() + std::chrono::milliseconds(40); Clock::now() < burst_end;) {
            render_frame(frame);
         }

         ready_each_time = render_until_ready(frame, options.timeout_seconds) && ready_each_time;

         std::ifstream effects_log(kEffectsLog);
         std::map<std::string, int> compiles;

         effects_log.seekg(std::streamoff(error ? 0 : log_before));

         for (std::string line; std::getline(effects_log, line);) {
            std::istringstream words(line);
            std::string tag, effect, outcome, size;

            if (words >> tag >> effect >> outcome >> size && tag == "COMPILE") {
               most_compiles = std::max(most_compiles, ++compiles[effect + " " + size]);
            }
         }

         for (const auto &[compiled, count] : compiles) {
            if (count > 1) {
               printf("  %d us apart: %s compiled %d times\n", pause_us, compiled.c_str(), count);
            }
         }
      }

      check(ready_each_time, "effects are ready again after each pair of quick definition changes");
      check(most_compiles == 1, "after a second quick definition change each effect compiles once");

      // Scenario: Performance Mode recompiles every loaded effect with its
      // values as constants; turning it off brings the live values back.
      ps_fx_set_performance_mode(true);
      ready = render_until_ready(frame, options.timeout_seconds);
      check(ready, "effects are ready again in Performance Mode");

      // Recompiled code waits for its name to reach the startup guard file.
      for (int index = 0; index < 20; index++) {
         render_frame(frame);
         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }

      fill_frame(frame);
      uint64_t unprocessed = scene_checksum(frame);
      check(render_frame(frame) && scene_checksum(frame) != unprocessed, "effects change the scene in Performance Mode");
      std::ifstream saved_config(support / "ReShade.ini");
      std::string config_text((std::istreambuf_iterator<char>(saved_config)), std::istreambuf_iterator<char>());
      check(config_text.find("PerformanceMode=1") != std::string::npos, "ReShade.ini records Performance Mode");
      ps_fx_set_performance_mode(false);
      ready = render_until_ready(frame, options.timeout_seconds);
      check(ready, "effects are ready again once Performance Mode is off");
      check(frame.gpu_errors == 0, "no GPU errors across the Performance Mode switches");

      // Scenario: the load limit (ADR 0019), lowered so that these light
      // frames are over it. Effects pause once such frames fill a whole
      // window, say why, and run again as soon as a setting changes.
      ps_fx_set_load_limit_ms(0.001);
      Clock::time_point load_start = Clock::now();
      bool load_paused = false;

      while (!load_paused && Clock::now() - load_start < std::chrono::seconds(10)) {
         render_frame(frame);
         load_paused = ps_fx_summary().bypass_reason.find("too slow on the GPU") != std::string::npos;
      }

      double paused_after = std::chrono::duration<double>(Clock::now() - load_start).count();
      summary = ps_fx_summary();
      printf("  paused after %.2f s: '%s'\n", paused_after, summary.fault_notice.c_str());
      check(load_paused && paused_after >= kPSFXLoadWindowSeconds,
            "effects pause once frames over the load limit fill a whole window");
      check(summary.fault_notice.find("Paused effects") != std::string::npos, "the notice says why effects paused");
      check(!render_frame(frame), "a paused frame carries no effects");

      size_t load_technique = SIZE_MAX;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.enabled && load_technique == SIZE_MAX) {
            load_technique = technique.index;
         }
      }

      ps_fx_set_technique_enabled(load_technique, false);
      render_frame(frame);
      ps_fx_set_technique_enabled(load_technique, true);
      check(render_frame(frame), "effects run again once a setting changes");
      check(ps_fx_summary().fault_notice.empty(), "and the pause notice goes");
      ps_fx_set_load_limit_ms(kPSFXLoadLimitMs);

      // Scenario: the guard file can't be written, here because a folder
      // sits where its replacement is written. Recompiled code keeps waiting
      // until its name is on disk, and renders once writing works again.
      // Every effect is confirmed first, so the recompile has names to add;
      // names already in the file would protect the new code without a write.
      for (int index = 0; index < 150; index++) {
         render_frame(frame);
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(300));
      check(!fs::exists(support / "fx-startup-guard.txt"), "no guard file before the unwritable guard scenario");

      fs::path guard_blocker = support / "fx-startup-guard.txt.partial";
      fs::create_directories(guard_blocker / "blocked");
      ps_fx_set_preset_definitions({{"PS_FX_RUNTIME_CHECK", "2"}});

      // Ready here means compiled: no frame carries effects until the guard
      // is written.
      bool compiled = false;
      Clock::time_point compile_start = Clock::now();

      while (!compiled
             && std::chrono::duration<double>(Clock::now() - compile_start).count() < options.timeout_seconds) {
         render_frame(frame);
         compiled = all_enabled_ready();
         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }

      check(compiled, "effects compile while the guard file can't be written");

      for (int index = 0; index < 90; index++) {
         render_frame(frame);
         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }

      fill_frame(frame);
      uint64_t unguarded = scene_checksum(frame);
      render_frame(frame);
      check(scene_checksum(frame) == unguarded, "recompiled effects wait while the guard file can't be written");
      check(ps_fx_summary().techniques_awaiting_guard > 0, "the summary counts the techniques waiting for the guard");

      fs::remove_all(guard_blocker, error);
      bool guarded_rendered = false;

      for (int index = 0; index < 300 && !guarded_rendered; index++) {
         fill_frame(frame);
         uint64_t filled = scene_checksum(frame);
         render_frame(frame);
         guarded_rendered = scene_checksum(frame) != filled;
         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }

      check(guarded_rendered, "recompiled effects render once the guard file can be written again");

      bool none_waiting = false;

      for (int index = 0; index < 300 && !none_waiting; index++) {
         render_frame(frame);
         none_waiting = ps_fx_summary().techniques_awaiting_guard == 0;
         std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }

      check(none_waiting, "and counts none once the guard file names them");
      ps_fx_set_preset_definitions({{"PS_FX_RUNTIME_CHECK", "1"}});
      ready = render_until_ready(frame, options.timeout_seconds);
      check(ready, "effects are ready again after the guard scenario");

      summary = ps_fx_summary();
      check(summary.bypass_reason.empty(), "no bypass before the extreme-values scenario: '" + summary.bypass_reason + "'");

      // Scenario: the preset file is locked, as Finder's "Locked" checkbox leaves it.
      // Edits are kept, and the overlay says they are not being saved until one lands.
      {
         fs::path locked_preset = summary.preset_path;
         size_t edited_id = SIZE_MAX;

         for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
            if (technique.enabled) {
               edited_id = technique.index;
               break;
            }
         }

         check(edited_id != SIZE_MAX, "an enabled technique to edit for the locked-preset scenario");
         check(chflags(locked_preset.c_str(), UF_IMMUTABLE) == 0, "the preset file can be locked");

         ps_fx_set_technique_enabled(edited_id, false);
         ps_fx_set_technique_enabled(edited_id, true);

         bool noticed = false;

         for (int index = 0; index < 300 && !noticed; index++) {
            render_frame(frame);
            noticed = !ps_fx_summary().save_notice.empty();
            std::this_thread::sleep_for(std::chrono::milliseconds(16));
         }

         printf("  notice: %s\n", ps_fx_summary().save_notice.c_str());
         check(noticed, "a locked preset file is reported as changes not being saved");
         check(ps_fx_summary().save_notice.find(locked_preset.filename().u8string()) != std::string::npos,
               "the notice names the file");
         check(chflags(locked_preset.c_str(), 0) == 0, "the preset file can be unlocked");

         ps_fx_set_technique_enabled(edited_id, false);
         ps_fx_set_technique_enabled(edited_id, true);

         bool cleared = false;

         for (int index = 0; index < 300 && !cleared; index++) {
            render_frame(frame);
            cleared = ps_fx_summary().save_notice.empty();
            std::this_thread::sleep_for(std::chrono::milliseconds(16));
         }

         check(cleared, "the notice goes once a save lands again");
         ready = render_until_ready(frame, options.timeout_seconds);
         check(ready, "effects are ready again after the locked-preset scenario");
      }

      // Scenario: "bufready_depth" tells effects whether they got depth this
      // frame, as ReShade's Generic Depth add-on does. Only the painting
      // effect runs, so the center pixel shows what it read.
      std::vector<size_t> enabled_ids;
      size_t depth_ready_id = SIZE_MAX;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.enabled) {
            enabled_ids.push_back(technique.index);
         }

         if (technique.name + "@" + technique.effect_name == "DepthReady@Depth_Ready.fx") {
            depth_ready_id = technique.index;
         }
      }

      check(depth_ready_id != SIZE_MAX, "the depth-ready test effect compiled");

      if (depth_ready_id != SIZE_MAX) {
         std::vector<std::string> expected_before = g_expected;

         for (size_t id : enabled_ids) {
            ps_fx_set_technique_enabled(id, false);
         }

         ps_fx_set_technique_enabled(depth_ready_id, true);
         g_expected = {"DepthReady@Depth_Ready.fx"};
         check(render_until_ready(frame, options.timeout_seconds), "the depth-ready test effect renders");

         uint32_t rgb[3] = {};
         render_frame(frame);
         center_pixel(frame, rgb);
         check(rgb[1] > 1000 && rgb[0] < 20, "an effect reads bufready_depth as true with depth ("
                  + std::to_string(rgb[0]) + ", " + std::to_string(rgb[1]) + ")");

         id<MTLTexture> depth = frame.depth;
         frame.depth = nil;
         render_frame(frame);
         center_pixel(frame, rgb);
         frame.depth = depth;
         check(rgb[0] > 1000 && rgb[1] < 20, "an effect reads bufready_depth as false without depth ("
                  + std::to_string(rgb[0]) + ", " + std::to_string(rgb[1]) + ")");

         // Only distances need the clip planes; depth as on Windows does not.
         PSFXClipPlanes clip = frame.clip;
         frame.clip = {0.0f, 0.0f};
         render_frame(frame);
         center_pixel(frame, rgb);
         check(rgb[1] > 1000 && rgb[0] < 20, "depth as on Windows does not need the clip planes ("
                  + std::to_string(rgb[0]) + ", " + std::to_string(rgb[1]) + ")");

         ps_fx_set_real_depth(true);
         render_frame(frame);
         center_pixel(frame, rgb);
         ps_fx_set_real_depth(false);
         frame.clip = clip;
         check(rgb[0] > 1000 && rgb[1] < 20, "real distances give no depth when the clip planes are unusable ("
                  + std::to_string(rgb[0]) + ", " + std::to_string(rgb[1]) + ")");

         ps_fx_set_technique_enabled(depth_ready_id, false);

         for (size_t id : enabled_ids) {
            ps_fx_set_technique_enabled(id, true);
         }

         g_expected = expected_before;
         check(render_until_ready(frame, options.timeout_seconds), "the other effects come back");
      }

      // Scenario: an effect whose uniform layout depends on the frame size, seen at sizes the
      // runtime keeps built. The one set of uniform values has to follow the layout of the size
      // being drawn, whichever size compiled last, or the narrow frame reads Pad as Level.
      size_t layout_id = SIZE_MAX;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         if (technique.name + "@" + technique.effect_name == "LayoutBySize@Layout_Size.fx") {
            layout_id = technique.index;
         }
      }

      check(layout_id != SIZE_MAX, "the frame-size layout test effect compiled");

      if (layout_id != SIZE_MAX) {
         std::vector<std::string> expected_before = g_expected;

         for (size_t id : enabled_ids) {
            ps_fx_set_technique_enabled(id, false);
         }

         ps_fx_set_technique_enabled(layout_id, true);
         g_expected = {"LayoutBySize@Layout_Size.fx"};

         auto level_at = [&](NSUInteger width, NSUInteger height) {
            make_targets(frame, width, height);
            fill_frame(frame);
            render_until_ready(frame, options.timeout_seconds);
            fill_frame(frame);
            render_frame(frame);

            uint32_t rgb[3] = {};
            center_pixel(frame, rgb);

            return rgb[0];
         };
         const NSUInteger sizes[][2] = {{1337, 771}, {1600, 900}, {1337, 771}, {1600, 900}, {1337, 771}};

         for (const auto &size : sizes) {
            uint32_t red = level_at(size[0], size[1]);

            check(red >= 508 && red <= 516, "a " + std::to_string(size[0]) + " pixel wide frame reads its own uniform layout ("
                     + std::to_string(red) + " of 512)");
         }

         ps_fx_set_technique_enabled(layout_id, false);

         for (size_t id : enabled_ids) {
            ps_fx_set_technique_enabled(id, true);
         }

         g_expected = expected_before;
         check(render_until_ready(frame, options.timeout_seconds), "the other effects come back after the layout scenario");
      }

      // Scenario: effects read Roblox's depth as distance (ADR 0009). Each
      // depth distance copy runs alone over depth holding known distances, and
      // ReShade.fxh's linearization must return them through the definitions
      // it compiled with: the configuration's, the preset's own, and a
      // logarithmic curve, and after the UI from the depth snapshot.
      {
         std::map<std::string, size_t> distance_ids;
         std::vector<size_t> on_ids;
         Clock::time_point waited = Clock::now();

         while (distance_ids.size() < 6
                && std::chrono::duration<double>(Clock::now() - waited).count() < options.timeout_seconds) {
            render_frame(frame);
            distance_ids.clear();
            on_ids.clear();

            for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
               if (technique.enabled) {
                  on_ids.push_back(technique.index);
               }

               bool reads_depth = technique.name == "DepthDistance" || technique.name == "DepthRaw"
                  || technique.name == "DepthThroughLens" || technique.name == "DepthCamera";

               if (reads_depth) {
                  distance_ids[technique.effect_name] = technique.index;
               }
            }
         }

         check(distance_ids.size() == 6, "the depth test effects compiled");

         struct DistanceCase {
            const char *file;
            const char *what;
            size_t bands;
            bool after_ui;
            bool real_depth;
         };

         // By default effects read Roblox's depth as it is; the rest read
         // distance, and a depth-of-field effect always does. ReShade's
         // logarithmic decode loses float precision far out, so that copy is
         // held to the near bands.
         const DistanceCase cases[] = {
            {"Depth_Raw.fx", "Roblox's depth as on Windows", 4, false, false},
            {"Depth_Raw.fx", "Roblox's depth as on Windows, after the UI", 4, true, false},
            {"Depth_Distance.fx", "real distances, the configuration's definitions", 4, false, true},
            {"Depth_Distance.fx", "real distances after the UI, from the depth snapshot", 4, true, true},
            {"Depth_Distance_Far.fx", "real distances, the preset's far plane of 500 with a multiplier of 2", 4, false,
             true},
            {"Depth_Distance_Log.fx", "real distances, logarithmic depth", 2, false, true},
            {"LightDoF.fx", "depth of field reads distance while the preset reads depth as on Windows", 4, false, false},
            {"LightDoF.fx", "depth of field reads distance after the UI too", 4, true, false},
            {"LightDoF.fx", "depth of field reads distance with real distances on", 4, false, true},
         };

         check(!ps_fx_real_depth(), "effects read depth as on Windows unless the preset asks for distance");

         std::vector<std::string> expected_before = g_expected;
         id<MTLTexture> depth = frame.depth;
         frame.depth = make_distance_depth(frame);

         for (size_t id : on_ids) {
            ps_fx_set_technique_enabled(id, false);
         }

         for (const DistanceCase &distance : cases) {
            auto found = distance_ids.find(distance.file);

            if (found == distance_ids.end()) {
               continue;
            }

            std::string file = distance.file;
            std::string technique = file == "Depth_Raw.fx" ? "DepthRaw" : file == "LightDoF.fx" ? "DepthThroughLens" : "DepthDistance";

            ps_fx_set_real_depth(distance.real_depth);
            ps_fx_set_technique_enabled(found->second, true);
            g_expected = {technique + "@" + file};
            check(render_until_ready(frame, options.timeout_seconds), std::string(distance.file) + " renders");
            ps_fx_set_after_ui(distance.after_ui);

            bool carried = distance.after_ui ? render_frame_after_ui(frame) : render_frame(frame);

            check(carried, std::string(distance.what) + ": the frame carried the effect");
            check_bands(frame, distance.what, distance.bands);
            ps_fx_set_after_ui(false);
            ps_fx_set_technique_enabled(found->second, false);
         }

         // One frame with both: the depth-of-field copy, after the effect that
         // reads Roblox's depth, writes its own reading in red and that
         // effect's in blue.
         auto raw = distance_ids.find("Depth_Raw.fx");
         auto depth_of_field = distance_ids.find("LightDoF.fx");

         if (raw != distance_ids.end() && depth_of_field != distance_ids.end()) {
            const std::string what = "one frame with depth as on Windows and depth of field";

            ps_fx_set_real_depth(false);
            ps_fx_set_technique_enabled(raw->second, true);
            ps_fx_set_technique_enabled(depth_of_field->second, true);
            g_expected = {"DepthRaw@Depth_Raw.fx", "DepthThroughLens@LightDoF.fx"};
            check(render_until_ready(frame, options.timeout_seconds), what + " renders");
            check(render_frame(frame), what + ": the frame carried the effects");
            check_bands(frame, what + ", depth of field", 4, kRedShift);
            check_bands(frame, what + ", the other effect", 4, kBlueShift);
            ps_fx_set_technique_enabled(raw->second, false);
            ps_fx_set_technique_enabled(depth_of_field->second, false);
         }

         // An effect whose field of view follows the measured camera reads distance with it, and
         // one keeping the preset's angle reads the depth that angle was tuned on (ADR 0068).
         auto camera_effect = distance_ids.find("Depth_Camera.fx");

         if (camera_effect != distance_ids.end()) {
            struct CameraCase {
               const char *what;
               float degrees;
               bool follows;
            };

            const CameraCase camera_cases[] = {
               {"following a measured camera reads distance", 70.0f, true},
               {"following with no camera measured keeps the preset's angle and depth as on Windows", 0.0f, true},
               {"a preset that does not follow keeps its angle and depth as on Windows", 70.0f, false},
            };

            ps_fx_set_real_depth(false);
            ps_fx_set_technique_enabled(camera_effect->second, true);
            g_expected = {"DepthCamera@Depth_Camera.fx"};
            check(render_until_ready(frame, options.timeout_seconds), "Depth_Camera.fx renders");

            for (const CameraCase &camera_case : camera_cases) {
               ps_fx_set_measured_fov(camera_case.follows);
               ps_fx_set_measured_camera(camera_case.degrees, 0.1f, 1.9f);
               check(render_frame(frame), std::string(camera_case.what) + ": the frame carried the effect");
               check_bands(frame, camera_case.what, 4);
            }

            ps_fx_set_measured_camera(0.0f, 0.0f, 0.0f);
            ps_fx_set_measured_fov(true);
            ps_fx_set_technique_enabled(camera_effect->second, false);
         }

         frame.depth = depth;

         // The choice lives in the preset: on writes its key, off removes it.
         auto preset_has_real_depth = [&support]() {
            ps_fx_save_preset();

            std::ifstream stream(support / "Presets" / "Main.ini");
            std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());

            return text.find("PrismShadeRealDepth=1") != std::string::npos;
         };

         ps_fx_set_real_depth(true);
         check(preset_has_real_depth(), "real distances are saved in the preset");
         ps_fx_set_real_depth(false);
         check(!preset_has_real_depth(), "turning real distances off removes the key from the preset");

         write_text(support / "Presets" / "RealDepth.ini", "PrismShadeRealDepth=1\n" + preset_text);
         check(ps_fx_load_preset(support / "Presets" / "RealDepth.ini") && ps_fx_real_depth(),
               "loading a preset that asks for real distances turns them on");
         check(ps_fx_load_preset(support / "Presets" / "Main.ini") && !ps_fx_real_depth(),
               "loading a preset without the key reads depth as on Windows again");

         // Following the camera is a preset's choice too, on unless the preset turns it off, and it
         // never reaches the sliders (ADR 0068).
         auto preset_measured_fov_entry = [&support]() {
            ps_fx_save_preset();

            std::ifstream stream(support / "Presets" / "Main.ini");
            std::string line;
            std::string entry;

            while (std::getline(stream, line)) {
               if (line.rfind("PrismShadeMeasuredFov=", 0) == 0) {
                  entry = line;
               }
            }

            return entry;
         };

         check(ps_fx_measured_fov(), "effects follow the measured camera unless the preset turns it off");
         ps_fx_set_measured_camera(70.0f, 0.1f, 1.9f);
         check(std::fabs(ps_fx_applied_field_of_view() - 70.0f) < 1e-4f, "a measured camera is applied by default");

         PSFXMeasuredCamera measured = ps_fx_measured_camera();

         check(measured.vertical_fov_degrees == 70.0f && measured.near_plane == 0.1f && measured.aspect == 1.9f,
               "the measured camera is kept for the overlay whether or not the preset follows it");
         ps_fx_set_measured_fov(false);
         check(preset_measured_fov_entry() == "PrismShadeMeasuredFov=0", "not following the camera is saved in the preset");
         check(ps_fx_applied_field_of_view() == 0.0f, "a preset that does not follow the camera keeps its own angle");
         ps_fx_set_measured_fov(true);
         check(preset_measured_fov_entry().empty(), "following again removes the key, since it is the default");
         check(std::fabs(ps_fx_applied_field_of_view() - 70.0f) < 1e-4f, "the measured angle is applied again");
         ps_fx_set_measured_camera(0.0f, 0.1f, 1.9f);
         check(ps_fx_applied_field_of_view() == 0.0f, "no camera measured means nothing is applied");
         measured = ps_fx_measured_camera();
         check(measured.vertical_fov_degrees == 0.0f && measured.near_plane == 0.0f && measured.aspect == 0.0f,
               "without a valid angle the near plane and aspect are not offered either");
         ps_fx_set_measured_camera(std::nanf(""), 0.1f, 1.9f);
         check(ps_fx_measured_camera().vertical_fov_degrees == 0.0f, "an angle that is not a number is no camera");
         ps_fx_set_measured_camera(70.0f, -1.0f, 0.0f);
         measured = ps_fx_measured_camera();
         check(measured.vertical_fov_degrees == 70.0f && measured.near_plane == 0.0f && measured.aspect == 0.0f,
               "a near plane or aspect that is not positive is left out while the angle stays");
         ps_fx_set_measured_camera(0.0f, 0.0f, 0.0f);

         check(!ps_fx_camera_readout_requested(), "nothing asks for the camera readout before a page does");
         ps_fx_request_camera_readout();
         check(ps_fx_camera_readout_requested(), "a page that shows the camera asks for it");
         std::this_thread::sleep_for(std::chrono::milliseconds(1100));
         check(!ps_fx_camera_readout_requested(), "the request lapses once the page stops asking");

         // The overlay's depth view goes last so it draws over what the other effects made.
         std::vector<PSFXTechniqueView> render_order = ps_fx_techniques();

         if (render_order.size() > 1) {
            size_t first_id = render_order.front().index;

            ps_fx_move_technique(first_id, render_order.size() - 1);
            check(ps_fx_techniques().back().index == first_id, "moving a technique to the last position puts it last");
            ps_fx_move_technique(first_id, 0);
            check(ps_fx_techniques().front().index == first_id, "and moving it back puts it first again");
         }

         write_text(support / "Presets" / "OwnFov.ini", "PrismShadeMeasuredFov=0\n" + preset_text);
         check(ps_fx_load_preset(support / "Presets" / "OwnFov.ini") && !ps_fx_measured_fov(),
               "loading a preset that keeps its own angle turns following off");
         write_text(support / "Presets" / "MeasuredFov.ini", "PrismShadeMeasuredFov=1\n" + preset_text);
         check(ps_fx_load_preset(support / "Presets" / "MeasuredFov.ini") && ps_fx_measured_fov(),
               "loading a preset written to follow the camera when it was opt-in still follows it");
         check(ps_fx_load_preset(support / "Presets" / "OwnFov.ini") && ps_fx_load_preset(support / "Presets" / "Main.ini")
                  && ps_fx_measured_fov(),
               "loading a preset without the key follows the camera again");

         for (size_t id : on_ids) {
            ps_fx_set_technique_enabled(id, true);
         }

         g_expected = expected_before;
         check(render_until_ready(frame, options.timeout_seconds), "the other effects come back after the depth distances");
      }

      // Everything enabled has now rendered well past the confirmation window.
      for (int index = 0; index < 150; index++) {
         render_frame(frame);
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(300));
      check(!fs::exists(support / "fx-startup-guard.txt"), "the guard file is gone once every effect rendered cleanly");

      printf("  slowest frame %.1f ms on the GPU\n", g_worst_frame_ms);

      if (!options.gpu_fault) {
         fs::remove_all(home, error);
         printf("%s: %d failure(s)\n", g_failures == 0 ? "OK" : "FAILED", g_failures);

         return g_failures == 0 ? 0 : 1;
      }

      // The fault scenario faults on purpose, so the cap is off from here.
      g_max_frame_ms = 0.0;

      // Scenario: a dev types a huge value into every variable of one effect.
      // Loop counts that large can keep the GPU busy until macOS kills the
      // command buffer. The runtime must turn that effect off rather than keep
      // faulting the game's frames, and the other effects must keep running.
      std::string victim = g_expected.front();
      std::string victim_file = victim.substr(victim.find('@') + 1);
      size_t victim_effect = SIZE_MAX;

      for (const PSFXEffectView &effect : ps_fx_effects()) {
         victim_effect = effect.name == victim_file ? effect.index : victim_effect;
      }

      ps_fx_edit_uniforms(victim_effect, [](PSFXUniformStore &store) {
         for (size_t index = 0; index < store.variables().size(); index++) {
            if (store.variables()[index].is_saved()) {
               float values[16];
               std::fill(std::begin(values), std::end(values), 1.0e6f);
               store.set_floats(index, values, 16);
            }
         }

         return true;
      });

      frame.gpu_errors = 0;

      for (int index = 0; index < 20; index++) {
         render_frame(frame);
      }

      summary = ps_fx_summary();
      printf("  %u GPU errors with extreme values; notice '%s'; bypass '%s'\n", frame.gpu_errors,
             summary.fault_notice.c_str(), summary.bypass_reason.c_str());

      bool victim_enabled = false;

      for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
         victim_enabled = victim_enabled || (technique.effect == victim_effect && technique.enabled);
      }

      if (frame.gpu_errors > 0) {
         check(summary.fault_notice.find(victim_file) != std::string::npos, "the fault names the changed effect");
         check(!victim_enabled, "the faulting effect is turned off");
         check(!summary.effects_enabled || summary.bypass_reason.find("GPU failed") == std::string::npos,
               "the other effects are not stopped for one effect's fault");

         std::this_thread::sleep_for(std::chrono::seconds(2));
         frame.gpu_errors = 0;
         unsigned carried = 0;

         for (int index = 0; index < 60; index++) {
            carried += render_frame(frame) ? 1 : 0;
         }

         printf("  after the fault: %u GPU errors, %u of 60 frames carried effects\n", frame.gpu_errors, carried);
         check(frame.gpu_errors == 0, "frames render cleanly again after the faulting effect is off");
         check(carried > 0, "the remaining effects keep running after the fault");
      } else {
         printf("  no GPU fault with extreme values on this machine\n");
      }

      fs::remove_all(home, error);
      printf("%s: %d failure(s)\n", g_failures == 0 ? "OK" : "FAILED", g_failures);

      return g_failures == 0 ? 0 : 1;
   }
}
