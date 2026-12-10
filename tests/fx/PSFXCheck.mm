#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <regex>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "PSFXBuild.h"
#include "PSFXCompiler.h"
#include "PSFXUniforms.h"

// Compiles every effect of a ReShade shader collection the way the runtime
// does and reports each failure with the stage that produced it. This is the
// positive control for "effects compile": a run over the devs' corpus must end
// with every effect that ReShade compiles on Windows compiling here too.
//
//   prismshade_fx_check --library <collection root> [--manifest manifest.json]
//                       [--width 1920 --height 1080] [--jobs N] [--filter text]
//                       [--report path] [--dump directory] [--frames N] [--no-render]
//                       [--compile-only] [--performance-mode] [--installed]
//
// --installed reads the library as the launcher installs it, the Shaders folder the
// runtime searches: the official reshade-shaders pack first, then every folder under the
// library, each effect seeing all of them, and an effect whose file name was already
// found left out, as the runtime leaves it out.
//
// An entry point whose Metal source still reads or writes a texel without the
// bounds-checked helpers fails as "unguarded".
//
// --compile-only stops after the Metal compiler: no textures, no pipelines,
// no command buffers, so nothing runs on the GPU. --performance-mode compiles
// as ReShade's Performance Mode does, with every initialized uniform a
// constant at its initializer.

namespace fs = std::filesystem;

namespace {

struct Options {
   fs::path library;
   fs::path manifest;
   fs::path report;
   fs::path dump;
   std::string filter;
   uint32_t width = 1920;
   uint32_t height = 1080;
   unsigned jobs = 0;
   unsigned frames = 3;
   bool render = true;
   bool compile_only = false;
   bool performance_mode = false;
   bool installed = false;
};

struct Outcome {
   fs::path effect;
   std::string stage = "ok";
   std::string detail;
   double compile_ms = 0.0;
   double metal_ms = 0.0;
   double gpu_ms = 0.0;
   size_t entry_points = 0;
   size_t techniques = 0;
};

std::vector<fs::path> directories_below(const fs::path &root) {
   std::vector<fs::path> directories;
   std::error_code error;

   if (!fs::is_directory(root, error)) {
      return directories;
   }

   directories.push_back(root);

   for (fs::recursive_directory_iterator it(root, fs::directory_options::skip_permission_denied, error), end;
        it != end; it.increment(error)) {
      if (it->is_directory(error)) {
         directories.push_back(it->path());
      }
   }

   std::sort(directories.begin() + 1, directories.end());

   return directories;
}

// A corpus is several repositories side by side. An effect first sees its own
// repository, then the two official collections, the way a Windows install
// that merged those packs would resolve the shared headers.
std::vector<fs::path> include_paths_for(const fs::path &library, const fs::path &effect) {
   std::vector<fs::path> paths;
   fs::path relative = effect.lexically_relative(library);
   fs::path repository = library / *relative.begin();

   for (const fs::path &directory : directories_below(repository)) {
      paths.push_back(directory);
   }

   for (const char *official : {"crosire_reshade-shaders@slim", "crosire_reshade-shaders@legacy"}) {
      if (repository.filename() == official) {
         continue;
      }

      for (const fs::path &directory : directories_below(library / official / "Shaders")) {
         paths.push_back(directory);
      }
   }

   return paths;
}

// The folders the runtime searches for an installed library, in its order.
std::vector<fs::path> installed_search_paths(const fs::path &library) {
   std::vector<fs::path> paths;
   std::set<fs::path> seen;

   for (const fs::path &root : {library / "reshade-shaders", library}) {
      std::vector<fs::path> below = directories_below(root);
      std::sort(below.begin(), below.end());

      for (const fs::path &directory : below) {
         if (seen.insert(directory).second) {
            paths.push_back(directory);
         }
      }
   }

   return paths;
}

// Effects the runtime discovers in an installed library: the first file of each name.
std::vector<fs::path> installed_effects(const std::vector<fs::path> &search_paths) {
   std::vector<fs::path> effects;
   std::set<std::string> names;
   std::error_code error;

   for (const fs::path &directory : search_paths) {
      std::vector<fs::path> found;

      for (fs::directory_iterator it(directory, fs::directory_options::skip_permission_denied, error), end;
           it != end; it.increment(error)) {
         if (it->is_regular_file(error) && it->path().extension() == ".fx") {
            found.push_back(it->path());
         }
      }

      std::sort(found.begin(), found.end());

      for (const fs::path &effect : found) {
         if (names.insert(effect.filename().string()).second) {
            effects.push_back(effect);
         }
      }
   }

   return effects;
}

std::vector<fs::path> effects_from_manifest(const fs::path &library, const fs::path &manifest) {
   std::vector<fs::path> effects;
   NSData *data = [NSData dataWithContentsOfFile:@(manifest.c_str())];

   if (data == nil) {
      return effects;
   }

   NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];

