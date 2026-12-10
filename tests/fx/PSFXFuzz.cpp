#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <random>
#include <sstream>
#include <string>
#include <unistd.h>
#include <vector>

#include "PSFXCompiler.h"
#include "PSFXImage.h"
#include "PSFXIni.h"
#include "PSFXUniforms.h"

// Feeds randomly corrupted copies of real inputs to the parts of the ReShade
// FX runtime that read files from any download: the effect compiler, the
// preset reader and uniform store, and the texture loader. Build it with the
// asan profile, where a memory error or undefined behavior stops the process;
// the input that caused it is left in the work folder as current.<extension>.
//
//   prismshade_fx_fuzz --kind effects|presets|textures --inputs <folder or list>
//                      [--effects <folder or list>] [--include <folder>]...
//                      [--seed N] [--iterations N] [--work <folder>]
//
// --inputs names the files to corrupt: a folder is searched recursively for
// the kind's extensions, anything else is read as one path per line. Presets
// are applied to the uniforms of the effects --effects names. Runs with the
// same seed and inputs corrupt the same way.

namespace fs = std::filesystem;

namespace {

enum class Kind {
   effects,
   presets,
   textures,
};

struct Options {
   Kind kind = Kind::effects;
   fs::path inputs;
   fs::path effects;
   std::vector<fs::path> includes;
   uint64_t seed = 1;
   long iterations = 1000;
   fs::path work;
};

const char *const kEffectTokens[] = {
   "(", ")", "{", "}", "[", "]", ";", ",", "<", ">", "=", "#", "\"", "\\", "/*", "*/", "//", "#define",
   "#if", "#endif", "#else", "#include", "#undef", "#pragma", "technique", "pass", "texture", "sampler",
   "uniform", "static", "const", "struct", "float4", "int", "uint", "return", "if", "for", "switch",
   "0", "-1", "4294967296", "1e39", "1e99999999999999999999", "0x", "<< 42", "__LINE__", "tex2D", "::",
   "namespace", "in", "out", "inout", "\n", "\xff", "[unroll]", "[numthreads(0,0,0)]", "VertexShader",
   "PixelShader", "ComputeShader", "RenderTarget", "MipLevels = 99;", "source = \"random\";", "?", ":",
};

const char *const kPresetTokens[] = {
   "[", "]", "=", ",", ",,", "\xEF\xBB\xBF", "\r\n", "\n", ";", "#", "Techniques=", "TechniqueSorting=",
   "PreprocessorDefinitions=", "Key", "1e39", "-1e39", "nan", "inf", "0x", "4294967296", "-2147483649",
   "99999999999999999999", "\xff", "@", ".fx", "\\",
};

struct Mutator {
   std::mt19937_64 random;

   uint64_t next() {
      return random();
   }

   size_t below(size_t bound) {
      return bound == 0 ? 0 : static_cast<size_t>(random() % bound);
   }

   template <size_t Count>
   void mutate(std::string &data, const char *const (&tokens)[Count], size_t edits) {
      for (size_t edit = 0; edit < edits && !data.empty(); edit++) {
         size_t at = below(data.size() + 1);
         size_t length = 1 + below(64);

         switch (below(6)) {
            case 0:
               data.resize(at);
               break;
            case 1:
               data.erase(at, length);
               break;
            case 2:
               data.insert(at, data.substr(below(data.size()), length));
               break;
            case 3:
               data.insert(at, tokens[below(Count)]);
               break;
            case 4:
               if (at < data.size()) {
                  data[at] = static_cast<char>(below(256));
               }
               break;
            default:
               if (at < data.size()) {
                  std::swap(data[at], data[below(data.size())]);
               }
               break;
         }
      }
   }

