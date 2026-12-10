#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <string>
#include <unistd.h>
#include <utility>
#include <vector>

#include "PSFXBuild.h"
#include "PSFXCompiler.h"
#include "PSFXUniforms.h"

// Runs small ReShade FX effects through the compiler, the Metal build and the
// technique encoder the runtime uses, on a synthetic back buffer, and compares
// the pixels with what ReShade defines: texture coordinates from the top left,
// the back buffer copy between passes, blend, write-mask and stencil states,
// render targets that keep their contents between frames unless cleared, a
// pass reading the texture it renders to as zero, sampler address modes and
// filters, sRGB reads and writes (on effect textures and on an 8-bit back buffer),
// mipmap generation, the sampler's level-of-detail bias, out parameters a function
// leaves unwritten, raw depth, compute passes and the uniform layout. The corpus
// checks only show that effects compile and run; this shows that they compute what
// they would on Windows. Every scenario has a control that changes the expected result.
//
//   prismshade_fx_semantics_check
//
// It renders on the GPU and needs no effect library.

namespace fs = std::filesystem;

namespace {

constexpr uint32_t kWidth = 64;
constexpr uint32_t kHeight = 32;

// One step of the 10-bit back buffer, with room for rounding on the way in
// and out.
constexpr float kTenBit = 1.5f / 1023.0f;

int g_failures = 0;
int g_checks = 0;

void check(bool condition, const std::string &what) {
   printf("%s %s\n", condition ? "PASS" : "FAIL", what.c_str());
   fflush(stdout);
   g_checks++;
   g_failures += condition ? 0 : 1;
}

struct Gpu {
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   fs::path scratch;
};

using Fill = std::function<void(uint32_t x, uint32_t y, float rgb[3])>;
using EditUniforms = std::function<void(PSFXUniformStore &store)>;

struct Run {
   std::string technique;
   unsigned frames = 1;
   Fill fill;
   bool with_depth = true;
   bool performance_mode = false;
   // The frame format. 10-bit RGB has no sRGB view; the 8-bit format does.
   MTLPixelFormat format = MTLPixelFormatRGB10A2Unorm;
   EditUniforms edit;
};

Run technique_run(const std::string &technique, unsigned frames = 1, Fill fill = Fill()) {
   Run run;
   run.technique = technique;
   run.frames = frames;
   run.fill = std::move(fill);

   return run;
}

struct Image {
   bool valid = false;
   std::vector<float> rgb;

   float at(uint32_t x, uint32_t y, uint32_t channel) const { return rgb[(y * kWidth + x) * 3 + channel]; }
};

void fill_grey(uint32_t, uint32_t, float rgb[3]) {
   rgb[0] = rgb[1] = rgb[2] = 0.5f;
}

void fill_pattern(uint32_t x, uint32_t y, float rgb[3]) {
   rgb[0] = static_cast<float>(x) / (kWidth - 1);
   rgb[1] = static_cast<float>(y) / (kHeight - 1);
   rgb[2] = ((x + y) & 1) != 0 ? 0.8f : 0.2f;
}

float depth_at_row(uint32_t y) {
   return 0.1f + 0.8f * (static_cast<float>(y) + 0.5f) / kHeight;
}

uint32_t to_ten_bit(float value) {
   return static_cast<uint32_t>(std::lround(std::clamp(value, 0.0f, 1.0f) * 1023.0f));
}

id<MTLTexture> make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height,
                            MTLStorageMode storage) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
   descriptor.storageMode = storage;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

   return [device newTextureWithDescriptor:descriptor];
}

uint32_t to_byte(float value) {
   return static_cast<uint32_t>(std::lround(std::clamp(value, 0.0f, 1.0f) * 255.0f));
}

void write_backbuffer(id<MTLTexture> backbuffer, const Fill &fill) {
   std::vector<uint32_t> pixels(kWidth * kHeight);
   bool is_bgra8 = backbuffer.pixelFormat == MTLPixelFormatBGRA8Unorm;

   for (uint32_t y = 0; y < kHeight; y++) {
      for (uint32_t x = 0; x < kWidth; x++) {
         float rgb[3] = {};
         fill(x, y, rgb);
         pixels[y * kWidth + x] = is_bgra8
            ? to_byte(rgb[2]) | (to_byte(rgb[1]) << 8) | (to_byte(rgb[0]) << 16) | (255u << 24)
            : to_ten_bit(rgb[0]) | (to_ten_bit(rgb[1]) << 10) | (to_ten_bit(rgb[2]) << 20) | (3u << 30);
      }
   }

   [backbuffer replaceRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
                 mipmapLevel:0
                   withBytes:pixels.data()
                 bytesPerRow:kWidth * 4];
}

void write_depth(id<MTLTexture> depth) {
   std::vector<float> values(kWidth * kHeight);

   for (uint32_t y = 0; y < kHeight; y++) {
      std::fill(values.begin() + y * kWidth, values.begin() + (y + 1) * kWidth, depth_at_row(y));
   }

   [depth replaceRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
            mipmapLevel:0
              withBytes:values.data()
            bytesPerRow:kWidth * sizeof(float)];
}

Image read_backbuffer(id<MTLTexture> backbuffer) {
   std::vector<uint32_t> pixels(kWidth * kHeight);
   Image image;

   [backbuffer getBytes:pixels.data() bytesPerRow:kWidth * 4 fromRegion:MTLRegionMake2D(0, 0, kWidth, kHeight)
            mipmapLevel:0];
   image.rgb.resize(kWidth * kHeight * 3);

   bool is_bgra8 = backbuffer.pixelFormat == MTLPixelFormatBGRA8Unorm;

   for (size_t index = 0; index < pixels.size(); index++) {
      for (size_t channel = 0; channel < 3; channel++) {
         if (is_bgra8) {
            uint32_t value = (pixels[index] >> (8 * (2 - channel))) & 255u;
            image.rgb[index * 3 + channel] = static_cast<float>(value) / 255.0f;
         } else {
            uint32_t value = (pixels[index] >> (10 * channel)) & 1023u;
            image.rgb[index * 3 + channel] = static_cast<float>(value) / 1023.0f;
         }
      }
   }

   image.valid = true;

   return image;
}

const char *kPrelude = R"(
texture BackBufferTex : COLOR;
texture DepthBufferTex : DEPTH;
sampler BackBuffer { Texture = BackBufferTex; };
sampler DepthBuffer { Texture = DepthBufferTex; };

void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD)
{
   texcoord.x = (id == 2) ? 2.0 : 0.0;
   texcoord.y = (id == 1) ? 2.0 : 0.0;
   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}
)";

PSFXCompileResult compile_effect(const Gpu &gpu, const std::string &file, const std::string &source,
                                 bool performance_mode, MTLPixelFormat format = MTLPixelFormatRGB10A2Unorm) {
   fs::path path = gpu.scratch / file;
   std::ofstream(path, std::ios::binary | std::ios::trunc) << kPrelude << source;

   PSFXCompileRequest request;
   request.source_file = path;
   request.buffer_width = kWidth;
   request.buffer_height = kHeight;
   request.color_format = ps_fx_reshade_format(format);
   request.color_bit_depth = ps_fx_format_bit_depth(format);
   request.msl_version = ps_fx_msl_version_for(gpu.device);
   request.performance_mode = performance_mode;

   return ps_fx_compile_on_large_stack(request);
}

// Whether a pass would sample a texture it renders to. Metal leaves that read
// undefined, and it is a candidate cause of Macs freezing (ADR 0014), so the
// check never encodes such a pass.
bool samples_its_render_target(const PSFXBuiltPass &pass) {
   for (const PSFXBinding &binding : pass.textures) {
      if (binding.slot != PSFXTextureSlot::owned || binding.texture == nil) {
         continue;
      }

      id<MTLTexture> sampled = binding.texture.parentTexture != nil ? binding.texture.parentTexture : binding.texture;

      for (id<MTLTexture> target : pass.render_targets) {
         id<MTLTexture> drawn = target.parentTexture != nil ? target.parentTexture : target;

         if (sampled == drawn) {
            return true;
         }
      }
   }

   return false;
}