   for (NSDictionary *entry in root[@"effects"]) {
      NSString *local = entry[@"local"];

      if ([local isKindOfClass:[NSString class]] && [entry[@"status"] isEqual:@"found"]) {
         effects.push_back(library / local.UTF8String);
      }
   }

   return effects;
}

std::vector<fs::path> effects_in(const fs::path &library) {
   std::vector<fs::path> effects;
   std::error_code error;

   for (fs::recursive_directory_iterator it(library, fs::directory_options::skip_permission_denied, error), end;
        it != end; it.increment(error)) {
      if (it->is_regular_file(error) && it->path().extension() == ".fx") {
         effects.push_back(it->path());
      }
   }

   std::sort(effects.begin(), effects.end());

   return effects;
}

std::vector<fs::path> effects_to_check(const Options &options) {
   if (options.installed) {
      return installed_effects(installed_search_paths(options.library));
   }

   if (!options.manifest.empty()) {
      return effects_from_manifest(options.library, options.manifest);
   }

   return effects_in(options.library);
}

// Every texel read and write must go through the compiler's bounds-checked
// helpers. They rewrite `name.read(` and `name.write(`; an access SPIRV-Cross
// spells any other way would reach Metal unchecked. The helpers' own parameter,
// `texture`, is the only object a raw access may remain on.
std::string unguarded_texture_access(const std::string &msl) {
   static const std::regex access(R"(([A-Za-z0-9_\]\)]+)\.(read|write)\s*\()");

   for (auto match = std::sregex_iterator(msl.begin(), msl.end(), access); match != std::sregex_iterator(); ++match) {
      if ((*match)[1].str() != "texture") {
         return (*match)[0].str();
      }
   }

   return std::string();
}

std::string first_error_line(const std::string &errors) {
   size_t start = 0;

   while (start < errors.size()) {
      size_t end = errors.find('\n', start);
      std::string line = errors.substr(start, end == std::string::npos ? std::string::npos : end - start);

      if (line.find("error") != std::string::npos) {
         return line;
      }

      if (end == std::string::npos) {
         break;
      }

      start = end + 1;
   }

   return errors.substr(0, errors.find('\n'));
}

std::vector<fs::path> texture_paths_for(const fs::path &library, const fs::path &effect) {
   std::vector<fs::path> paths;
   fs::path relative = effect.lexically_relative(library);
   fs::path repository = library / *relative.begin();

   for (const fs::path &directory : directories_below(repository)) {
      paths.push_back(directory);
   }

   for (const fs::path &directory : directories_below(library / "crosire_reshade-shaders@slim" / "Textures")) {
      paths.push_back(directory);
   }

   return paths;
}

id<MTLTexture> make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height,
                            MTLTextureUsage usage) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
   descriptor.storageMode = MTLStorageModePrivate;
   descriptor.usage = usage;

   return [device newTextureWithDescriptor:descriptor];
}

void clear_to(id<MTLCommandBuffer> command_buffer, id<MTLTexture> texture, MTLClearColor color) {
   MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
   descriptor.colorAttachments[0].texture = texture;
   descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
   descriptor.colorAttachments[0].clearColor = color;
   descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
   [[command_buffer renderCommandEncoderWithDescriptor:descriptor] endEncoding];
}