   // Image headers hold sizes and counts, so whole 32-bit values go there.
   void mutate_binary(std::string &data, size_t edits) {
      const uint32_t values[] = {0u, 1u, 0x7fffffffu, 0x80000000u, 0xffffffffu, 0x10000u, 0xffffu, 0x40000u};

      for (size_t edit = 0; edit < edits && !data.empty(); edit++) {
         size_t at = below(data.size());

         switch (below(5)) {
            case 0:
               data.resize(at);
               break;
            case 1:
               data.erase(at, 1 + below(16));
               break;
            case 2:
               data[at] = static_cast<char>(data[at] ^ static_cast<char>(1 << below(8)));
               break;
            case 3:
               data[at] = static_cast<char>(below(256));
               break;
            default: {
               uint32_t value = values[below(8)];
               size_t header_at = below(std::min<size_t>(data.size(), 160));

               for (size_t byte = 0; byte < 4 && header_at + byte < data.size(); byte++) {
                  data[header_at + byte] = static_cast<char>((value >> (8 * byte)) & 0xFFu);
               }

               break;
            }
         }
      }
   }
};

std::string read_file(const fs::path &path) {
   std::ifstream stream(path, std::ios::binary);
   std::stringstream buffer;
   buffer << stream.rdbuf();

   return buffer.str();
}

void write_file(const fs::path &path, const std::string &data) {
   std::ofstream stream(path, std::ios::binary | std::ios::trunc);
   stream << data;
}

bool has_extension(const fs::path &path, const std::vector<std::string> &extensions) {
   std::string extension = path.extension().string();

   for (char &character : extension) {
      character = static_cast<char>(std::tolower(static_cast<unsigned char>(character)));
   }

   for (const std::string &wanted : extensions) {
      if (extension == wanted) {
         return true;
      }
   }

   return false;
}

std::vector<fs::path> gather(const fs::path &source, const std::vector<std::string> &extensions) {
   std::vector<fs::path> paths;
   std::error_code error;

   if (fs::is_directory(source, error)) {
      for (fs::recursive_directory_iterator it(source, fs::directory_options::skip_permission_denied, error), end;
           it != end; it.increment(error)) {
         bool wanted = it->is_regular_file(error) && has_extension(it->path(), extensions);

         if (wanted) {
            paths.push_back(it->path());
         }
      }
   } else {
      std::ifstream list(source);
      std::string line;

      while (std::getline(list, line)) {
         if (!line.empty()) {
            paths.push_back(line);
         }
      }
   }

   std::sort(paths.begin(), paths.end());

   return paths;
}

PSFXCompileRequest request_for(const fs::path &source, const fs::path &original, const Options &options) {
   PSFXCompileRequest request;
   request.source_file = source;
   request.include_paths.push_back(original.parent_path());
   request.include_paths.insert(request.include_paths.end(), options.includes.begin(), options.includes.end());

   return request;
}

// Special sources read these every frame, so they get extreme values too.
void run_frames(const reshadefx::effect_module &module, Mutator &mutator) {
   PSFXUniformStore store;
   store.assign(module);
   uint32_t random_state = static_cast<uint32_t>(mutator.next());

   for (int frame = 0; frame < 4; frame++) {
      PSFXFrameInputs inputs;
      inputs.frame_time_ms = static_cast<double>(static_cast<int64_t>(mutator.next()))
         / static_cast<double>(uint64_t(1) << mutator.below(63));
      inputs.frame_count = mutator.next();
      inputs.timer_ms = mutator.next();
      inputs.has_input = true;
      inputs.mouse_x = static_cast<float>(static_cast<int32_t>(mutator.next())) / 1000.0f;
      inputs.mouse_y = static_cast<float>(static_cast<int32_t>(mutator.next())) / 1000.0f;
      inputs.mouse_delta_x = static_cast<float>(static_cast<int32_t>(mutator.next()));
      inputs.mouse_wheel_delta = static_cast<float>(static_cast<int32_t>(mutator.next()));

      for (size_t key = 0; key < 256; key++) {
         inputs.key_down[key] = mutator.below(2) == 0;
         inputs.key_pressed[key] = mutator.below(2) == 0;
      }

      for (size_t button = 0; button < 5; button++) {
         inputs.mouse_down[button] = mutator.below(2) == 0;
         inputs.mouse_pressed[button] = mutator.below(2) == 0;
      }

      ps_fx_scale_mouse_to_frame(inputs, static_cast<uint32_t>(1 + mutator.below(8192)),
                                 static_cast<uint32_t>(1 + mutator.below(8192)));
      store.update_specials(inputs, random_state);
   }
}

void read_every_value(const PSFXIni &preset, Mutator &mutator) {
   for (const std::string &section : preset.section_names()) {
      for (const std::string &key : preset.key_names(section)) {
         float floats[16];
         int32_t ints[16];
         uint32_t uints[16];
         bool flag = false;
         std::string text;
         std::vector<std::string> strings;
         std::vector<std::pair<std::string, std::string>> definitions;

         preset.get_floats(section, key, floats, 1 + mutator.below(16));
         preset.get_ints(section, key, ints, 1 + mutator.below(16));
         preset.get_uints(section, key, uints, 1 + mutator.below(16));
         preset.get_bool(section, key, flag);
         preset.get_string(section, key, text);
         preset.get_strings(section, key, strings);
         preset.get_definitions(section, key, definitions);
      }
   }
}

void apply_to_store(const PSFXIni &preset, const reshadefx::effect_module &module, const std::string &name,
                    Mutator &mutator) {
   PSFXUniformStore store;
   store.assign(module);
   store.load_preset(preset, name);

   for (size_t variable = 0; variable < store.variables().size(); variable++) {
      float floats[16];
      int32_t ints[16];
      uint32_t uints[16];
      size_t array_length = static_cast<size_t>(store.variables()[variable].info.type.array_length);
      size_t array_index = mutator.below(array_length + 2u);

      store.get_floats(variable, floats, 1 + mutator.below(16), array_index);
      store.get_ints(variable, ints, 1 + mutator.below(16), array_index);
      store.get_uints(variable, uints, 1 + mutator.below(16), array_index);
      store.set_floats(variable, floats, 1 + mutator.below(16), array_index);
   }

   PSFXIni saved;
   store.save_preset(saved, name);
   PSFXIni reread;
   reread.load_text(saved.to_text());
}

bool parse_options(int argc, char **argv, Options &options) {
   for (int index = 1; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (!has_value) {
         return false;
      }

      std::string value = argv[++index];

      if (argument == "--kind") {
         if (value == "effects") {
            options.kind = Kind::effects;
         } else if (value == "presets") {
            options.kind = Kind::presets;
         } else if (value == "textures") {
            options.kind = Kind::textures;
         } else {
            return false;
         }
      } else if (argument == "--inputs") {
         options.inputs = value;
      } else if (argument == "--effects") {
         options.effects = value;
      } else if (argument == "--include") {
         options.includes.push_back(value);
      } else if (argument == "--seed") {
         options.seed = std::strtoull(value.c_str(), nullptr, 10);
      } else if (argument == "--iterations") {
         options.iterations = std::strtol(value.c_str(), nullptr, 10);
      } else if (argument == "--work") {
         options.work = value;
      } else {
         return false;
      }
   }

   return !options.inputs.empty();
}

}  // namespace