// Compiles and builds `source`, then renders `run.technique` on a back buffer
// filled with `run.fill` for `run.frames` frames and returns the back buffer.
// Every call builds with a new texture registry, so effect textures start at
// zero, as they do when an effect loads.
Image render(const Gpu &gpu, const std::string &file, const std::string &source, const Run &run) {
   Image failed;
   PSFXCompileResult compiled = compile_effect(gpu, file, source, run.performance_mode, run.format);

   if (!compiled.success) {
      printf("  %s does not compile:\n%s\n", file.c_str(), compiled.errors.c_str());

      return failed;
   }

   PSFXFrameConfig config;
   config.device = gpu.device;
   config.width = kWidth;
   config.height = kHeight;
   config.color_format = run.format;
   config.msl_version = ps_fx_msl_version_for(gpu.device);
   config.texture_search_paths = {gpu.scratch};

   PSFXTextureRegistry registry;
   std::string errors;
   std::shared_ptr<PSFXBuiltEffect> built = ps_fx_build_effect(config, compiled, registry, gpu.queue, 0, errors);

   if (built == nullptr) {
      printf("  %s does not build:\n%s\n", file.c_str(), errors.c_str());

      return failed;
   }

   auto named = [&run](const PSFXBuiltTechnique &candidate) { return candidate.name == run.technique; };
   auto technique = std::find_if(built->techniques.begin(), built->techniques.end(), named);

   if (technique == built->techniques.end()) {
      printf("  %s has no technique %s\n", file.c_str(), run.technique.c_str());

      return failed;
   }

   for (const PSFXBuiltPass &pass : technique->passes) {
      if (samples_its_render_target(pass)) {
         printf("  %s samples a texture it renders to; not rendered\n", run.technique.c_str());

         return failed;
      }
   }

   PSFXFrameTargets targets;
   targets.backbuffer = make_texture(gpu.device, run.format, kWidth, kHeight, MTLStorageModeShared);
   targets.color = make_texture(gpu.device, run.format, kWidth, kHeight, MTLStorageModePrivate);

   MTLPixelFormat srgb_format = ps_fx_srgb_variant(run.format);

   if (srgb_format != MTLPixelFormatInvalid) {
      targets.backbuffer_srgb = [targets.backbuffer newTextureViewWithPixelFormat:srgb_format];
      targets.color_srgb = [targets.color newTextureViewWithPixelFormat:srgb_format];
   }

   targets.empty = make_texture(gpu.device, MTLPixelFormatRGBA8Unorm, 1, 1, MTLStorageModeShared);
   targets.stencil = registry.stencil;

   uint32_t zero = 0;
   [targets.empty replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];

   if (run.with_depth) {
      targets.depth = make_texture(gpu.device, MTLPixelFormatR32Float, kWidth, kHeight, MTLStorageModeShared);
      write_depth(targets.depth);
   }

   PSFXUniformStore uniforms;
   uniforms.assign(compiled.module);

   if (run.edit) {
      run.edit(uniforms);
   }

   uint32_t random_state = 1;
   size_t uniform_bytes = std::max<size_t>({uniforms.storage().size(), built->uniform_bytes, 16});

   for (unsigned frame = 0; frame < run.frames; frame++) {
      write_backbuffer(targets.backbuffer, run.fill ? run.fill : Fill(fill_grey));

      PSFXFrameInputs inputs;
      inputs.frame_count = frame;
      inputs.frame_time_ms = 16.0;
      inputs.depth_ready = run.with_depth;
      uniforms.update_specials(inputs, random_state);

      id<MTLBuffer> buffer = [gpu.device newBufferWithLength:uniform_bytes options:MTLResourceStorageModeShared];
      std::memcpy(buffer.contents, uniforms.storage().data(), uniforms.storage().size());
      targets.uniforms = buffer;

      id<MTLCommandBuffer> command_buffer = [gpu.queue commandBuffer];
      ps_fx_encode_technique(command_buffer, *technique, targets);
      [command_buffer commit];
      [command_buffer waitUntilCompleted];

      if (command_buffer.status == MTLCommandBufferStatusError) {
         printf("  %s: GPU error: %s\n", run.technique.c_str(), command_buffer.error.localizedDescription.UTF8String);

         return failed;
      }
   }

   return read_backbuffer(targets.backbuffer);
}

bool near(float value, float expected, float tolerance) {
   return std::fabs(value - expected) <= tolerance;
}

std::string triple(float r, float g, float b) {
   char text[64];
   snprintf(text, sizeof(text), "(%.4f, %.4f, %.4f)", r, g, b);

   return text;
}

// Checks one pixel against an expected color and names both when they differ.
void expect_pixel(const Image &image, uint32_t x, uint32_t y, float r, float g, float b, float tolerance,
                  const std::string &what) {
   if (!image.valid) {
      check(false, what + ": nothing rendered");

      return;
   }

   float actual[3] = {image.at(x, y, 0), image.at(x, y, 1), image.at(x, y, 2)};
   bool matches = near(actual[0], r, tolerance) && near(actual[1], g, tolerance) && near(actual[2], b, tolerance);
   std::string detail = matches ? "" : ": pixel (" + std::to_string(x) + ", " + std::to_string(y) + ") is "
      + triple(actual[0], actual[1], actual[2]) + ", expected " + triple(r, g, b);

   check(matches, what + detail);
}

// Checks every pixel with `expected`, reporting the first that differs.
void expect_every_pixel(const Image &image, const std::function<void(uint32_t, uint32_t, float[3])> &expected,
                        float tolerance, const std::string &what) {
   if (!image.valid) {
      check(false, what + ": nothing rendered");

      return;
   }

   for (uint32_t y = 0; y < kHeight; y++) {
      for (uint32_t x = 0; x < kWidth; x++) {
         float rgb[3] = {};
         expected(x, y, rgb);

         bool matches = near(image.at(x, y, 0), rgb[0], tolerance) && near(image.at(x, y, 1), rgb[1], tolerance)
            && near(image.at(x, y, 2), rgb[2], tolerance);

         if (!matches) {
            expect_pixel(image, x, y, rgb[0], rgb[1], rgb[2], tolerance, what);

            return;
         }
      }
   }

   check(true, what);
}

float center_of(uint32_t index, uint32_t size) {
   return (static_cast<float>(index) + 0.5f) / static_cast<float>(size);
}

void check_coordinates(const Gpu &gpu) {
   const char *source = R"(
float4 TexcoordPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(texcoord.x, texcoord.y, position.y / BUFFER_HEIGHT, 1.0);
}
float4 PositionPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(position.x / BUFFER_WIDTH, BUFFER_RCP_WIDTH * 32.0, BUFFER_RCP_HEIGHT * 16.0, 1.0);
}
technique Texcoord { pass { VertexShader = FullscreenVS; PixelShader = TexcoordPS; } }
technique Position { pass { VertexShader = FullscreenVS; PixelShader = PositionPS; } }
)";

   Image texcoord = render(gpu, "Coordinates.fx", source, technique_run("Texcoord"));
   expect_every_pixel(texcoord, [](uint32_t x, uint32_t y, float rgb[3]) {
      rgb[0] = center_of(x, kWidth);
      rgb[1] = center_of(y, kHeight);
      rgb[2] = center_of(y, kHeight);
   }, kTenBit, "texcoord and SV_Position start at the top left and land on pixel centers");

   Image position = render(gpu, "Coordinates.fx", source, technique_run("Position"));
   expect_every_pixel(position, [](uint32_t x, uint32_t, float rgb[3]) {
      rgb[0] = center_of(x, kWidth);
      rgb[1] = 0.5f;
      rgb[2] = 0.5f;
   }, kTenBit, "SV_Position.x, BUFFER_RCP_WIDTH and BUFFER_RCP_HEIGHT follow the frame size");
}