// Runs every technique for a few frames on a synthetic frame and fails on any
// GPU error, which is how a pass that faults or hangs the GPU shows up.
void render_effect(id<MTLDevice> device, id<MTLCommandQueue> queue, const Options &options,
                   const PSFXCompileResult &compiled, const PSFXBuiltEffect &built,
                   PSFXTextureRegistry &registry, Outcome &outcome) {
   const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   PSFXFrameTargets targets;
   targets.backbuffer = make_texture(device, MTLPixelFormatRGB10A2Unorm, options.width, options.height, usage);
   targets.color = make_texture(device, MTLPixelFormatRGB10A2Unorm, options.width, options.height, usage);
   targets.depth = make_texture(device, MTLPixelFormatR32Float, options.width, options.height, usage);
   targets.empty = make_texture(device, MTLPixelFormatRGBA8Unorm, 1, 1, usage);
   targets.stencil = registry.stencil;

   PSFXUniformStore uniforms;
   uniforms.assign(compiled.module);
   uint32_t random_state = 1;
   size_t uniform_bytes = std::max<size_t>(uniforms.storage().size(), 16);

   for (const PSFXBuiltTechnique &technique : built.techniques) {
      for (unsigned frame = 0; frame < options.frames; frame++) {
         PSFXFrameInputs inputs;
         inputs.frame_count = frame;
         inputs.frame_time_ms = 16.6;
         inputs.timer_ms = frame * 17u;
         uniforms.update_specials(inputs, random_state);

         id<MTLBuffer> buffer = [device newBufferWithLength:uniform_bytes options:MTLResourceStorageModeShared];
         std::memcpy(buffer.contents, uniforms.storage().data(), uniforms.storage().size());
         targets.uniforms = buffer;

         id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
         clear_to(command_buffer, targets.backbuffer, MTLClearColorMake(0.45, 0.40, 0.30, 1.0));
         clear_to(command_buffer, targets.depth, MTLClearColorMake(0.02, 0.0, 0.0, 0.0));
         clear_to(command_buffer, targets.empty, MTLClearColorMake(0.0, 0.0, 0.0, 0.0));
         ps_fx_encode_technique(command_buffer, technique, targets);
         [command_buffer commit];
         [command_buffer waitUntilCompleted];

         if (command_buffer.status == MTLCommandBufferStatusError) {
            outcome.stage = "gpu";
            outcome.detail = technique.name + ": "
               + (command_buffer.error != nil ? std::string(command_buffer.error.localizedDescription.UTF8String)
                                              : std::string("command buffer failed"));

            return;
         }

         if (frame + 1 == options.frames) {
            outcome.gpu_ms += (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1000.0;
         }
      }
   }
}

Outcome check_effect(id<MTLDevice> device, const Options &options, const fs::path &effect) {
   Outcome outcome;
   outcome.effect = effect;

   PSFXCompileRequest request;
   request.source_file = effect;
   request.include_paths = options.installed ? installed_search_paths(options.library)
                                             : include_paths_for(options.library, effect);
   request.buffer_width = options.width;
   request.buffer_height = options.height;
   request.msl_version = 301;
   request.performance_mode = options.performance_mode;
   request.definitions = {
      {"RESHADE_DEPTH_INPUT_IS_REVERSED", "1"},
      {"RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN", "0"},
      {"RESHADE_DEPTH_INPUT_IS_LOGARITHMIC", "0"},
   };

   auto started = std::chrono::steady_clock::now();
   PSFXCompileResult result = ps_fx_compile_on_large_stack(request);
   outcome.compile_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count();
   outcome.entry_points = result.entry_points.size();

   if (!result.success) {
      outcome.stage = result.module.techniques.empty() && result.parse_ms == 0.0 ? "preprocess"
         : (result.translate_ms > 0.0 ? "translate" : "parse");
      outcome.detail = first_error_line(result.errors);

      return outcome;
   }

   if (result.module.techniques.empty()) {
      outcome.stage = "no-technique";

      return outcome;
   }

   if (!options.dump.empty()) {
      fs::path directory = options.dump / effect.stem();
      std::error_code ignored;

      fs::create_directories(directory, ignored);

      for (const auto &entry : result.entry_points) {
         if (FILE *file = std::fopen((directory / (entry.first + ".metal")).c_str(), "w")) {
            std::fputs(entry.second.msl.c_str(), file);
            std::fclose(file);
         }
      }
   }

   for (const auto &entry : result.entry_points) {
      std::string access = unguarded_texture_access(entry.second.msl);

      if (!access.empty()) {
         outcome.stage = "unguarded";
         outcome.detail = entry.first + ": " + access;

         return outcome;
      }
   }

   PSFXFrameConfig config;
   config.device = device;
   config.width = options.width;
   config.height = options.height;
   config.color_format = MTLPixelFormatRGB10A2Unorm;
   config.msl_version = request.msl_version;
   config.texture_search_paths = options.installed ? installed_search_paths(options.library)
                                                   : texture_paths_for(options.library, effect);

   if (options.compile_only) {
      std::string metal_errors;

      started = std::chrono::steady_clock::now();
      bool compiled = ps_fx_compile_metal_functions(config, result, metal_errors);
      outcome.metal_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count();

      if (!compiled) {
         outcome.stage = "metal";
         outcome.detail = first_error_line(metal_errors);
      }

      return outcome;
   }

   id<MTLCommandQueue> queue = [device newCommandQueue];
   PSFXTextureRegistry registry;
   std::string build_errors;

   started = std::chrono::steady_clock::now();
   std::shared_ptr<PSFXBuiltEffect> built = ps_fx_build_effect(config, result, registry, queue, 0, build_errors);
   outcome.metal_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count();

   if (built == nullptr) {
      outcome.stage = build_errors.find("Metal compiler") != std::string::npos ? "metal" : "build";
      outcome.detail = first_error_line(build_errors);

      return outcome;
   }

   outcome.techniques = built->techniques.size();

   if (options.render) {
      render_effect(device, queue, options, result, *built, registry, outcome);
   }

   return outcome;
}

bool parse_options(int argc, const char **argv, Options &options) {
   for (int index = 1; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (argument == "--library" && has_value) {
         options.library = argv[++index];
      } else if (argument == "--manifest" && has_value) {
         options.manifest = argv[++index];
      } else if (argument == "--report" && has_value) {
         options.report = argv[++index];
      } else if (argument == "--dump" && has_value) {
         options.dump = argv[++index];
      } else if (argument == "--filter" && has_value) {
         options.filter = argv[++index];
      } else if (argument == "--width" && has_value) {
         options.width = static_cast<uint32_t>(std::strtoul(argv[++index], nullptr, 10));
      } else if (argument == "--height" && has_value) {
         options.height = static_cast<uint32_t>(std::strtoul(argv[++index], nullptr, 10));
      } else if (argument == "--frames" && has_value) {
         options.frames = static_cast<unsigned>(std::strtoul(argv[++index], nullptr, 10));
      } else if (argument == "--compile-only") {
         options.compile_only = true;
      } else if (argument == "--performance-mode") {
         options.performance_mode = true;
      } else if (argument == "--installed") {
         options.installed = true;
      } else if (argument == "--no-render") {
         options.render = false;
      } else if (argument == "--jobs" && has_value) {
         options.jobs = static_cast<unsigned>(std::strtoul(argv[++index], nullptr, 10));
      } else {
         return false;
      }
   }

   return !options.library.empty();
}

}  // namespace

