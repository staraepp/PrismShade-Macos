#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "PSFXIni.h"
#include "effect_module.hpp"

// ReShade FX compilation for Metal, in the stages ReShade itself uses plus one:
// preprocess, parse into SPIR-V with ReShade's own front end, then translate
// every entry point to Metal Shading Language with SPIRV-Cross. Nothing here
// touches Metal, so the same code serves the runtime, the host tests, and the
// corpus checker.
//
// An effect file is untrusted input. Every failure comes back as text in
// `errors`, in ReShade's own message format, and never as an exception.

// Where each resource of one entry point lands in Metal's argument tables.
// The uniform block is always buffer 0. Sampled textures keep the binding
// ReShade assigned them; storage textures follow after the last sampled one,
// because Metal has a single texture table where SPIR-V has two sets.
struct PSFXEntryPoint {
   std::string name;
   reshadefx::shader_type type = reshadefx::shader_type::unknown;
   std::string msl;
   std::string function_name;
   uint32_t sampled_texture_count = 0;
   uint32_t storage_texture_base = 0;
   uint32_t storage_texture_count = 0;
   uint32_t threads[3] = {1, 1, 1};
   bool uses_uniform_buffer = false;
};

// What __RENDERER__ says by default: Direct3D 11 at feature level 11_0, the value ReShade
// reports on Windows, where the presets and effects the devs use were made (ADR 0053). Effects
// that branch on it take the branch they take there. The SPIR-V path would suggest Vulkan 1.3
// (0x21300), but effects only ever chose workarounds for that value, and the real-ReShade
// comparison runs the Direct3D branch.
constexpr uint32_t kPSFXRendererId = 0xb000;

// The value of an PS_FX_RENDERER_ID setting, decimal or 0x hexadecimal, between 1 and 0xfffff,
// or `fallback` when the text is missing, malformed or out of range. For comparing branches of
// an effect that keys on the renderer.
uint32_t ps_fx_renderer_id_from_text(const char *text, uint32_t fallback);

struct PSFXCompileRequest {
   std::filesystem::path source_file;

   // Directories searched for includes after the including file's own folder.
   std::vector<std::filesystem::path> include_paths;

   // Ordered by precedence: the first definition of a name wins, as in
   // ReShade, so per-effect preset definitions come before preset-wide ones and
   // those before configuration-wide ones.
   std::vector<std::pair<std::string, std::string>> definitions;

   uint32_t buffer_width = 1920;
   uint32_t buffer_height = 1080;

   // ReShade API values describing the frame the effects run on.
   uint32_t color_format = 24;
   uint32_t color_space = 1;
   uint32_t color_bit_depth = 10;

   uint32_t vendor_id = 0x106B;
   uint32_t device_id = 0;

   // __RENDERER__; PS_FX_RENDERER_ID overrides it for a launch.
   uint32_t renderer_id = kPSFXRendererId;

   // Metal Shading Language version as major * 100 + minor, e.g. 301.
   uint32_t msl_version = 300;

   // ReShade's Performance Mode. Uniforms with an initializer become
   // constants holding their values in `preset_section` of `preset`, or their
   // initializers where it does not list them, so the Metal compiler folds
   // them; changing one of those values then needs a recompile.
   bool performance_mode = false;
   PSFXIni preset;
   std::string preset_section;
};

struct PSFXCompileResult {
   bool success = false;

   // Errors and warnings, one per line, as ReShade prints them.
   std::string errors;

   reshadefx::effect_module module;
   std::unordered_map<std::string, PSFXEntryPoint> entry_points;

   // Preprocessor definitions the effect actually consulted, filtered as the
   // ReShade overlay filters them, for editing in the UI.
   std::vector<std::pair<std::string, std::string>> used_definitions;

   // The RESHADE_DEPTH_* macros the effect consulted, evaluated as its own
   // code evaluates them, so its depth can be encoded the way it decodes
   // depth. One that doesn't fold to a number is listed as unresolved.
   std::vector<std::pair<std::string, float>> depth_constants;
   std::vector<std::string> unresolved_depth_definitions;
   std::vector<std::filesystem::path> included_files;

   double preprocess_ms = 0.0;
   double parse_ms = 0.0;
   double translate_ms = 0.0;
};

// The value ReShade reports as __RESHADE__ for the revision this runtime
// follows.
constexpr uint32_t kPSFXReShadeVersion = 60800;

PSFXCompileResult ps_fx_compile(const PSFXCompileRequest &request);

// Runs ps_fx_compile on a dedicated thread with a large stack and waits for
// it. The parser is recursive descent, and deeply nested expressions in real
// effects exceed the 512 KiB stacks of dispatch worker threads; overflowing
// one would take the host process down with it.
PSFXCompileResult ps_fx_compile_on_large_stack(const PSFXCompileRequest &request);

// Whether the pass renders to the texture. ReShade reports a pass that samples
// one of its own render targets as error X3020 and still runs it; Direct3D 11,
// which Roblox uses on Windows, then reads zero. Metal leaves that read
// undefined, so the build binds such a sampler to a texture that reads zero
// (docs/adr/0021-passes-read-their-own-render-targets-as-zero.md), and the
// compiler adds a warning naming it. Only the render targets ReShade binds
// count: those from slot 0 up to the first empty slot (ADR 0043).
bool ps_fx_pass_renders_to(const reshadefx::pass &pass, const std::string &texture_name);

// Metal texture table size effects may use per stage, sampled and storage
// together.
constexpr uint32_t kPSFXMaxTextureBindings = 128;