void check_backbuffer(const Gpu &gpu) {
   const char *source = R"(
float4 CopyPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord);
}
float4 FetchAheadPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2Dfetch(BackBuffer, int2(position.xy) + int2(1, 2));
}
float4 FetchBehindPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2Dfetch(BackBuffer, int2(position.xy) - int2(1, 0));
}
float4 FlatPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.25, 0.25, 0.25, 1.0);
}
float4 AddToBackBufferPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) + float4(0.25, 0.25, 0.25, 0.0);
}
technique Copy { pass { VertexShader = FullscreenVS; PixelShader = CopyPS; } }
technique FetchAhead { pass { VertexShader = FullscreenVS; PixelShader = FetchAheadPS; } }
technique FetchBehind { pass { VertexShader = FullscreenVS; PixelShader = FetchBehindPS; } }
technique CopyAfterWrite
{
   pass { VertexShader = FullscreenVS; PixelShader = FlatPS; }
   pass { VertexShader = FullscreenVS; PixelShader = AddToBackBufferPS; }
}
technique AddOnce { pass { VertexShader = FullscreenVS; PixelShader = AddToBackBufferPS; } }
)";

   Image copy = render(gpu, "BackBuffer.fx", source, technique_run("Copy", 1, fill_pattern));
   expect_every_pixel(copy, fill_pattern, 0.6f / 1023.0f, "sampling the back buffer at texcoord returns it unchanged");

   // D3D returns zero for texel reads outside a texture, and effects rely on
   // it at their edges.
   Image ahead = render(gpu, "BackBuffer.fx", source, technique_run("FetchAhead", 1, fill_pattern));
   expect_every_pixel(ahead, [](uint32_t x, uint32_t y, float rgb[3]) {
      bool inside = x + 1 < kWidth && y + 2 < kHeight;

      if (inside) {
         fill_pattern(x + 1, y + 2, rgb);
      } else {
         rgb[0] = rgb[1] = rgb[2] = 0.0f;
      }
   }, 0.6f / 1023.0f, "tex2Dfetch reads whole texels and returns zero past the right and bottom edges");

   Image behind = render(gpu, "BackBuffer.fx", source, technique_run("FetchBehind", 1, fill_pattern));
   expect_every_pixel(behind, [](uint32_t x, uint32_t y, float rgb[3]) {
      if (x > 0) {
         fill_pattern(x - 1, y, rgb);
      } else {
         rgb[0] = rgb[1] = rgb[2] = 0.0f;
      }
   }, 0.6f / 1023.0f, "tex2Dfetch returns zero at negative coordinates");

   // After a pass that wrote the back buffer, the next pass reads what it wrote.
   Fill dark = [](uint32_t, uint32_t, float rgb[3]) { rgb[0] = rgb[1] = rgb[2] = 0.1f; };
   Image after_write = render(gpu, "BackBuffer.fx", source, technique_run("CopyAfterWrite", 1, dark));
   expect_pixel(after_write, 10, 10, 0.5f, 0.5f, 0.5f, kTenBit,
                "a pass reads the back buffer the pass before it wrote");

   Image once = render(gpu, "BackBuffer.fx", source, technique_run("AddOnce", 1, dark));
   expect_pixel(once, 10, 10, 0.35f, 0.35f, 0.35f, kTenBit, "control: a single pass reads the scene");
}

void check_render_targets(const Gpu &gpu) {
   const char *source = R"(
texture HalfTex { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };
sampler HalfPoint { Texture = HalfTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
texture SumTex { Width = 1; Height = 1; Format = RGBA16F; };
sampler SumPoint { Texture = SumTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
texture ClearedTex { Width = 1; Height = 1; Format = RGBA16F; };
sampler ClearedPoint { Texture = ClearedTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 HalfPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(texcoord, 0.25, 1.0);
}
float4 ShowHalfPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(HalfPoint, texcoord);
}
float4 EighthPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return 0.125;
}
float4 ShowSumPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(SumPoint, float2(0.5, 0.5));
}
float4 ShowClearedPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(ClearedPoint, float2(0.5, 0.5));
}
technique HalfSize
{
   pass { VertexShader = FullscreenVS; PixelShader = HalfPS; RenderTarget = HalfTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowHalfPS; }
}
technique Accumulate
{
   pass { VertexShader = FullscreenVS; PixelShader = EighthPS; RenderTarget = SumTex;
          BlendEnable = true; SrcBlend = ONE; DestBlend = ONE; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowSumPS; }
}
technique ClearEachFrame
{
   pass { VertexShader = FullscreenVS; PixelShader = EighthPS; RenderTarget = ClearedTex; ClearRenderTargets = true;
          BlendEnable = true; SrcBlend = ONE; DestBlend = ONE; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowClearedPS; }
}
)";

   Image half = render(gpu, "RenderTargets.fx", source, technique_run("HalfSize"));
   expect_every_pixel(half, [](uint32_t x, uint32_t y, float rgb[3]) {
      rgb[0] = center_of(x / 2, kWidth / 2);
      rgb[1] = center_of(y / 2, kHeight / 2);
      rgb[2] = 0.25f;
   }, kTenBit, "a half-size render target covers its own texcoords and the next pass reads it back");

   Image accumulated = render(gpu, "RenderTargets.fx", source, technique_run("Accumulate", 3));
   expect_pixel(accumulated, 5, 5, 0.375f, 0.375f, 0.375f, kTenBit,
                "a render target keeps its contents between frames");

   Image cleared = render(gpu, "RenderTargets.fx", source, technique_run("ClearEachFrame", 3));
   expect_pixel(cleared, 5, 5, 0.125f, 0.125f, 0.125f, kTenBit, "ClearRenderTargets clears it before every pass");
}

// A pass that samples a texture it renders to reads zero, as on Direct3D 11,
// where ReShade reports error X3020 and still runs it. The control copies the
// texture first, so the same accumulation reads what the last frame left.
void check_render_target_reads(const Gpu &gpu) {
   const char *source = R"(
texture TrailTex { Width = 1; Height = 1; Format = RGBA16F; };
sampler TrailPoint { Texture = TrailTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
texture CopyTex { Width = 1; Height = 1; Format = RGBA16F; };
sampler CopyPoint { Texture = CopyTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 AddToOwnPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(TrailPoint, float2(0.5, 0.5)) + 0.25;
}
float4 CopyTrailPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(TrailPoint, float2(0.5, 0.5));
}
float4 AddToCopyPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(CopyPoint, float2(0.5, 0.5)) + 0.25;
}
float4 ShowTrailPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(TrailPoint, float2(0.5, 0.5));
}
technique ReadOwnTarget
{
   pass { VertexShader = FullscreenVS; PixelShader = AddToOwnPS; RenderTarget = TrailTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowTrailPS; }
}
technique ReadCopy
{
   pass { VertexShader = FullscreenVS; PixelShader = CopyTrailPS; RenderTarget = CopyTex; }
   pass { VertexShader = FullscreenVS; PixelShader = AddToCopyPS; RenderTarget = TrailTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowTrailPS; }
}
)";

   Image own = render(gpu, "RenderTargetReads.fx", source, technique_run("ReadOwnTarget", 3));
   expect_pixel(own, 5, 5, 0.25f, 0.25f, 0.25f, kTenBit,
                "a pass reading the texture it renders to reads zero, every frame");

   Image copied = render(gpu, "RenderTargetReads.fx", source, technique_run("ReadCopy", 3));
   expect_pixel(copied, 5, 5, 0.75f, 0.75f, 0.75f, kTenBit,
                "control: read through a copy, three frames add up to 0.75");
}