int main(int argc, const char **argv) {
   @autoreleasepool {
      Options options;

      if (!parse_options(argc, argv, options)) {
         std::fprintf(stderr, "usage: prismshade_fx_check --library <root> [--manifest file] "
                              "[--width W --height H] [--jobs N] [--filter text] "
                              "[--report file] [--dump directory] [--compile-only] "
                              "[--performance-mode] [--installed]\n");

         return 2;
      }

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::fprintf(stderr, "no Metal device\n");

         return 2;
      }

      std::vector<fs::path> effects = effects_to_check(options);

      if (!options.filter.empty()) {
         effects.erase(std::remove_if(effects.begin(), effects.end(),
                                      [&](const fs::path &effect) {
                                         return effect.string().find(options.filter) == std::string::npos;
                                      }),
                       effects.end());
      }

      std::vector<Outcome> outcomes(effects.size());
      std::atomic<size_t> next{0};
      std::mutex print_lock;
      unsigned jobs = options.jobs != 0 ? options.jobs : std::max(1u, std::thread::hardware_concurrency() / 2);
      std::vector<std::thread> workers;

      for (unsigned worker = 0; worker < jobs; worker++) {
         workers.emplace_back([&]() {
            for (size_t index = next++; index < effects.size(); index = next++) {
               outcomes[index] = check_effect(device, options, effects[index]);

               std::lock_guard<std::mutex> lock(print_lock);
               const Outcome &outcome = outcomes[index];

               std::printf("%-12s %-48s %7.0fms %7.0fms %7.2fms %s\n", outcome.stage.c_str(),
                           outcome.effect.filename().c_str(), outcome.compile_ms, outcome.metal_ms,
                           outcome.gpu_ms, outcome.detail.c_str());
               std::fflush(stdout);
            }
         });
      }

      for (std::thread &worker : workers) {
         worker.join();
      }

      size_t passed = 0;
      double compile_total = 0.0;
      double metal_total = 0.0;

      for (const Outcome &outcome : outcomes) {
         passed += outcome.stage == "ok" ? 1 : 0;
         compile_total += outcome.compile_ms;
         metal_total += outcome.metal_ms;
      }

      std::printf("\n%zu/%zu effects compiled; front end %.1fs, Metal %.1fs total\n", passed,
                  outcomes.size(), compile_total / 1000.0, metal_total / 1000.0);

      if (!options.report.empty()) {
         if (FILE *file = std::fopen(options.report.c_str(), "w")) {
            for (const Outcome &outcome : outcomes) {
               std::fprintf(file, "%s\t%s\t%.1f\t%.1f\t%.3f\t%s\n", outcome.stage.c_str(),
                            outcome.effect.c_str(), outcome.compile_ms, outcome.metal_ms, outcome.gpu_ms,
                            outcome.detail.c_str());
            }

            std::fclose(file);
         }
      }

      return passed == outcomes.size() ? 0 : 1;
   }
}
