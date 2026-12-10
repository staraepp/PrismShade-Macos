#pragma once

#import <Metal/Metal.h>

#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "PSFXCompiler.h"

// Metal resources for compiled effects, and the encoder that runs their
// techniques. Everything here follows ReShade's create_effect and
// render_technique; the runtime owns scheduling and state, this unit owns
// the translation to Metal objects and commands.

// One texture an effect declares. Textures are shared between effects by
// name, as in ReShade, so they live in a registry per frame configuration
// rather than in the effect.
struct PSFXTexture {
   reshadefx::texture info;
   id<MTLTexture> texture = nil;
   id<MTLTexture> srgb_view = nil;
   std::vector<id<MTLTexture>> level_views;
   bool loaded_from_source = false;

   // Effects currently built against this texture. A texture nobody uses any
   // more is dropped from the registry, as ReShade destroys the textures of an
   // effect it unloads.
   std::vector<size_t> users;
   uint64_t bytes = 0;
};

class PSFXTextureRegistry {
public:
   std::mutex lock;
   std::unordered_map<std::string, std::shared_ptr<PSFXTexture>> textures;
   id<MTLTexture> stencil = nil;
   uint64_t allocated_bytes = 0;
};

// What a pass binds where a texture is not an effect-owned texture.
enum class PSFXTextureSlot {
   owned,
   color,
   depth,
   empty,
};

struct PSFXBinding {
   uint32_t index = 0;
   PSFXTextureSlot slot = PSFXTextureSlot::owned;
   id<MTLTexture> texture = nil;
   // A back buffer sampler declared with SRGBTexture reads through the sRGB view.
   bool srgb = false;
};

struct PSFXBuiltPass {
   bool compute = false;
   id<MTLRenderPipelineState> render_pipeline = nil;
   id<MTLComputePipelineState> compute_pipeline = nil;
   id<MTLDepthStencilState> depth_stencil = nil;

   std::vector<PSFXBinding> textures;
   std::vector<PSFXBinding> storages;
   std::vector<id<MTLTexture>> render_targets;
   std::vector<id<MTLTexture>> generate_mipmaps;

   bool writes_backbuffer = false;
   // A back buffer pass declared with SRGBWriteEnable writes through the sRGB view.
   bool srgb_backbuffer = false;
   bool clear_render_targets = false;
   bool uses_stencil = false;
   uint8_t stencil_reference = 0;
   MTLPrimitiveType primitive = MTLPrimitiveTypeTriangle;
   uint32_t vertex_count = 3;
   uint32_t viewport_width = 0;
   uint32_t viewport_height = 0;
   uint32_t dispatch[3] = {1, 1, 1};
   uint32_t threads[3] = {1, 1, 1};
   bool vertex_uses_uniforms = false;
   bool fragment_uses_uniforms = false;
   bool compute_uses_uniforms = false;
};

struct PSFXBuiltTechnique {
   std::string name;
   std::vector<PSFXBuiltPass> passes;
};

struct PSFXBuiltEffect {
   uint32_t uniform_bytes = 0;
   std::vector<PSFXBuiltTechnique> techniques;
   std::vector<std::shared_ptr<PSFXTexture>> textures;
   std::string warnings;
   double build_ms = 0.0;
};

struct PSFXFrameConfig {
   id<MTLDevice> device = nil;
   uint32_t width = 0;
   uint32_t height = 0;
   MTLPixelFormat color_format = MTLPixelFormatInvalid;
   uint32_t msl_version = 300;
   std::vector<std::filesystem::path> texture_search_paths;
};

// ReShade's API values for a Metal frame format, for BUFFER_COLOR_FORMAT and
// BUFFER_COLOR_BIT_DEPTH. Unknown formats report zero.
uint32_t ps_fx_reshade_format(MTLPixelFormat format);

// The sRGB view format ReShade offers beside a frame format, or Invalid when
// the format has none (only the 8-bit RGBA and BGRA formats do).
MTLPixelFormat ps_fx_srgb_variant(MTLPixelFormat format);
uint32_t ps_fx_format_bit_depth(MTLPixelFormat format);
const char *ps_fx_format_name(MTLPixelFormat format);

uint32_t ps_fx_msl_version_for(id<MTLDevice> device);

// Whether effects on this device compile with precise transcendentals (exp, pow, sin,
// tan and the rest) instead of Metal's fast approximations. True on Intel and AMD GPUs,
// whose fast versions differ from Apple's and from the D3D ones effects were tuned on;
// Apple GPUs keep the fast versions and the looks the devs verified on them (ADR 0027).
bool ps_fx_precise_functions_for(id<MTLDevice> device);

// Creates pipelines and textures for a compiled effect. Returns null and
// fills `errors` on failure. Shared textures are taken from, or added to,
// `registry`, and new textures are cleared to zero before this returns.
// `owner` identifies the effect for texture sharing and release.
std::shared_ptr<PSFXBuiltEffect> ps_fx_build_effect(const PSFXFrameConfig &config,
                                                    const PSFXCompileResult &compiled,
                                                    PSFXTextureRegistry &registry,
                                                    id<MTLCommandQueue> queue, size_t owner,
                                                    std::string &errors);

// Compiles the effect's Metal source only, with the options builds use. Needs
// no textures and submits no GPU work, so the corpus can be checked against
// the Metal compiler without running any effect.
bool ps_fx_compile_metal_functions(const PSFXFrameConfig &config, const PSFXCompileResult &compiled,
                                   std::string &errors);

// Returns every texture in `registry` that effects draw into or write to the
// state a build leaves it in: cleared to zero, with its source image loaded
// again, on `command_buffer`. Textures only a source image fills are left as
// they are.
void ps_fx_reset_textures(const PSFXFrameConfig &config, PSFXTextureRegistry &registry,
                          id<MTLCommandBuffer> command_buffer, std::string &warnings);

// Forgets `owner`'s use of the registry's textures and drops textures no
// other effect uses. Built effects keep their own references, so a frame in
// flight is unaffected.
void ps_fx_release_effect_textures(PSFXTextureRegistry &registry, size_t owner);

struct PSFXFrameTargets {
   id<MTLTexture> backbuffer = nil;
   id<MTLTexture> color = nil;
   // sRGB views of the two above, set when the frame format has an sRGB variant.
   // ReShade hands effects raw bytes unless a sampler asks to decode or a pass
   // asks to encode.
   id<MTLTexture> backbuffer_srgb = nil;
   id<MTLTexture> color_srgb = nil;
   id<MTLTexture> depth = nil;
   id<MTLTexture> empty = nil;
   id<MTLTexture> stencil = nil;
   id<MTLBuffer> uniforms = nil;
   NSUInteger uniform_offset = 0;
   // When set, the GPU writes a timestamp at the start of the technique's
   // first encoder to `timestamp_index` and at the end of its last encoder to
   // the index after it. Needs stage-boundary counter sampling.
   id<MTLCounterSampleBuffer> timestamps = nil;
   NSUInteger timestamp_index = 0;
};

// Encodes one technique, following ReShade's render_technique: the back
// buffer is copied to the color texture before the first pass and after every
// pass that wrote it, passes without render targets draw into the back
// buffer, and mipmaps are regenerated after the passes that asked for it.
void ps_fx_encode_technique(id<MTLCommandBuffer> command_buffer, const PSFXBuiltTechnique &technique,
                            const PSFXFrameTargets &targets);