void check_blending(const Gpu &gpu) {
   const char *source = R"(
float4 QuarterPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.25, 0.125, 0.0625, 1.0);
}
float4 TranslucentPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(1.0, 0.0, 0.5, 0.25);
}
float4 MixedPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.25, 0.75, 0.5, 1.0);
}
float4 WhitePS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return 1.0;
}
technique Replace { pass { VertexShader = FullscreenVS; PixelShader = QuarterPS; } }
technique Additive
{
   pass { VertexShader = FullscreenVS; PixelShader = QuarterPS; BlendEnable = true; SrcBlend = ONE; DestBlend = ONE; }
}
technique AlphaOver
{
   pass { VertexShader = FullscreenVS; PixelShader = TranslucentPS;
          BlendEnable = true; SrcBlend = SRCALPHA; DestBlend = INVSRCALPHA; }
}
technique ReverseSubtract
{
   pass { VertexShader = FullscreenVS; PixelShader = QuarterPS;
          BlendEnable = true; BlendOp = REVSUBTRACT; SrcBlend = ONE; DestBlend = ONE; }
}
technique Minimum { pass { VertexShader = FullscreenVS; PixelShader = MixedPS; BlendEnable = true; BlendOp = MIN; } }
technique RedOnly { pass { VertexShader = FullscreenVS; PixelShader = WhitePS; RenderTargetWriteMask = 1; } }
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "Blending.fx", source, technique_run(technique));
   };

   expect_pixel(rendered("Replace"), 7, 7, 0.25f, 0.125f, 0.0625f, kTenBit,
                "control: without blending a pass replaces the back buffer");
   expect_pixel(rendered("Additive"), 7, 7, 0.75f, 0.625f, 0.5625f, kTenBit,
                "SrcBlend = ONE, DestBlend = ONE adds to the back buffer");
   expect_pixel(rendered("AlphaOver"), 7, 7, 0.625f, 0.375f, 0.5f, kTenBit,
                "SRCALPHA and INVSRCALPHA mix by the pass's alpha");
   expect_pixel(rendered("ReverseSubtract"), 7, 7, 0.25f, 0.375f, 0.4375f, kTenBit,
                "REVSUBTRACT takes the pass's color from the back buffer");
   expect_pixel(rendered("Minimum"), 7, 7, 0.25f, 0.5f, 0.5f, kTenBit,
                "MIN keeps the smaller of each channel");
   expect_pixel(rendered("RedOnly"), 7, 7, 1.0f, 0.5f, 0.5f, kTenBit,
                "RenderTargetWriteMask = 1 writes red only");
}

void check_samplers(const Gpu &gpu) {
   const char *source = R"(
texture RampTex { Width = 4; Height = 1; Format = RGBA16F; };
sampler RampClamp { Texture = RampTex; AddressU = CLAMP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler RampWrap { Texture = RampTex; AddressU = WRAP; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler RampMirror { Texture = RampTex; AddressU = MIRROR; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler RampLinear { Texture = RampTex; };

float4 RampPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return position.x / 4.0;
}
float4 AddressPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float2 outside = float2(1.3, 0.5);
   return float4(tex2D(RampClamp, outside).x, tex2D(RampWrap, outside).x, tex2D(RampMirror, outside).x, 1.0);
}
float4 FilterPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float2 between = float2(0.3, 0.5);
   return float4(tex2D(RampLinear, between).x, tex2D(RampClamp, between).x, tex2Dfetch(RampClamp, int2(2, 0)).x, 1.0);
}
float4 SizePS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   int2 size = tex2Dsize(RampClamp);
   return float4(size.x / 8.0, size.y / 8.0, 0.0, 1.0);
}
technique AddressModes
{
   pass { VertexShader = FullscreenVS; PixelShader = RampPS; RenderTarget = RampTex; }
   pass { VertexShader = FullscreenVS; PixelShader = AddressPS; }
}
technique Filtering
{
   pass { VertexShader = FullscreenVS; PixelShader = RampPS; RenderTarget = RampTex; }
   pass { VertexShader = FullscreenVS; PixelShader = FilterPS; }
}
technique TextureSize { pass { VertexShader = FullscreenVS; PixelShader = SizePS; } }
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "Samplers.fx", source, technique_run(technique));
   };

   // The ramp's texels hold 0.125, 0.375, 0.625 and 0.875. At u = 1.3 CLAMP
   // reads the last, WRAP reads u = 0.3 and MIRROR reads u = 0.7.
   expect_pixel(rendered("AddressModes"), 3, 3, 0.875f, 0.375f, 0.625f, kTenBit,
                "CLAMP, WRAP and MIRROR address a coordinate past the edge as D3D does");

   // Hardware filtering keeps 8 bits of the texel fraction.
   expect_pixel(rendered("Filtering"), 3, 3, 0.3f, 0.375f, 0.625f, kTenBit + 0.002f,
                "samplers filter linearly by default, POINT picks the nearest texel, tex2Dfetch ignores both");
   expect_pixel(rendered("TextureSize"), 3, 3, 0.5f, 0.125f, 0.0f, kTenBit,
                "tex2Dsize reports the texture's width and height");
}

// As in ReShade, the first stencil pass of each technique run clears the
// stencil, and passes smaller than the back buffer run without it. ReShade 5.0
// and later also never applies a pass's StencilRef, so every pass writes and
// tests reference 0 (ADR 0040). Real ReShade 6.8.0 drew the StencilEqual
// technique below on the whole frame, not on the pass-0 half.
void check_stencil(const Gpu &gpu) {
   const char *source = R"(
texture HalfTex { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };
sampler HalfPoint { Texture = HalfTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 LeftQuarterPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   if (texcoord.x > 0.5)
      discard;

   return float4(0.25, 0.25, 0.25, 1.0);
}
float4 ThreeQuartersPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.75, 0.75, 0.75, 1.0);
}
float4 WhitePS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return 1.0;
}
float4 ShowHalfPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(HalfPoint, texcoord);
}
technique StencilEqual
{
   pass { VertexShader = FullscreenVS; PixelShader = LeftQuarterPS;
          StencilEnable = true; StencilPass = REPLACE; StencilRef = 1; }
   pass { VertexShader = FullscreenVS; PixelShader = WhitePS;
          StencilEnable = true; StencilFunc = EQUAL; StencilRef = 1; }
}
technique StencilNotEqual
{
   pass { VertexShader = FullscreenVS; PixelShader = LeftQuarterPS;
          StencilEnable = true; StencilPass = REPLACE; StencilRef = 1; }
   pass { VertexShader = FullscreenVS; PixelShader = WhitePS;
          StencilEnable = true; StencilFunc = NOTEQUAL; StencilRef = 1; }
}
uniform int FrameCount < source = "framecount"; >;
float4 FrameMarkPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float mark = FrameCount >= 1 ? 0.75 : 0.25;

   return float4(mark, mark, mark, 1.0);
}
technique StencilPerRun
{
   pass { VertexShader = FullscreenVS; PixelShader = FrameMarkPS;
          StencilEnable = true; StencilFunc = EQUAL; StencilPass = INCRSAT; }
}
technique StencilSmallTarget
{
   pass { VertexShader = FullscreenVS; PixelShader = ThreeQuartersPS; RenderTarget = HalfTex;
          StencilEnable = true; StencilFunc = NEVER; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowHalfPS; }
}
)";

   auto rendered = [&gpu, source](const char *technique, unsigned frames) {
      return render(gpu, "Stencil.fx", source, technique_run(technique, frames));
   };

   Image equal = rendered("StencilEqual", 1);
   expect_pixel(equal, 8, 8, 1.0f, 1.0f, 1.0f, kTenBit,
                "StencilFunc = EQUAL tests reference 0, which the cleared stencil holds");
   expect_pixel(equal, 56, 8, 1.0f, 1.0f, 1.0f, kTenBit,
                "StencilRef = 1 is ignored, so EQUAL also draws where a pass discarded");

   Image not_equal = rendered("StencilNotEqual", 1);
   expect_pixel(not_equal, 8, 8, 0.25f, 0.25f, 0.25f, kTenBit,
                "NOTEQUAL against reference 0 skips where the stencil is 0");
   expect_pixel(not_equal, 56, 8, 0.5f, 0.5f, 0.5f, kTenBit, "and so leaves the discarded half as it was");

   // A stencil kept from the frame before would hold 1 at the second frame's
   // first pass, whatever a new stencil texture starts with, so EQUAL against 0
   // would not draw and the frame would stay grey.
   expect_pixel(rendered("StencilPerRun", 1), 8, 8, 0.25f, 0.25f, 0.25f, kTenBit,
                "control: the first run's stencil pass draws");
   expect_pixel(rendered("StencilPerRun", 2), 8, 8, 0.75f, 0.75f, 0.75f, kTenBit,
                "the stencil is cleared at the first stencil pass of every technique run");
   expect_pixel(rendered("StencilSmallTarget", 1), 8, 8, 0.75f, 0.75f, 0.75f, kTenBit,
                "a stencil pass smaller than the back buffer runs without the stencil");
}