int main(int argc, char **argv) {
   Options options;

   if (!parse_options(argc, argv, options)) {
      std::fprintf(stderr,
                   "usage: prismshade_fx_fuzz --kind effects|presets|textures --inputs <folder or list>\n"
                   "       [--effects <folder or list>] [--include <folder>]... [--seed N] [--iterations N]\n"
                   "       [--work <folder>]\n");

      return 2;
   }

   const std::vector<std::string> effect_extensions = {".fx"};
   const std::vector<std::string> preset_extensions = {".ini", ".txt"};
   const std::vector<std::string> texture_extensions = {".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif", ".psd",
                                                        ".hdr", ".dds", ".cube"};
   const std::vector<std::string> *extensions = &effect_extensions;

   if (options.kind == Kind::presets) {
      extensions = &preset_extensions;
   } else if (options.kind == Kind::textures) {
      extensions = &texture_extensions;
   }

   std::vector<fs::path> inputs = gather(options.inputs, *extensions);

   if (inputs.empty()) {
      std::fprintf(stderr, "no inputs found in %s\n", options.inputs.c_str());

      return 2;
   }

   struct Module {
      std::string name;
      reshadefx::effect_module module;
   };

   std::vector<Module> modules;

   if (options.kind == Kind::presets) {
      for (const fs::path &effect : gather(options.effects, effect_extensions)) {
         PSFXCompileResult result = ps_fx_compile_on_large_stack(request_for(effect, effect, options));

         if (result.success && !result.module.uniforms.empty()) {
            modules.push_back({effect.filename().string(), std::move(result.module)});
         }
      }

      if (modules.empty()) {
         std::fprintf(stderr, "presets need --effects with at least one effect that compiles and has uniforms\n");

         return 2;
      }
   }

   if (options.work.empty()) {
      options.work = fs::temp_directory_path() / ("ps_fx_fuzz_" + std::to_string(getpid()));
   }

   std::error_code error;
   fs::create_directories(options.work, error);
   std::printf("%zu inputs, seed %llu, work folder %s\n", inputs.size(),
               static_cast<unsigned long long>(options.seed), options.work.c_str());
   std::fflush(stdout);

   Mutator mutator{std::mt19937_64(options.seed)};
   long accepted = 0;

   for (long iteration = 0; iteration < options.iterations; iteration++) {
      const fs::path &original = inputs[mutator.below(inputs.size())];
      std::string data = read_file(original);
      size_t edits = 1 + mutator.below(options.kind == Kind::textures ? 8 : 4);
      fs::path current = options.work / ("current" + original.extension().string());

      if (options.kind == Kind::effects) {
         mutator.mutate(data, kEffectTokens, edits);
      } else if (options.kind == Kind::presets) {
         mutator.mutate(data, kPresetTokens, edits);
      } else {
         mutator.mutate_binary(data, edits);
      }

      write_file(current, data);
      write_file(options.work / "current.txt", original.string() + "\n" + std::to_string(iteration) + "\n");

      if (options.kind == Kind::effects) {
         PSFXCompileRequest request = request_for(current, original, options);
         request.performance_mode = mutator.below(4) == 0;
         PSFXCompileResult result = ps_fx_compile_on_large_stack(request);

         if (result.success) {
            accepted++;
            run_frames(result.module, mutator);
         }
      } else if (options.kind == Kind::presets) {
         const Module &target = modules[mutator.below(modules.size())];
         PSFXIni preset;
         preset.load_text(data);
         read_every_value(preset, mutator);
         apply_to_store(preset, target.module, target.name, mutator);
         accepted++;
      } else {
         const reshadefx::texture_format formats[] = {
            reshadefx::texture_format::r8,   reshadefx::texture_format::rg8,   reshadefx::texture_format::rgba8,
            reshadefx::texture_format::r32f, reshadefx::texture_format::rg32f, reshadefx::texture_format::rgba32f,
         };
         PSFXImage image;
         std::string load_error;

         if (ps_fx_load_image(current, formats[mutator.below(6)], image, load_error)) {
            accepted++;
         }
      }
   }

   std::printf("%ld iterations, %ld accepted, no fault\n", options.iterations, accepted);

   return 0;
}