void check_srgb(const Gpu &gpu) {
   const char *source = R"(
texture ByteTex { Width = 1; Height = 1; Format = RGBA8; };
sampler ByteRaw { Texture = ByteTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler ByteDecoded { Texture = ByteTex; SRGBTexture = true; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 HalfGreyPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.5, 0.5, 0.5, 1.0);
}
float4 ShowBytePS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2D(ByteRaw, float2(0.5, 0.5)).x, tex2D(ByteDecoded, float2(0.5, 0.5)).x, 0.0, 1.0);
}
technique SrgbWrite
{
   pass { VertexShader = FullscreenVS; PixelShader = HalfGreyPS; RenderTarget = ByteTex; SRGBWriteEnable = true; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowBytePS; }
}
technique LinearWrite
{
   pass { VertexShader = FullscreenVS; PixelShader = HalfGreyPS; RenderTarget = ByteTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowBytePS; }
}
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "Srgb.fx", source, technique_run(technique));
   };

   // 0.5 encodes to 0.7354 in sRGB, and 0.5 stored as it is decodes to
   // 0.2158, both within what the texture's 8 bits keep.
   expect_pixel(rendered("SrgbWrite"), 3, 3, 0.7354f, 0.5f, 0.0f, 0.006f,
                "SRGBWriteEnable encodes on write and SRGBTexture decodes on read");
   expect_pixel(rendered("LinearWrite"), 3, 3, 0.5f, 0.2158f, 0.0f, 0.006f,
                "control: without SRGBWriteEnable the value is stored as it is");
}

void check_srgb_backbuffer(const Gpu &gpu) {
   const char *source = R"(
sampler BackBufferDecoded { Texture = BackBufferTex; SRGBTexture = true; };

float4 HalfGreyPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.5, 0.5, 0.5, 1.0);
}
float4 DecodedPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBufferDecoded, texcoord);
}
float4 RawPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord);
}
technique WriteEncoded { pass { VertexShader = FullscreenVS; PixelShader = HalfGreyPS; SRGBWriteEnable = true; } }
technique WritePlain { pass { VertexShader = FullscreenVS; PixelShader = HalfGreyPS; } }
technique ReadDecoded { pass { VertexShader = FullscreenVS; PixelShader = DecodedPS; } }
technique ReadRaw { pass { VertexShader = FullscreenVS; PixelShader = RawPS; } }
technique RoundTrip { pass { VertexShader = FullscreenVS; PixelShader = DecodedPS; SRGBWriteEnable = true; } }
)";

   auto rendered = [&gpu, source](const char *technique, MTLPixelFormat format) {
      Run run = technique_run(technique);
      run.format = format;

      return render(gpu, "SrgbBackBuffer.fx", source, run);
   };

   // The 8-bit frame is the format ReShade offers an sRGB view of. 0.5 encodes to
   // 0.7354, and a back buffer holding 0.5 decodes to 0.2158, within an 8-bit step.
   const MTLPixelFormat bgra8 = MTLPixelFormatBGRA8Unorm;
   const float eight_bit = 0.006f;

   expect_pixel(rendered("WriteEncoded", bgra8), 3, 3, 0.7354f, 0.7354f, 0.7354f, eight_bit,
                "SRGBWriteEnable on a back buffer pass encodes the written color");
   expect_pixel(rendered("WritePlain", bgra8), 3, 3, 0.5f, 0.5f, 0.5f, eight_bit,
                "control: a back buffer pass without SRGBWriteEnable stores the color as it is");
   expect_pixel(rendered("ReadDecoded", bgra8), 3, 3, 0.2158f, 0.2158f, 0.2158f, eight_bit,
                "SRGBTexture on the back buffer sampler decodes what it reads");
   expect_pixel(rendered("ReadRaw", bgra8), 3, 3, 0.5f, 0.5f, 0.5f, eight_bit,
                "control: a back buffer sampler without SRGBTexture reads the bytes as they are");
   expect_pixel(rendered("RoundTrip", bgra8), 3, 3, 0.5f, 0.5f, 0.5f, eight_bit,
                "decoding on read and encoding on write leaves the frame as it was");

   // 10-bit RGB has no sRGB variant, so ReShade writes and reads it as it is.
   expect_pixel(rendered("WriteEncoded", MTLPixelFormatRGB10A2Unorm), 3, 3, 0.5f, 0.5f, 0.5f, kTenBit,
                "a frame format without an sRGB variant ignores SRGBWriteEnable");
   expect_pixel(rendered("ReadDecoded", MTLPixelFormatRGB10A2Unorm), 3, 3, 0.5f, 0.5f, 0.5f, kTenBit,
                "a frame format without an sRGB variant ignores SRGBTexture");
}

void check_out_parameters(const Gpu &gpu) {
   const char *source = R"(
void MaybeWrite(float threshold, float coord, out float flag, out float3 color)
{
   if (coord < threshold) {
      flag = 1.0;
      color = float3(0.25, 0.5, 0.75);
   }
}
void AlwaysWrite(float coord, out float flag, out float3 color)
{
   flag = 1.0;
   color = float3(0.25, 0.5, 0.75);
}
float4 UnwrittenPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float flag;
   float3 color;
   MaybeWrite(0.5, texcoord.x, flag, color);
   return float4(flag, color.y, flag * 0.5, 1.0);
}
float4 WrittenPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float flag;
   float3 color;
   AlwaysWrite(texcoord.x, flag, color);
   return float4(flag, color.y, flag * 0.5, 1.0);
}
technique Unwritten { pass { VertexShader = FullscreenVS; PixelShader = UnwrittenPS; } }
technique Written { pass { VertexShader = FullscreenVS; PixelShader = WrittenPS; } }
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "OutParameters.fx", source, technique_run(technique));
   };

   // The left half writes the out parameters and the right half leaves them alone. A
   // Direct3D build reads an unwritten out parameter as zero, as ReShade does, where SPIR-V
   // leaves it undefined and qUINT-style ray marchers (NGLighting) came out half as bright.
   Image unwritten = rendered("Unwritten");
   expect_pixel(unwritten, 3, 3, 1.0f, 0.5f, 0.5f, kTenBit, "control: a function that writes its out parameters returns them");
   expect_pixel(unwritten, kWidth - 4, 3, 0.0f, 0.0f, 0.0f, kTenBit, "an out parameter a function leaves unwritten reads as zero");
   expect_pixel(rendered("Written"), kWidth - 4, 3, 1.0f, 0.5f, 0.5f, kTenBit,
                "control: the same call that always writes reads its values on the right half too");
}

void check_render_target_slots(const Gpu &gpu) {
   const char *source = R"(
texture Stored { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler StoredSampler { Texture = Stored; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 StorePS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(0.25, 0.25, 0.25, 1.0);
}
float4 AddPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2D(StoredSampler, texcoord).rgb + 0.5, 1.0);
}
float4 ShowPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2D(StoredSampler, texcoord).rgb, 1.0);
}
technique SecondSlotOnly
{
   pass { VertexShader = FullscreenVS; PixelShader = StorePS; RenderTarget = Stored; }
   pass { VertexShader = FullscreenVS; PixelShader = AddPS; RenderTarget1 = Stored; }
}
technique FirstSlot
{
   pass { VertexShader = FullscreenVS; PixelShader = StorePS; RenderTarget = Stored; }
   pass { VertexShader = FullscreenVS; PixelShader = AddPS; RenderTarget = Stored; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowPS; }
}
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "RenderTargetSlots.fx", source, technique_run(technique));
   };

   // ReShade binds render targets from slot 0 up to the first empty one, so a pass that only
   // names slot 1 draws to the back buffer and reads Stored as it is: 0.25 + 0.5. The
   // control renders to Stored while sampling it, which Direct3D 11 reads as zero.
   expect_pixel(rendered("SecondSlotOnly"), 3, 3, 0.75f, 0.75f, 0.75f, kTenBit,
                "a texture named only in render target slot 1 is read as itself, and the pass draws to the back buffer");
   expect_pixel(rendered("FirstSlot"), 3, 3, 0.5f, 0.5f, 0.5f, kTenBit,
                "control: a texture the pass renders to through slot 0 reads as zero in that pass");
}

void check_mipmaps(const Gpu &gpu) {
   const char *source = R"(
texture MipTex { Width = 4; Height = 4; MipLevels = 3; Format = RGBA16F; };
sampler MipPoint { Texture = MipTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 ColumnsPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return position.x / 4.0;
}
float4 ShowMipsPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2Dlod(MipPoint, float4(0.5, 0.5, 0.0, 2.0)).x, tex2Dlod(MipPoint, float4(0.2, 0.5, 0.0, 1.0)).x,
                 tex2Dlod(MipPoint, float4(0.8, 0.5, 0.0, 1.0)).x, 1.0);
}
technique Mipmaps
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowMipsPS; }
}
technique NoMipmaps
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; GenerateMipMaps = false; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowMipsPS; }
}
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "Mipmaps.fx", source, technique_run(technique));
   };

   // Columns hold 0.125, 0.375, 0.625 and 0.875; level 1 averages them in
   // pairs and level 2 averages all four.
   expect_pixel(rendered("Mipmaps"), 3, 3, 0.5f, 0.25f, 0.75f, kTenBit,
                "a pass into a texture with MipLevels regenerates its mipmaps");
   expect_pixel(rendered("NoMipmaps"), 3, 3, 0.0f, 0.0f, 0.0f, kTenBit,
                "control: GenerateMipMaps = false leaves the smaller levels as they were");
}

// D3D adds a sampler's MipLODBias to the level of detail whether the shader
// gives it or derivatives do, before MinLOD and MaxLOD clamp it (D3D11.3
// functional spec, 7.18.11), and ReShade passes the bias into the sampler.
void check_lod_bias(const Gpu &gpu) {
   const char *source = R"(
texture MipTex { Width = 4; Height = 4; MipLevels = 3; Format = RGBA16F; };
sampler MipPoint { Texture = MipTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler MipTiled { Texture = MipTex; AddressU = WRAP; AddressV = WRAP;
                   MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler MipBiasOne { Texture = MipTex; MipLODBias = 1.0; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };
sampler MipBiasTwo { Texture = MipTex; MipLODBias = 2.0; AddressU = WRAP; AddressV = WRAP;
                     MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

float4 ColumnsPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return position.x / 4.0;
}
float4 ExplicitBiasPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2Dlod(MipBiasOne, float4(0.2, 0.5, 0.0, 0.0)).x, tex2Dlod(MipBiasOne, float4(0.2, 0.5, 0.0, 1.0)).x,
                 tex2Dgrad(MipBiasTwo, float2(0.2, 0.5), float2(0.25, 0.0), float2(0.0, 0.25)).x, 1.0);
}
float4 ExplicitPlainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2Dlod(MipPoint, float4(0.2, 0.5, 0.0, 0.0)).x, tex2Dlod(MipPoint, float4(0.2, 0.5, 0.0, 1.0)).x,
                 tex2Dgrad(MipTiled, float2(0.2, 0.5), float2(0.25, 0.0), float2(0.0, 0.25)).x, 1.0);
}
float SampleAt(sampler source, float lod)
{
   return tex2Dlod(source, float4(0.2, 0.5, 0.0, lod)).x;
}
float4 ThroughFunctionPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(SampleAt(MipBiasOne, 0.0), SampleAt(MipBiasOne, 1.0), 0.0, 1.0);
}
float4 MixedBiasesPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(SampleAt(MipBiasOne, 0.0), SampleAt(MipPoint, 0.0), 0.0, 1.0);
}
float4 ImplicitPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   // One texel of the top level per pixel on both axes, so level 0 unbiased.
   float2 tiled = texcoord * float2(16.0, 8.0);
   return float4(tex2D(MipBiasTwo, tiled).x, tex2D(MipTiled, tiled).x, 0.0, 1.0);
}
technique ExplicitBias
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ExplicitBiasPS; }
}
technique ExplicitPlain
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ExplicitPlainPS; }
}
technique Implicit
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ImplicitPS; }
}
technique ThroughFunction
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; }
   pass { VertexShader = FullscreenVS; PixelShader = ThroughFunctionPS; }
}
technique MixedBiases
{
   pass { VertexShader = FullscreenVS; PixelShader = ColumnsPS; RenderTarget = MipTex; }
   pass { VertexShader = FullscreenVS; PixelShader = MixedBiasesPS; }
}
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "LodBias.fx", source, technique_run(technique));
   };

   // Level 0 holds 0.125 at u = 0.2, level 1 holds 0.25 there and level 2
   // holds 0.5 everywhere.
   expect_pixel(rendered("ExplicitBias"), 3, 3, 0.25f, 0.5f, 0.5f, kTenBit,
                "MipLODBias raises the level tex2Dlod and tex2Dgrad read");
   expect_pixel(rendered("ExplicitPlain"), 3, 3, 0.125f, 0.25f, 0.125f, kTenBit,
                "control: the same reads without a bias");

   // Pixel 1 of the top level holds 0.375.
   expect_pixel(rendered("Implicit"), 1, 1, 0.5f, 0.375f, 0.0f, kTenBit,
                "MipLODBias raises the level tex2D picks from derivatives");
   expect_pixel(rendered("ThroughFunction"), 3, 3, 0.25f, 0.5f, 0.0f, kTenBit,
                "a biased sampler passed to a function keeps its bias");

   // One function sampling through samplers with different biases would need
   // a copy per bias. It keeps none, and the compiler says so.
   std::string messages = compile_effect(gpu, "LodBias.fx", source, false).errors;
   size_t first = messages.find("MipLODBias");
   size_t line_start = first == std::string::npos ? 0 : messages.rfind('\n', first);
   line_start = line_start == std::string::npos ? 0 : line_start + 1;
   size_t line_end = first == std::string::npos ? line_start : messages.find('\n', first);
   std::string line = messages.substr(line_start, line_end - line_start);
   bool names_mixed = line.find("MixedBiasesPS") != std::string::npos;
   bool only_once = first != std::string::npos && messages.find("MipLODBias", first + 1) == std::string::npos;

   printf("  compiler: %s\n", line.c_str());
   check(names_mixed && only_once, "a function given samplers with different biases is reported, and only that one");
}

void check_depth(const Gpu &gpu) {
   const char *source = R"(
float4 DepthPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2D(DepthBuffer, texcoord).x, 0.0, 0.0, 1.0);
}
technique Depth { pass { VertexShader = FullscreenVS; PixelShader = DepthPS; } }
)";

   Image depth = render(gpu, "Depth.fx", source, technique_run("Depth"));
   expect_every_pixel(depth, [](uint32_t, uint32_t y, float rgb[3]) {
      rgb[0] = depth_at_row(y);
      rgb[1] = rgb[2] = 0.0f;
   }, kTenBit, "the DEPTH texture reads the raw depth, top row first");

   Run without_depth = technique_run("Depth");
   without_depth.with_depth = false;
   expect_pixel(render(gpu, "Depth.fx", source, without_depth), 3, 3, 0.0f, 0.0f, 0.0f, kTenBit,
                "without depth the DEPTH texture reads zero");
}

void check_compute(const Gpu &gpu) {
   const char *source = R"(
texture StoredTex { Width = 8; Height = 1; Format = RGBA16F; };
storage2D StoredWrite { Texture = StoredTex; };
sampler StoredRead { Texture = StoredTex; MagFilter = POINT; MinFilter = POINT; MipFilter = POINT; };

void StoreCS(uint3 id : SV_DispatchThreadID)
{
   tex2Dstore(StoredWrite, id.xy, float4(id.x / 8.0, 0.0, 0.0, 1.0));
}
float4 ShowStoredPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return float4(tex2Dfetch(StoredRead, int2(5, 0)).x, tex2Dfetch(StoredRead, int2(0, 0)).x + 0.25,
                 tex2Dfetch(StoredRead, int2(7, 0)).x, 1.0);
}
technique Compute
{
   pass { ComputeShader = StoreCS<4, 1>; DispatchSizeX = 2; DispatchSizeY = 1; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowStoredPS; }
}
technique HalfDispatch
{
   pass { ComputeShader = StoreCS<4, 1>; DispatchSizeX = 1; DispatchSizeY = 1; }
   pass { VertexShader = FullscreenVS; PixelShader = ShowStoredPS; }
}
)";

   auto rendered = [&gpu, source](const char *technique) {
      return render(gpu, "Compute.fx", source, technique_run(technique));
   };

   expect_pixel(rendered("Compute"), 3, 3, 0.625f, 0.25f, 0.875f, kTenBit,
                "a compute pass stores one texel per thread across every group");
   expect_pixel(rendered("HalfDispatch"), 3, 3, 0.0f, 0.25f, 0.0f, kTenBit,
                "control: one group of four leaves the upper texels untouched");
}

// Groups of four pixels across the first row each show three uniform values.
const char *kUniformSource = R"(
uniform float3 Color3 = float3(0.125, 0.25, 0.375);
uniform float Single = 0.5;
uniform float2 Pair = float2(0.625, 0.75);
uniform float3x3 Matrix3 = float3x3(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0);
uniform float4x4 Matrix4 = float4x4(0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0,
                                    8.0, 9.0, 10.0, 11.0, 12.0, 13.0, 14.0, 15.0);
uniform int Count = 3;
uniform bool Flag = true;
uniform float Weights[3] = { 0.125, 0.25, 0.375 };
uniform float Tail = 0.875;

float4 UniformsPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   int group = int(position.x) / 4;
   float3 value = 0.0;

   if (group == 0)
      value = Color3;
   else if (group == 1)
      value = float3(Single, Pair);
   else if (group == 2)
      value = Matrix3[1] / 16.0;
   else if (group == 3)
      value = Matrix3[2] / 16.0;
   else if (group == 4)
      value = float3(Matrix4[1][2], Matrix4[2][1], Matrix4[3][3]) / 16.0;
   else if (group == 5)
      value = float3(Count / 8.0, Flag ? 1.0 : 0.0, Tail);
   else if (group == 6)
      value = float3(Weights[0], Weights[1], Weights[2]);
   else if (group == 7)
      value = mul(float4(0.0, 1.0, 0.0, 0.0), Matrix4).xyz / 16.0;
   else if (group == 8)
      value = mul(Matrix4, float4(0.0, 1.0, 0.0, 0.0)).xyz / 16.0;

   return float4(value, 1.0);
}
technique Uniforms { pass { VertexShader = FullscreenVS; PixelShader = UniformsPS; } }
)";

struct UniformGroup {
   float rgb[3];
   const char *what;
};

void expect_uniform_groups(const Image &image, const std::vector<UniformGroup> &groups, const std::string &mode) {
   for (size_t group = 0; group < groups.size(); group++) {
      const UniformGroup &expected = groups[group];
      expect_pixel(image, static_cast<uint32_t>(group * 4 + 1), 0, expected.rgb[0], expected.rgb[1], expected.rgb[2],
                   kTenBit, mode + ": " + expected.what);
   }
}

size_t variable_named(const PSFXUniformStore &store, const std::string &name) {
   for (size_t index = 0; index < store.variables().size(); index++) {
      if (store.variables()[index].info.name == name) {
         return index;
      }
   }

   return SIZE_MAX;
}

// A 2x2 uncompressed 32-bit TGA stored top row first: red and green over
// blue and white.
void write_pattern_tga(const fs::path &path) {
   const uint8_t header[18] = {0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 2, 0, 32, 0x28};
   const uint8_t bgra[16] = {0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 255, 255, 255, 255};
   std::error_code error;

   fs::create_directories(path.parent_path(), error);

   std::ofstream file(path, std::ios::binary | std::ios::trunc);
   file.write(reinterpret_cast<const char *>(header), sizeof(header));
   file.write(reinterpret_cast<const char *>(bgra), sizeof(bgra));
}

// ReShade on Windows reads a texture's source as a Windows path, so effects
// may name a subfolder with a backslash as well as a forward slash.
void check_texture_sources(const Gpu &gpu) {
   write_pattern_tga(gpu.scratch / "Textures" / "Pattern.tga");

   const char *source = R"(
texture ForwardTex < source = "Textures/Pattern.tga"; > { Width = 2; Height = 2; Format = RGBA8; };
texture BackslashTex < source = "Textures\\Pattern.tga"; > { Width = 2; Height = 2; Format = RGBA8; };
sampler Forward { Texture = ForwardTex; MagFilter = POINT; MinFilter = POINT; };
sampler Backslash { Texture = BackslashTex; MagFilter = POINT; MinFilter = POINT; };
float4 ForwardPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(Forward, texcoord);
}
float4 BackslashPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(Backslash, texcoord);
}
technique ForwardSlash { pass { VertexShader = FullscreenVS; PixelShader = ForwardPS; } }
technique BackslashPath { pass { VertexShader = FullscreenVS; PixelShader = BackslashPS; } }
)";

   for (const char *technique : {"ForwardSlash", "BackslashPath"}) {
      Image image = render(gpu, "TextureSources.fx", source, technique_run(technique));
      std::string name = std::string("texture source, ") + technique;
      uint32_t left = kWidth / 4;
      uint32_t right = kWidth * 3 / 4;
      uint32_t top = kHeight / 4;
      uint32_t bottom = kHeight * 3 / 4;

      expect_pixel(image, left, top, 1.0f, 0.0f, 0.0f, kTenBit, name + ": top left is red");
      expect_pixel(image, right, top, 0.0f, 1.0f, 0.0f, kTenBit, name + ": top right is green");
      expect_pixel(image, left, bottom, 0.0f, 0.0f, 1.0f, kTenBit, name + ": bottom left is blue");
      expect_pixel(image, right, bottom, 1.0f, 1.0f, 1.0f, kTenBit, name + ": bottom right is white");
   }
}

void check_uniforms(const Gpu &gpu) {
   std::vector<UniformGroup> initial = {
      {{0.125f, 0.25f, 0.375f}, "a float3 keeps its three values"},
      {{0.5f, 0.625f, 0.75f}, "a float and a float2 after it pack into the next 16 bytes"},
      {{0.25f, 0.3125f, 0.375f}, "float3x3 row 1 from a row-major initializer"},
      {{0.4375f, 0.5f, 0.5625f}, "float3x3 row 2"},
      {{0.375f, 0.5625f, 0.9375f}, "float4x4 elements [1][2], [2][1] and [3][3]"},
      {{0.375f, 1.0f, 0.875f}, "an int, a bool and a float after an array"},
      {{0.125f, 0.25f, 0.375f}, "array elements each take 16 bytes"},
      {{0.25f, 0.3125f, 0.375f}, "mul(row vector, matrix) picks a row"},
      {{0.0625f, 0.3125f, 0.5625f}, "mul(matrix, column vector) picks a column"},
   };

   expect_uniform_groups(render(gpu, "Uniforms.fx", kUniformSource, technique_run("Uniforms")), initial, "uniforms");

   Run performance = technique_run("Uniforms");
   performance.performance_mode = true;
   expect_uniform_groups(render(gpu, "Uniforms.fx", kUniformSource, performance), initial, "Performance Mode");

   // Values a preset or a slider sets reach the shader in the same layout.
   Run edited = technique_run("Uniforms");
   edited.edit = [](PSFXUniformStore &store) {
      float single = 0.25f;
      float reversed[16] = {};

      for (int index = 0; index < 16; index++) {
         reversed[index] = static_cast<float>(15 - index);
      }

      store.set_floats(variable_named(store, "Single"), &single, 1);
      store.set_floats(variable_named(store, "Matrix4"), reversed, 16);
   };

   Image changed = render(gpu, "Uniforms.fx", kUniformSource, edited);
   expect_pixel(changed, 5, 0, 0.25f, 0.625f, 0.75f, kTenBit, "a changed float reaches the shader");
   expect_pixel(changed, 17, 0, 0.5625f, 0.375f, 0.0f, kTenBit, "a changed float4x4 keeps its row order");
}

// Groups of four pixels across the first row each count the iterations of one
// loop: the low ten bits in red, the next ten in green.
const char *kLoopSource = R"(
uniform int Huge = 100000;
uniform int Count = 100;

float3 Encode(uint count)
{
   return float3((count % 1024u) / 1023.0, (count / 1024u) / 1023.0, 0.0);
}

uint CountInHelper()
{
   uint count = 0u;

   for (int i = 0; i < Huge; i++)
      count++;

   return count;
}

float4 LoopsPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   int group = int(position.x) / 4;
   uint count = 0u;

   if (group == 0)
   {
      for (int i = 0; i < Huge; i++)
         count++;
   }
   else if (group == 1)
   {
      while (Huge > 0)
         count++;
   }
   else if (group == 2)
   {
      for (;;)
         count++;
   }
   else if (group == 3)
   {
      do
         count++;
      while (Huge > 0);
   }
   else if (group == 4)
   {
      for (int i = 0; i < Count; i++)
         count++;
   }
   else if (group == 5)
   {
      for (int i = 0; i < 200; i++)
         for (int j = 0; j < 200; j++)
            count++;
   }
   else if (group == 6)
   {
      for (int i = 0; i < Huge; i++)
      {
         if (i % 2 == 0)
            continue;

         count++;
      }
   }
   else if (group == 7)
   {
      for (;;)
      {
         count++;

         if (count >= 300u)
            break;
      }
   }
   else if (group == 8)
   {
      for (int i = 0; i < 2; i++)
         count += CountInHelper();
   }
   else if (group == 9)
   {
      [unroll]
      for (int i = 0; i < 8; i++)
         count++;
   }

   return float4(Encode(count), 1.0);
}
technique Loops { pass { VertexShader = FullscreenVS; PixelShader = LoopsPS; } }
)";

void expect_loop_count(const Image &image, uint32_t group, uint32_t count, const std::string &what) {
   float low = static_cast<float>(count % 1024) / 1023.0f;
   float high = static_cast<float>(count / 1024) / 1023.0f;
   expect_pixel(image, group * 4 + 1, 0, low, high, 0.0f, 0.4f / 1023.0f,
                what + " (" + std::to_string(count) + " iterations)");
}

// A loop whose count comes from data, such as qUINT MXAO's Auto sample count
// near the camera, ends after 16384 iterations instead of hanging the game
// (ADR 0066). Loops that stay under the cap run as written.
void check_loop_guard(const Gpu &gpu) {
   Image capped = render(gpu, "Loops.fx", kLoopSource, technique_run("Loops"));
   expect_loop_count(capped, 0, 16384, "a for loop over a uniform count of 100000 ends at the cap");
   expect_loop_count(capped, 1, 16384, "a while loop whose condition stays true ends at the cap");
   expect_loop_count(capped, 2, 16384, "a for loop without a condition ends at the cap");
   expect_loop_count(capped, 3, 16384, "a do loop whose condition stays true ends at the cap");
   expect_loop_count(capped, 6, 8192, "iterations left with continue count toward the cap");
   expect_loop_count(capped, 8, 32768, "a function's loop starts its count again on each call");
   expect_loop_count(capped, 4, 100, "control: a loop over a uniform count of 100 runs 100 times");
   expect_loop_count(capped, 5, 40000, "control: nested loops each under the cap run past it together");
   expect_loop_count(capped, 7, 300, "control: a loop left with break runs until the break");
   expect_loop_count(capped, 9, 8, "control: an unrolled loop runs as written");

   Run under = technique_run("Loops");
   under.edit = [](PSFXUniformStore &store) {
      int32_t huge = 5000;
      store.set_ints(variable_named(store, "Huge"), &huge, 1);
   };

   Image uncapped = render(gpu, "Loops.fx", kLoopSource, under);
   expect_loop_count(uncapped, 0, 5000, "control: a uniform count of 5000 is under the cap");
   expect_loop_count(uncapped, 6, 2500, "control: half of 5000 iterations pass the continue");
   expect_loop_count(uncapped, 8, 10000, "control: two calls of a 5000 iteration loop");
}

}  // namespace

int main() {
   @autoreleasepool {
      Gpu gpu;
      gpu.device = MTLCreateSystemDefaultDevice();
      gpu.queue = [gpu.device newCommandQueue];
      gpu.scratch = fs::temp_directory_path() / ("ps_fx_semantics_" + std::to_string(getpid()));

      std::error_code error;
      fs::create_directories(gpu.scratch, error);

      if (gpu.device == nil || gpu.queue == nil) {
         fprintf(stderr, "no Metal device\n");

         return 2;
      }

      check_coordinates(gpu);
      check_backbuffer(gpu);
      check_render_targets(gpu);
      check_render_target_reads(gpu);
      check_blending(gpu);
      check_stencil(gpu);
      check_samplers(gpu);
      check_srgb(gpu);
      check_srgb_backbuffer(gpu);
      check_out_parameters(gpu);
      check_render_target_slots(gpu);
      check_mipmaps(gpu);
      check_texture_sources(gpu);
      check_lod_bias(gpu);
      check_depth(gpu);
      check_compute(gpu);
      check_uniforms(gpu);
      check_loop_guard(gpu);

      fs::remove_all(gpu.scratch, error);
      printf("%s: %d of %d check(s) failed\n", g_failures == 0 ? "OK" : "FAILED", g_failures, g_checks);

      return g_failures == 0 ? 0 : 1;
   }
}
