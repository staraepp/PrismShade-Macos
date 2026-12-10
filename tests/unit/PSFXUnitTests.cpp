#include <algorithm>
#include <cfloat>
#include <clocale>
#include <cmath>
#include <limits>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <sys/resource.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include "PSFXBlocklist.h"
#include "PSFXCompiler.h"
#include "PSFXFrameSizes.h"
#include "PSFXImage.h"
#include "PSFXIni.h"
#include "PSFXKeys.h"
#include "PSFXLookRequest.h"
#include "PSFXPreset.h"
#include "PSFXSafety.h"
#include "PSFXTechniqueOrder.h"
#include "PSFXUniforms.h"

// Semantics of the ReShade FX layer that need no GPU: the preset and INI
// dialect, uniform values, and the compiler's guards against effects that
// would crash the game. Everything here runs on the CPU only.

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

bool near(float value, float expected) {
   return std::fabs(value - expected) <= 1.0e-5f * std::max(1.0f, std::fabs(expected));
}

fs::path g_scratch;

fs::path write_effect(const std::string &name, const std::string &source) {
   fs::path path = g_scratch / name;
   std::ofstream stream(path, std::ios::binary | std::ios::trunc);
   stream << source;

   return path;
}

PSFXCompileResult compile(const std::string &name, const std::string &source) {
   PSFXCompileRequest request;
   request.source_file = write_effect(name, source);
   request.msl_version = 301;

   return ps_fx_compile_on_large_stack(request);
}

std::string all_msl(const PSFXCompileResult &result) {
   std::string msl;

   for (const auto &entry : result.entry_points) {
      msl += entry.second.msl;
   }

   return msl;
}

const char *kFullscreenTriangle = R"(
void FullscreenVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD)
{
   texcoord.x = (id == 2) ? 2.0 : 0.0;
   texcoord.y = (id == 1) ? 2.0 : 0.0;
   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}
)";

void test_preset_list_merge() {
   auto unloaded_b = [](const std::string &entry) { return entry == "B@b.fx"; };

   std::vector<std::string> reordered = ps_fx_merge_preset_list({"A@a.fx", "B@b.fx", "C@c.fx"},
                                                                {"C@c.fx", "A@a.fx"}, unloaded_b);
   expect(reordered == std::vector<std::string>({"C@c.fx", "B@b.fx", "A@a.fx"}),
          "an effect still loading keeps its slot when the others are reordered");

   std::vector<std::string> added = ps_fx_merge_preset_list({"A@a.fx", "B@b.fx"}, {"A@a.fx", "D@d.fx"},
                                                            unloaded_b);
   expect(added == std::vector<std::string>({"A@a.fx", "B@b.fx", "D@d.fx"}),
          "a newly enabled technique goes after the kept entries");

   std::vector<std::string> dropped = ps_fx_merge_preset_list(
      {"A@a.fx", "Gone@a.fx", "C@c.fx"}, {"A@a.fx", "C@c.fx"}, [](const std::string &) { return false; });
   expect(dropped == std::vector<std::string>({"A@a.fx", "C@c.fx"}),
          "an entry nobody keeps is dropped and the known techniques close the gap");

   std::vector<std::string> nothing_known = ps_fx_merge_preset_list(
      {"A@a.fx", "B@b.fx"}, {}, [](const std::string &) { return true; });
   expect(nothing_known == std::vector<std::string>({"A@a.fx", "B@b.fx"}),
          "a save before any effect compiled keeps the whole list");
}

// A browser renames a second download of an effect file to "Name (1).fx", and a preset saved on
// that machine names the renamed file. The library holds "Name.fx", so the preset's entries and
// its settings section are read as that file, but only when the renamed file is not itself in
// the library and the preset does not also name the plain file.
void test_renamed_effect_files() {
   expect(ps_fx_strip_download_suffix("Zeal_RimLight (1).fx") == "Zeal_RimLight.fx", "a browser's (1) suffix is removed");
   expect(ps_fx_strip_download_suffix("Zeal_RimLight (12).fx") == "Zeal_RimLight.fx", "and so is a longer number");
   expect(ps_fx_strip_download_suffix("Zeal_RimLight.fx") == "Zeal_RimLight.fx", "a plain name is unchanged");
   expect(ps_fx_strip_download_suffix("Zeal_RimLight(1).fx") == "Zeal_RimLight(1).fx", "no space before the bracket is not a download suffix");
   expect(ps_fx_strip_download_suffix("Zeal_RimLight (copy).fx") == "Zeal_RimLight (copy).fx", "a word in the brackets is not one either");
   expect(ps_fx_strip_download_suffix("Zeal_RimLight 2.fx") == "Zeal_RimLight 2.fx", "a trailing number without brackets is another file");

   const char *preset_text = "Techniques=MXAO@qUINT_mxao.fx,RimLight@Zeal_RimLight (1).fx\n"
                             "TechniqueSorting=MXAO@qUINT_mxao.fx,RimLight@Zeal_RimLight (1).fx\n"
                             "\n"
                             "[Zeal_RimLight (1).fx]\n"
                             "Strength=1.800000\n"
                             "\n"
                             "[qUINT_mxao.fx]\n"
                             "MXAO_SAMPLE_RADIUS=2.500000\n";

   PSFXIni renamed;
   renamed.load_text(preset_text);
   std::vector<PSFXRenamedFile> changes = ps_fx_resolve_renamed_files(renamed, {"qUINT_mxao.fx", "Zeal_RimLight.fx"});

   std::vector<std::string> techniques;
   std::vector<std::string> sorting;
   float strength = 0.0f;
   renamed.get_strings("", "Techniques", techniques);
   renamed.get_strings("", "TechniqueSorting", sorting);
   renamed.get_floats("Zeal_RimLight.fx", "Strength", &strength, 1);

   std::vector<std::string> expected = {"MXAO@qUINT_mxao.fx", "RimLight@Zeal_RimLight.fx"};
   expect(techniques == expected, "the technique list names the library's file");
   expect(sorting == expected, "so does the sorting list");
   expect(strength == 1.8f, "the settings section moves to the library's file");
   expect(!renamed.has("Zeal_RimLight (1).fx", "Strength"), "and the old section is gone");
   expect(changes.size() == 1 && changes[0].preset_name == "Zeal_RimLight (1).fx" && changes[0].library_name == "Zeal_RimLight.fx",
          "the rename is reported once");

   PSFXIni exact;
   exact.load_text(preset_text);
   std::vector<PSFXRenamedFile> none = ps_fx_resolve_renamed_files(exact, {"qUINT_mxao.fx", "Zeal_RimLight (1).fx", "Zeal_RimLight.fx"});
   exact.get_strings("", "Techniques", techniques);
   expect(none.empty() && techniques[1] == "RimLight@Zeal_RimLight (1).fx", "a library that holds the renamed file as it is keeps it");

   PSFXIni missing;
   missing.load_text(preset_text);
   std::vector<PSFXRenamedFile> absent = ps_fx_resolve_renamed_files(missing, {"qUINT_mxao.fx"});
   missing.get_strings("", "Techniques", techniques);
   expect(absent.empty() && techniques[1] == "RimLight@Zeal_RimLight (1).fx", "a file the library does not have stays as the preset wrote it");

   PSFXIni both;
   both.load_text("Techniques=RimLight@Zeal_RimLight.fx,RimLight@Zeal_RimLight (1).fx\n"
                  "\n"
                  "[Zeal_RimLight.fx]\n"
                  "Strength=1.000000\n"
                  "\n"
                  "[Zeal_RimLight (1).fx]\n"
                  "Strength=3.000000\n");
   std::vector<PSFXRenamedFile> kept_apart = ps_fx_resolve_renamed_files(both, {"Zeal_RimLight.fx"});
   both.get_strings("", "Techniques", techniques);
   both.get_floats("Zeal_RimLight.fx", "Strength", &strength, 1);
   expect(kept_apart.empty() && techniques[1] == "RimLight@Zeal_RimLight (1).fx" && strength == 1.0f,
          "a preset that names both files is not merged");

   PSFXIni plain;
   plain.load_text("Techniques=MXAO@qUINT_mxao.fx\n\n[qUINT_mxao.fx]\nMXAO_SAMPLE_RADIUS=2.500000\n");
   expect(ps_fx_resolve_renamed_files(plain, {"qUINT_mxao.fx"}).empty(), "a preset with no renamed file is left alone");
}

void test_ini_dialect() {
   PSFXIni ini;
   ini.load_text("\xEF\xBB\xBF"
                 "Techniques=SMAA@SMAA.fx,MXAO@qUINT_mxao.fx\n"
                 "; a comment\n"
                 "# another\n"
                 "// and another\n"
                 "PreprocessorDefinitions=A=1,B=2\n"
                 "\n"
                 "[qUINT_mxao.fx]\n"
                 "MXAO_SAMPLE_RADIUS=2.500000\n"
                 "Text=Hello,, world\n"
                 "Repeated=1\n"
                 "Repeated=2\n"
                 "Color=4.0,2.0\n"
                 "Huge=100000.000000\n");

   std::vector<std::string> techniques;
   expect(ini.get_strings("", "Techniques", techniques) && techniques.size() == 2
             && techniques[0] == "SMAA@SMAA.fx",
          "a byte order mark is skipped and global keys split on commas");
   expect(!ini.has("", "; a comment") && !ini.has("", "# another"), "comment lines are not keys");

   std::vector<std::pair<std::string, std::string>> definitions;
   expect(ini.get_definitions("", "PreprocessorDefinitions", definitions) && definitions.size() == 2
             && definitions[1].first == "B" && definitions[1].second == "2",
          "definitions split into name and value");

   std::string text;
   expect(ini.get_string("qUINT_mxao.fx", "Text", text) && text == "Hello, world", "',,' is a literal comma");

   std::vector<std::string> repeated;
   expect(ini.get_strings("qUINT_mxao.fx", "Repeated", repeated) && repeated.size() == 2,
          "a repeated key appends");

   float color[4] = {9.0f, 9.0f, 9.0f, 9.0f};
   expect(ini.get_floats("qUINT_mxao.fx", "Color", color, 4) && near(color[0], 4.0f) && near(color[1], 2.0f)
             && color[2] == 0.0f && color[3] == 0.0f,
          "missing components read as zero and HDR values are kept");

   float huge = 0.0f;
   expect(ini.get_floats("qUINT_mxao.fx", "Huge", &huge, 1) && near(huge, 100000.0f), "values are never clamped");

   // A locale that writes decimals with a comma must not change parsing.
   const char *previous = std::setlocale(LC_NUMERIC, nullptr);
   std::string saved_locale = previous != nullptr ? previous : "C";
   bool comma_locale = std::setlocale(LC_NUMERIC, "de_DE.UTF-8") != nullptr
      || std::setlocale(LC_NUMERIC, "de_DE") != nullptr;
   float radius = 0.0f;
   expect(ini.get_floats("qUINT_mxao.fx", "MXAO_SAMPLE_RADIUS", &radius, 1) && near(radius, 2.5f),
          "numbers parse the same under a comma-decimal locale");
   PSFXIni written;
   written.set_floats("s", "v", &radius, 1);
   expect(written.to_text().find("2.5") != std::string::npos, "numbers are written with a point under any locale");
   std::setlocale(LC_NUMERIC, saved_locale.c_str());
   (void)comma_locale;

   PSFXIni round_trip;
   round_trip.load_text(ini.to_text());
   expect(round_trip.get_string("qUINT_mxao.fx", "Text", text) && text == "Hello, world",
          "an escaped comma survives a save and load");
}

// Saves of one file from two threads at once each finish, and the file ends
// as one of them wrote it, never a mix. Large values widen the overlap.
void test_overlapping_saves() {
   fs::path path = g_scratch / "Overlapping.ini";
   PSFXIni first;
   PSFXIni second;

   first.set_string("GENERAL", "Writer", "first");
   first.set_string("GENERAL", "Padding", std::string(50000, 'a'));
   second.set_string("GENERAL", "Writer", "second");
   second.set_string("GENERAL", "Padding", std::string(10000, 'b'));

   int failed_saves = 0;
   int mixed_files = 0;

   for (int round = 0; round < 100; round++) {
      bool first_saved = false;
      bool second_saved = false;
      std::thread one([&] { first_saved = first.save_file(path); });
      std::thread two([&] { second_saved = second.save_file(path); });

      one.join();
      two.join();
      failed_saves += (first_saved ? 0 : 1) + (second_saved ? 0 : 1);

      std::ifstream stream(path, std::ios::binary);
      std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
      bool is_whole = text == first.to_text() || text == second.to_text();
      mixed_files += is_whole ? 0 : 1;
   }

   expect(failed_saves == 0, "overlapping saves of one file all succeed (" + std::to_string(failed_saves) + " failed)");
   expect(mixed_files == 0, "overlapping saves leave one writer's whole file (" + std::to_string(mixed_files) + " mixed)");

   size_t leftovers = 0;

   for (const fs::directory_entry &entry : fs::directory_iterator(g_scratch)) {
      leftovers += entry.path().filename().string().find(".partial") != std::string::npos ? 1 : 0;
   }

   expect(leftovers == 0, "overlapping saves leave no staging files");
}

// Float literals read as the nearest float, whatever the process locale.
void test_float_literals() {
   const std::string source = std::string(kFullscreenTriangle) + R"(
uniform float Tenth = 0.1;
uniform float Largest = 3.4028235e38;
uniform float Smallest = 1.17549435e-38;
uniform float Suffixed = 2.5f;
float4 LiteralPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return Tenth + Largest * 0.0 + Smallest + Suffixed;
}
technique Literals { pass { VertexShader = FullscreenVS; PixelShader = LiteralPS; } }
)";
   const std::pair<const char *, float> expected[] = {
      {"Tenth", 0.1f}, {"Largest", 3.4028235e38f}, {"Smallest", 1.17549435e-38f}, {"Suffixed", 2.5f},
   };

   const char *previous = std::setlocale(LC_NUMERIC, nullptr);
   std::string saved_locale = previous != nullptr ? previous : "C";
   bool comma_locale = std::setlocale(LC_NUMERIC, "de_DE.UTF-8") != nullptr;
   PSFXCompileResult result = compile("FloatLiterals.fx", source);
   std::setlocale(LC_NUMERIC, saved_locale.c_str());
   (void)comma_locale;

   expect(result.success, "the float literal effect compiles: " + result.errors);

   for (const auto &item : expected) {
      auto found = std::find_if(result.module.uniforms.begin(), result.module.uniforms.end(),
                                [&item](const reshadefx::uniform &uniform) { return uniform.name == item.first; });
      bool exact = found != result.module.uniforms.end() && found->has_initializer_value
         && found->initializer_value.as_float[0] == item.second;

      expect(exact, std::string("the literal of ") + item.first + " reads as the nearest float");
   }
}

// The depth encoder reads each RESHADE_DEPTH_* macro as the effect's own code
// evaluates it, so an expression, a suffix or another macro's name gives the
// same number, and a value that isn't a number is reported, not replaced.
// ReShade.ini paths as people write them by hand on a Mac: "~" for the home
// folder, pasted with quotes, or copied from Windows with backslashes. The runtime
// and the clip renderer resolve them through the same function.
void test_ini_paths() {
   const fs::path base = "/Library/Application Support/PrismShade";
   bool recursive = true;

   expect(ps_fx_resolve_ini_path("~/Shaders", base, "/Users/star", recursive) == fs::path("/Users/star/Shaders"),
          "~ reads as the home folder");
   expect(!recursive, "a plain path is not recursive");

   expect(ps_fx_resolve_ini_path("~", base, "/Users/star", recursive) == fs::path("/Users/star"),
          "~ alone is the home folder");

   expect(ps_fx_resolve_ini_path(" \"~/Shaders/**\" ", base, "/Users/star/", recursive)
             == fs::path("/Users/star/Shaders"),
          "quotes and spaces around a path are dropped");
   expect(recursive, "a trailing ** still marks a recursive search");

   expect(ps_fx_resolve_ini_path("'.\\Shaders\\'", base, "/Users/star", recursive) == base / "Shaders",
          "single quotes and Windows separators read the same as before");
   expect(!recursive, "a quoted Windows path is not recursive");

   expect(ps_fx_resolve_ini_path("~/Shaders", base, nullptr, recursive) == base / "~/Shaders",
          "without a home folder ~ stays a relative name");
   expect(ps_fx_resolve_ini_path("~/Shaders", base, "", recursive) == base / "~/Shaders",
          "an empty home folder leaves ~ alone");
   expect(ps_fx_resolve_ini_path("~star/Shaders", base, "/Users/star", recursive) == base / "~star/Shaders",
          "another account's ~name is not expanded");

   expect(ps_fx_resolve_ini_path("", base, "/Users/star", recursive) == base, "an empty entry is the base folder");
   expect(ps_fx_resolve_ini_path("/Volumes/FX", base, "/Users/star", recursive) == fs::path("/Volumes/FX"),
          "an absolute path stays as written");
}

void test_depth_definitions_fold() {
   const std::string source = std::string(kFullscreenTriangle) + R"(
#ifndef RESHADE_DEPTH_LINEARIZATION_FAR_PLANE
   #define RESHADE_DEPTH_LINEARIZATION_FAR_PLANE 1000.0
#endif
#ifndef RESHADE_DEPTH_INPUT_IS_REVERSED
   #define RESHADE_DEPTH_INPUT_IS_REVERSED 1
#endif
uniform float FarUniform = 500.0;
float4 FarPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return RESHADE_DEPTH_INPUT_IS_REVERSED ? RESHADE_DEPTH_LINEARIZATION_FAR_PLANE / 1000.0 : 0.0;
}
technique Far { pass { VertexShader = FullscreenVS; PixelShader = FarPS; } }
)";
   struct Case {
      std::vector<std::pair<std::string, std::string>> definitions;
      float far_plane;
      bool resolved;
      const char *label;
   };

   const Case cases[] = {
      {{}, 1000.0f, true, "the ReShade.fxh default"},
      {{{"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "500.0"}}, 500.0f, true, "a number"},
      {{{"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "(250*2)"}}, 500.0f, true, "an expression"},
      {{{"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "500.0f"}}, 500.0f, true, "a float suffix"},
      {{{"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "MY_FAR"}, {"MY_FAR", "(1000/2)"}}, 500.0f, true, "another macro"},
      {{{"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "(1000/3)"}}, 333.0f, true, "integer division as in the shader"},
      {{{"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "FarUniform"}}, 0.0f, false, "a uniform, known only on the GPU"},
   };

   for (const Case &item : cases) {
      PSFXCompileRequest request;
      request.source_file = write_effect("DepthFold.fx", source);
      request.msl_version = 301;
      request.definitions = item.definitions;

      PSFXCompileResult result = ps_fx_compile_on_large_stack(request);
      auto found = std::find_if(result.depth_constants.begin(), result.depth_constants.end(),
                                [](const std::pair<std::string, float> &constant) {
                                   return constant.first == "RESHADE_DEPTH_LINEARIZATION_FAR_PLANE";
                                });
      bool unresolved = std::find(result.unresolved_depth_definitions.begin(), result.unresolved_depth_definitions.end(),
                                  "RESHADE_DEPTH_LINEARIZATION_FAR_PLANE") != result.unresolved_depth_definitions.end();

      if (item.resolved) {
         expect(result.success, std::string("the depth fold effect compiles with ") + item.label + ": " + result.errors);
         expect(found != result.depth_constants.end() && near(found->second, item.far_plane),
                std::string("the far plane folds to the shader's value for ") + item.label);
      } else {
         expect(result.success, std::string("the depth fold effect compiles with ") + item.label + ": " + result.errors);
         expect(unresolved && found == result.depth_constants.end(),
                std::string("the far plane is reported unresolved for ") + item.label);
      }
   }
}

void test_uniform_presets() {
   PSFXCompileResult result = compile("Uniforms.fx", std::string(R"(
uniform float3 Tint < ui_type = "color"; > = float3(1.0, 0.5, 0.25);
uniform float Radius < ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; > = 0.5;
uniform int Steps < ui_min = 1; ui_max = 16; > = 8;
uniform float Timer < source = "timer"; >;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * float4(Tint * Radius * Steps, 1.0) + Timer * 0.0;
}
technique Uniforms { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");

   expect(result.success, "the uniform test effect compiles: " + result.errors);

   if (!result.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(result.module);

   auto index_of = [&store](const std::string &name) {
      for (size_t index = 0; index < store.variables().size(); index++) {
         if (store.variables()[index].info.name == name) {
            return index;
         }
      }

      return store.variables().size();
   };

   size_t tint = index_of("Tint");
   size_t radius = index_of("Radius");
   size_t steps = index_of("Steps");
   size_t timer = index_of("Timer");
   expect(tint < store.variables().size() && radius < store.variables().size() && steps < store.variables().size(),
          "every uniform is listed");

   float values[4] = {};
   store.get_floats(tint, values, 3);
   expect(near(values[0], 1.0f) && near(values[1], 0.5f) && near(values[2], 0.25f), "defaults are applied");

   PSFXIni preset;
   preset.load_text("[Uniforms.fx]\nTint=8.0,4.0\nRadius=250.0\nSteps=-3\nTimer=5\n");
   store.load_preset(preset, "Uniforms.fx");

   store.get_floats(tint, values, 3);
   expect(near(values[0], 8.0f) && near(values[1], 4.0f) && values[2] == 0.0f,
          "HDR colors load unclamped and missing components read zero");
   store.get_floats(radius, values, 1);
   expect(near(values[0], 250.0f), "a value past ui_max loads unclamped");
   int32_t step_value = 0;
   store.get_ints(steps, &step_value, 1);
   expect(step_value == -3, "a value below ui_min loads unclamped");

   PSFXIni saved;
   store.save_preset(saved, "Uniforms.fx");
   expect(saved.has("Uniforms.fx", "Tint") && saved.has("Uniforms.fx", "Radius"), "saved uniforms are written");
   expect(timer >= store.variables().size() || !saved.has("Uniforms.fx", "Timer"),
          "special uniforms such as timer are not saved");

   PSFXIni reloaded;
   reloaded.load_text(saved.to_text());
   PSFXUniformStore again;
   again.assign(result.module);
   again.load_preset(reloaded, "Uniforms.fx");
   again.get_floats(radius, values, 1);
   expect(near(values[0], 250.0f), "unclamped values survive a save and load");

   // A float read or written as an int saturates, and NaN reads as zero, where
   // a plain cast is undefined behavior; ARM64 gives the same values.
   const float huge[1] = {6.0e27f};
   again.set_floats(steps, huge, 1);
   again.get_ints(steps, &step_value, 1);
   expect(step_value == 2147483647, "a float too large for an int uniform saturates");

   const float nan[1] = {std::nanf("")};
   again.set_floats(steps, nan, 1);
   again.get_ints(steps, &step_value, 1);
   expect(step_value == 0, "NaN written to an int uniform reads as zero");

   again.set_floats(radius, huge, 1);
   again.get_ints(radius, &step_value, 1);
   expect(step_value == 2147483647, "a float uniform too large to read as an int saturates");

   // A NaN or infinite float, typed in the game or hand-written in a preset,
   // is held to zero or the float's limit rather than reaching the shader.
   const float infinite[1] = {std::numeric_limits<float>::infinity()};
   again.set_floats(radius, infinite, 1);
   again.get_floats(radius, values, 1);
   expect(values[0] == FLT_MAX, "an infinite float uniform is held to the float's limit");

   again.set_floats(radius, nan, 1);
   again.get_floats(radius, values, 1);
   expect(values[0] == 0.0f, "NaN written to a float uniform reads as zero");

   PSFXIni unreal;
   unreal.load_text("[Uniforms.fx]\nTint=nan,inf,-inf\nRadius=1e999\n");
   again.load_preset(unreal, "Uniforms.fx");
   again.get_floats(tint, values, 3);
   expect(values[0] == 0.0f && values[1] == FLT_MAX && values[2] == -FLT_MAX,
          "nan and inf in a preset load as zero and the float's limits");
   again.get_floats(radius, values, 1);
   expect(values[0] == FLT_MAX, "a preset value past the float range loads as the float's limit");

   PSFXCompileResult annotated = compile("Annotated.fx", R"(
uniform uint Level < ui_min = -1.0; ui_max = 1.0e30; > = 1;
)");
   const std::vector<reshadefx::annotation> *annotations =
      annotated.module.uniforms.empty() ? nullptr : &annotated.module.uniforms.front().annotations;
   expect(annotations != nullptr && ps_fx_annotation_uint(*annotations, "ui_min", 0, 7u) == 0u
             && ps_fx_annotation_uint(*annotations, "ui_max") == 4294967295u
             && ps_fx_annotation_int(*annotations, "ui_max") == 2147483647,
          "float annotations read as integers saturate: " + annotated.errors);
}

void test_compiler_guards() {
   PSFXCompileResult recursive = compile("Recursive.fx", std::string(R"(
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
float Depth(float x) { return x <= 0.0 ? 0.0 : Depth(x - 1.0) + 1.0; }
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target { return Depth(texcoord.x); }
technique Recursive { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");
   expect(!recursive.success && recursive.errors.find("X3500") != std::string::npos,
          "recursion fails with X3500 instead of overflowing the stack");

   std::string nested = "void f() {";

   for (int level = 0; level < 20000; level++) {
      nested += "{";
   }

   for (int level = 0; level < 20000; level++) {
      nested += "}";
   }

   PSFXCompileResult deep = compile("Deep.fx", nested + "}\n");
   expect(!deep.success && deep.errors.find("nesting is deeper") != std::string::npos,
          "deep nesting fails with an error instead of overflowing the stack");

   PSFXCompileResult truncated = compile("Truncated.fx", "void f(){switch(0){default: break;");
   expect(!truncated.success && truncated.errors.find("end of file in switch") != std::string::npos,
          "a file ending inside a switch is a syntax error");

   // Wrapping is two's complement, shift counts are taken modulo 32, and
   // x / -1 is -x, so each condition below holds exactly when evaluation is
   // defined; before, each one was undefined behavior.
   PSFXCompileResult overflow = compile("Overflow.fx", R"(
#if (2147483647 + 1) < 0 && ((-2147483647 - 1) / -1) < 0 && (1 << 33) == 2 && 99999999999999999999999 != 0
uniform float Wrapped;
#else
uniform float NotWrapped;
#endif
)");
   bool wrapped = !overflow.module.uniforms.empty() && overflow.module.uniforms.front().name == "Wrapped";
   expect(wrapped, "#if arithmetic wraps instead of overflowing: " + overflow.errors);

   // A global initializer that is not constant emits code before the parser
   // rejects it. Before any function had been parsed, that code went through a
   // null block and took the process down.
   const char *const non_constant_globals[] = {
      "static float Base = 1.0;\nstatic float Scaled = Base * 2.0;\n",
      "static float2 Base = float2(1.0, 2.0);\nstatic float Picked = (Base.x > 0) ? 1.0 : 2.0;\n",
      "static const float Weights[2] = { 1.0, 2.0 };\nuniform int Index;\nstatic float Weight = Weights[Index];\n",
   };

   for (const char *source : non_constant_globals) {
      PSFXCompileResult rejected = compile("NonConstant.fx", source);
      expect(!rejected.success && rejected.errors.find("X3011") != std::string::npos,
             "a global initializer that is not constant fails with X3011: " + rejected.errors);
   }

   // A pass shader without semantics reached the location lookup with an
   // empty semantic, which read from before the string.
   PSFXCompileResult unsemantic = compile("Unsemantic.fx", std::string(R"(
float4 Helper(float2 uv) { return uv.xyxy; }
)") + kFullscreenTriangle + R"(
technique Unsemantic { pass { VertexShader = FullscreenVS; PixelShader = Helper; } }
)");
   expect(!unsemantic.success && unsemantic.errors.find("X3502") != std::string::npos,
          "a pass shader without semantics fails with X3502: " + unsemantic.errors);

   // Constant folding saturates floats cast to int, takes shift counts modulo
   // 32, and survives an exponent too long for 'long long'; each was undefined
   // behavior before. The values match what D3D and the ARM64 instructions give.
   PSFXCompileResult folded = compile("Folded.fx", R"(
uniform int Saturated = 3.0e38 * 10.0;
uniform int SaturatedLow = -3.0e38 * 10.0;
uniform uint ShiftedLeft = 1u << 42;
uniform int ShiftedRight = -64 >> 33;
uniform float LongExponent = 1.0e99999999999999999999;
)");
   auto folded_value = [&folded](const std::string &name) {
      for (const reshadefx::uniform &uniform : folded.module.uniforms) {
         if (uniform.name == name) {
            return uniform.initializer_value;
         }
      }

      return reshadefx::constant();
   };

   expect(folded.success && folded.module.uniforms.size() == 5, "the folding effect compiles: " + folded.errors);
   expect(folded_value("Saturated").as_int[0] == 2147483647, "a float above the int range saturates");
   expect(folded_value("SaturatedLow").as_int[0] == -2147483647 - 1, "a float below the int range saturates");
   expect(folded_value("ShiftedLeft").as_uint[0] == 1024u, "a left shift by 42 shifts by 10");
   expect(folded_value("ShiftedRight").as_int[0] == -32, "a right shift by 33 shifts by 1");

   PSFXCompileResult guarded = compile("Guarded.fx", std::string(R"(
uniform float4 Weights[4] = { float4(1, 0, 0, 0), float4(0, 1, 0, 0), float4(0, 0, 1, 0), float4(0, 0, 0, 1) };
uniform int Pick = 7;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
texture OutTex { Width = 64; Height = 64; Format = RGBA8; };
storage Out { Texture = OutTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2Dfetch(BackBuffer, int2(position.xy) + 4096) * Weights[Pick];
}
void WriteCS(uint3 id : SV_DispatchThreadID) { tex2Dstore(Out, int2(id.xy) - 8, float4(1, 1, 1, 1)); }
technique Guarded
{
   pass { ComputeShader = WriteCS<8, 8>; DispatchSizeX = 8; DispatchSizeY = 8; }
   pass { VertexShader = FullscreenVS; PixelShader = MainPS; }
}
)");
   std::string msl = all_msl(guarded);
   expect(guarded.success, "the bounds test effect compiles: " + guarded.errors);
   expect(msl.find("ps_fx_read(") != std::string::npos, "texel fetches go through the bounds check");
   expect(msl.find("ps_fx_write(") != std::string::npos, "storage writes go through the bounds check");
   expect(msl.find("min(uint(") != std::string::npos && msl.find("uint(3))") != std::string::npos,
          "a dynamic uniform array index is clamped to the last element");
}

// An include is looked up beside the file that includes it before the
// search paths, also right after a nested header found in a search path that
// ends without a newline. Effect libraries ship different headers with the
// same name, so the wrong lookup order breaks real effects.
void test_include_resolution() {
   fs::path effect_folder = g_scratch / "effect";
   fs::path nested_folder = effect_folder / "inc";
   fs::path other_folder = g_scratch / "other";
   std::error_code error;
   fs::create_directories(nested_folder, error);
   fs::create_directories(other_folder, error);

   auto write = [](const fs::path &path, const std::string &text) {
      std::ofstream stream(path, std::ios::binary | std::ios::trunc);
      stream << text;
   };

   // The nested header ends without a newline, as real ones do.
   write(effect_folder / "Shared.fxh", "#pragma once\n#define FROM_SHARED 1\n");
   write(nested_folder / "Nested.fxh", "#pragma once\n#include \"Shared.fxh\"\nfloat Nested() { return 1.0; }");
   write(effect_folder / "Common.fxh", "uniform float BesideEffect;\n");
   write(other_folder / "Common.fxh", "uniform float FromOtherLibrary;\n");
   write(effect_folder / "Main.fx",
         "#include \"Shared.fxh\"\n\n#include \"Nested.fxh\"\n#include \"Common.fxh\"\n");

   PSFXCompileRequest request;
   request.source_file = effect_folder / "Main.fx";
   request.include_paths = {other_folder, nested_folder, effect_folder};
   request.msl_version = 301;

   PSFXCompileResult result = ps_fx_compile_on_large_stack(request);
   bool beside = !result.module.uniforms.empty() && result.module.uniforms.front().name == "BesideEffect";
   expect(beside, "an include beside the effect wins over a search path: " + result.errors);
}

// HLSL lets a pixel shader read SV_Position into fewer than four components,
// as in NTSC_XOT.fx; SPIR-V requires FragCoord to be a float4, so only its
// leading components may reach the parameter.
void test_narrow_position_input() {
   PSFXCompileResult result = compile("NarrowPosition.fx", std::string(R"(
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
void ScalarPS(in float pos : SV_POSITION, in float2 texcoord : TEXCOORD, out float4 color : SV_Target)
{
   color = tex2D(BackBuffer, texcoord) * frac(pos * 0.5);
}
float4 PairPS(float2 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * pos.y;
}
technique Narrow
{
   pass { VertexShader = FullscreenVS; PixelShader = ScalarPS; }
   pass { VertexShader = FullscreenVS; PixelShader = PairPS; }
}
)");
   std::string msl = all_msl(result);
   expect(result.success, "a narrow SV_Position input compiles: " + result.errors);
   expect(msl.find("gl_FragCoord.x") != std::string::npos, "a scalar position reads the x component");
   expect(msl.find("gl_FragCoord.xy") != std::string::npos, "a float2 position reads x and y");
   expect(msl.find("= gl_FragCoord;") == std::string::npos, "no float4 position is assigned whole to a narrower value");
}

// ReShade's Performance Mode turns every uniform with an initializer into a
// constant holding the preset's value, and the Metal compiler folds it. A
// uniform without an initializer, such as a "source" uniform, stays live.
void test_performance_mode() {
   const std::string source = std::string(R"(
uniform float Strength < ui_type = "slider"; > = 1.0;
uniform float3 Tint = float3(1.0, 1.0, 1.0);
uniform int Steps = 4;
uniform bool Invert = false;
uniform float Timer < source = "timer"; >;
#if __RESHADE_PERFORMANCE_MODE__
uniform float PerformanceModeOn;
#endif
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float3 color = tex2D(BackBuffer, texcoord).rgb * Tint * Strength;
   [loop] for (int step = 0; step < Steps; step++) { color *= 0.9 + 0.01 * Timer; }
   return float4(Invert ? 1.0 - color : color, 1.0);
}
technique Performance { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)";

   PSFXCompileResult live = compile("Live.fx", source);
   expect(live.success && live.module.uniforms.size() == 5 && live.module.spec_constants.empty(),
          "without Performance Mode every uniform stays live: " + live.errors);

   const float strength = 0.625f;
   const float tint[3] = {0.25f, 0.5f, 0.75f};
   const uint32_t invert = 1;

   PSFXCompileRequest request;
   request.source_file = write_effect("Performance.fx", source);
   request.msl_version = 301;
   request.performance_mode = true;
   request.preset_section = "Performance.fx";
   request.preset.set_floats("Performance.fx", "Strength", &strength, 1);
   request.preset.set_floats("Performance.fx", "Tint", tint, 3);
   request.preset.set_uints("Performance.fx", "Invert", &invert, 1);

   PSFXCompileResult result = ps_fx_compile_on_large_stack(request);
   std::string msl = all_msl(result);
   expect(result.success, "the Performance Mode effect compiles: " + result.errors);

   std::vector<std::string> live_names;

   for (const reshadefx::uniform &uniform : result.module.uniforms) {
      live_names.push_back(uniform.name);
   }

   expect(live_names == std::vector<std::string>({"Timer", "PerformanceModeOn"}),
          "only uniforms without an initializer stay live, and __RESHADE_PERFORMANCE_MODE__ is 1");

   const std::vector<reshadefx::uniform> &constants = result.module.spec_constants;
   bool counted = constants.size() == 6;
   expect(counted, "one constant per component: " + std::to_string(constants.size()));

   if (counted) {
      expect(constants[0].name == "Strength" && near(constants[0].initializer_value.as_float[0], 0.625f),
             "a float takes its preset value");
      expect(near(constants[1].initializer_value.as_float[0], 0.25f)
                && near(constants[2].initializer_value.as_float[0], 0.5f)
                && near(constants[3].initializer_value.as_float[0], 0.75f),
             "each vector component takes its own preset component");
      expect(constants[4].name == "Steps" && constants[4].initializer_value.as_int[0] == 4,
             "a uniform the preset does not list keeps its initializer");
      expect(constants[5].name == "Invert" && constants[5].initializer_value.as_uint[0] == 1,
             "a bool takes its preset value");
   }

   expect(msl.find("function_constant") == std::string::npos,
          "the values are plain Metal constants, not function constants");
   expect(msl.find("0.625") != std::string::npos && msl.find("0.75") != std::string::npos,
          "the preset values are in the Metal source");

   // Each element of a scalar array is its own constant. Before, an element's
   // value was looked up as an instruction id, which read past the list.
   const std::string array_source = std::string(R"(
uniform float Weights[3] = { 1.0, 2.0, 3.0 };
uniform int Offsets[2] = { 5, 6 };
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * (Weights[0] + Weights[2]) + Offsets[1];
}
technique Arrays { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)";
   const float weights[3] = {0.25f, 0.5f, 0.75f};

   PSFXCompileRequest array_request;
   array_request.source_file = write_effect("Arrays.fx", array_source);
   array_request.msl_version = 301;
   array_request.performance_mode = true;
   array_request.preset_section = "Arrays.fx";
   array_request.preset.set_floats("Arrays.fx", "Weights", weights, 3);

   PSFXCompileResult arrays = ps_fx_compile_on_large_stack(array_request);
   const std::vector<reshadefx::uniform> &elements = arrays.module.spec_constants;
   bool array_counted = arrays.success && elements.size() == 5;
   expect(array_counted, "one constant per scalar array element: " + arrays.errors);

   if (array_counted) {
      expect(near(elements[0].initializer_value.as_float[0], 0.25f)
                && near(elements[1].initializer_value.as_float[0], 0.5f)
                && near(elements[2].initializer_value.as_float[0], 0.75f),
             "each array element takes its own preset value");
      expect(elements[3].initializer_value.as_int[0] == 5 && elements[4].initializer_value.as_int[0] == 6,
             "an array the preset does not list keeps its initializer");
   }
}

}  // namespace

// Toggle keys and "key" sources hold Windows virtual-key codes, as in ReShade,
// so a Windows preset's KeyTechnique=46,0,0,0 must fire on the Mac's C key.
void test_virtual_keys() {
   struct Case {
      uint16_t mac;
      uint32_t windows;
      const char *name;
   };

   const Case cases[] = {
      {0x00, 0x41, "A"}, {0x08, 0x43, "C"}, {0x06, 0x5A, "Z"}, {0x1D, 0x30, "0"}, {0x12, 0x31, "1"},
      {0x19, 0x39, "9"}, {0x7A, 0x70, "F1"}, {0x64, 0x77, "F8"}, {0x6F, 0x7B, "F12"}, {0x5A, 0x83, "F20"},
      {0x31, 0x20, "Space"}, {0x24, 0x0D, "Return"}, {0x4C, 0x0D, "keypad Enter"}, {0x30, 0x09, "Tab"},
      {0x35, 0x1B, "Escape"}, {0x33, 0x08, "Backspace"}, {0x75, 0x2E, "forward Delete"},
      {0x72, 0x2D, "Help as Insert"}, {0x73, 0x24, "Home"}, {0x77, 0x23, "End"}, {0x74, 0x21, "Page Up"},
      {0x79, 0x22, "Page Down"}, {0x7B, 0x25, "Left"}, {0x7E, 0x26, "Up"}, {0x7C, 0x27, "Right"},
      {0x7D, 0x28, "Down"}, {0x52, 0x60, "keypad 0"}, {0x5C, 0x69, "keypad 9"}, {0x43, 0x6A, "keypad *"},
      {0x45, 0x6B, "keypad +"}, {0x4E, 0x6D, "keypad -"}, {0x41, 0x6E, "keypad ."}, {0x4B, 0x6F, "keypad /"},
      {0x29, 0xBA, ";"}, {0x18, 0xBB, "="}, {0x2B, 0xBC, ","}, {0x1B, 0xBD, "-"}, {0x2F, 0xBE, "."},
      {0x2C, 0xBF, "/"}, {0x32, 0xC0, "`"}, {0x21, 0xDB, "["}, {0x2A, 0xDC, "\\"}, {0x1E, 0xDD, "]"},
      {0x27, 0xDE, "'"}, {0x38, 0xA0, "left Shift"}, {0x3C, 0xA1, "right Shift"}, {0x3B, 0xA2, "left Control"},
      {0x3E, 0xA3, "right Control"}, {0x3A, 0xA4, "left Option as Alt"}, {0x3D, 0xA5, "right Option as Alt"},
      {0x37, 0x5B, "left Command"}, {0x36, 0x5C, "right Command"}, {0x39, 0x14, "Caps Lock"},
   };

   for (const Case &item : cases) {
      uint32_t mapped = ps_fx_virtual_key_from_mac(item.mac);
      expect(mapped == item.windows, std::string("virtual key for ") + item.name + ": got " + std::to_string(mapped));
   }

   expect(ps_fx_virtual_key_from_mac(0x3F) == 0, "the fn key has no Windows code");
   expect(ps_fx_virtual_key_from_mac(0xFFFF) == 0, "unknown key codes map to nothing");

   // Every letter and digit, not only the samples: they are the common binds.
   const uint16_t letters[26] = {0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E,
                                 0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06};
   const uint16_t digits[10] = {0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19};

   for (uint32_t index = 0; index < 26; index++) {
      expect(ps_fx_virtual_key_from_mac(letters[index]) == 0x41 + index, "letter " + std::string(1, char('A' + index)));
   }

   for (uint32_t index = 0; index < 10; index++) {
      expect(ps_fx_virtual_key_from_mac(digits[index]) == 0x30 + index, "digit " + std::to_string(index));
   }
}

// ReShade's Generic Depth add-on reports through "bufready_depth" whether a
// depth buffer reaches the effects; unknown add-on sources stay zero.
void test_depth_ready_source() {
   PSFXCompileResult result = compile("DepthReady.fx", std::string(R"(
uniform bool HasDepth < source = "bufready_depth"; >;
uniform bool FromAddon < source = "mat_ViewProj_unknown"; >;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * (HasDepth ? 1.0 : 0.5) * (FromAddon ? 0.5 : 1.0);
}
technique DepthReady { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");

   expect(result.success, "the depth-ready test effect compiles: " + result.errors);

   if (!result.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(result.module);

   size_t has_depth = store.variables().size();
   size_t from_addon = store.variables().size();

   for (size_t index = 0; index < store.variables().size(); index++) {
      has_depth = store.variables()[index].info.name == "HasDepth" ? index : has_depth;
      from_addon = store.variables()[index].info.name == "FromAddon" ? index : from_addon;
   }

   expect(has_depth < store.variables().size() && from_addon < store.variables().size(), "both uniforms are listed");

   if (has_depth >= store.variables().size() || from_addon >= store.variables().size()) {
      return;
   }

   expect(store.variables()[has_depth].special == PSFXSpecial::depth_ready, "bufready_depth is a known source");
   expect(store.variables()[from_addon].special == PSFXSpecial::unknown, "an add-on source PrismShade lacks is unknown");

   PSFXFrameInputs inputs;
   uint32_t random_state = 1;
   uint32_t value = 7;

   inputs.depth_ready = true;
   store.update_specials(inputs, random_state);
   store.get_uints(has_depth, &value, 1);
   expect(value == 1, "bufready_depth reads true with depth");

   inputs.depth_ready = false;
   store.update_specials(inputs, random_state);
   store.get_uints(has_depth, &value, 1);
   expect(value == 0, "bufready_depth reads false without depth");

   store.get_uints(from_addon, &value, 1);
   expect(value == 0, "an unknown source reads zero");
}

// An uncompressed 4x4 RGBA DDS file. stb_image_dds skips the mipmaps by
// shifting the image size by the level, so a header claiming more levels than
// a texture can have is refused before decoding; without the mipmap flag the
// count is ignored, as stb ignores it.
std::string dds_file(uint32_t mip_count, bool mipmap_flag, uint32_t width = 4, uint32_t height = 4) {
   std::string data = "DDS ";
   auto put = [&data](uint32_t value) {
      for (int byte = 0; byte < 4; byte++) {
         data += static_cast<char>((value >> (8 * byte)) & 0xFF);
      }
   };

   put(124);
   put(0x1 | 0x2 | 0x4 | 0x1000 | 0x20000);
   put(height);
   put(width);
   put(16);
   put(0);
   put(mip_count);

   for (int reserved = 0; reserved < 11; reserved++) {
      put(0);
   }

   put(32);
   put(0x41);
   put(0);
   put(32);
   put(0x00FF0000);
   put(0x0000FF00);
   put(0x000000FF);
   put(0xFF000000);
   put(0x1000 | (mipmap_flag ? 0x400000 | 0x8 : 0));
   put(0);
   put(0);
   put(0);
   put(0);

   for (int level = 0, size = 4; level < 3; level++, size /= 2) {
      for (int texel = 0; texel < size * size; texel++) {
         put(0xFF102030);
      }
   }

   return data;
}

void test_dds_mip_levels() {
   PSFXImage image;
   std::string error;

   write_effect("Mipmapped.dds", dds_file(3, true));
   bool loaded = ps_fx_load_image(g_scratch / "Mipmapped.dds", reshadefx::texture_format::rgba8, image, error);
   expect(loaded && image.width == 4 && image.height == 4 && image.pixels.size() == 64,
          "a DDS file with three mipmap levels loads its first level: " + error);
   expect(loaded && image.pixels[0] == 0x10 && image.pixels[1] == 0x20 && image.pixels[2] == 0x30,
          "the first texel reads red, green and blue from the masks");

   write_effect("TooManyLevels.dds", dds_file(64, true));
   error.clear();
   loaded = ps_fx_load_image(g_scratch / "TooManyLevels.dds", reshadefx::texture_format::rgba8, image, error);
   expect(!loaded && error.find("mipmap levels") != std::string::npos,
          "a DDS header claiming 64 mipmap levels is refused: " + error);

   write_effect("UnflaggedLevels.dds", dds_file(64, false));
   error.clear();
   loaded = ps_fx_load_image(g_scratch / "UnflaggedLevels.dds", reshadefx::texture_format::rgba8, image, error);
   expect(loaded, "a mipmap count without the mipmap flag is ignored, as stb ignores it: " + error);

   // Only the header is large. stb reads zeros past the end of the file, so
   // it would decode a 1 GiB image before the texel limit refused it; the
   // peak resident memory shows whether it did.
   write_effect("HugeHeader.dds", dds_file(1, false, 16384, 16384));
   error.clear();

   struct rusage before = {};
   struct rusage after = {};
   getrusage(RUSAGE_SELF, &before);
   loaded = ps_fx_load_image(g_scratch / "HugeHeader.dds", reshadefx::texture_format::rgba8, image, error);
   getrusage(RUSAGE_SELF, &after);

   long grown_mib = (after.ru_maxrss - before.ru_maxrss) / (1024 * 1024);
   expect(!loaded && error.find("more texels") != std::string::npos,
          "a DDS header declaring 16384x16384 is refused: " + error);
   expect(grown_mib < 256, "a DDS header declaring 16384x16384 is refused before decoding (peak grew "
             + std::to_string(grown_mib) + " MiB)");
}

constexpr uint32_t kDdsRgb = 0x40;
constexpr uint32_t kDdsLuminance = 0x20000;
constexpr uint32_t kDdsAlphaPixels = 0x1;
constexpr uint32_t kDdsFourCC = 0x4;

struct DdsPixelFormat {
   uint32_t flags = 0;
   uint32_t four_cc = 0;
   uint32_t bit_count = 0;
   uint32_t masks[4] = {0, 0, 0, 0};
};

constexpr uint32_t kDdsCubemapAllFaces = 0x200 | 0xFC00;

DdsPixelFormat dds_masks(uint32_t flags, uint32_t bit_count, uint32_t red, uint32_t green, uint32_t blue,
                         uint32_t alpha) {
   DdsPixelFormat format;
   format.flags = flags;
   format.bit_count = bit_count;
   format.masks[0] = red;
   format.masks[1] = green;
   format.masks[2] = blue;
   format.masks[3] = alpha;

   return format;
}

DdsPixelFormat dds_dx10() {
   DdsPixelFormat format;
   format.flags = kDdsFourCC;
   format.four_cc = 'D' | ('X' << 8) | ('1' << 16) | ('0' << 24);

   return format;
}

DdsPixelFormat dds_dxt(char family) {
   DdsPixelFormat format;
   format.flags = kDdsFourCC;
   format.four_cc = 'D' | ('X' << 8) | ('T' << 16) | (static_cast<uint32_t>(family) << 24);

   return format;
}

// A DDS file with the given pixel format, followed by the DX10 header when the
// format names one and then the payload as given. More than one level sets the
// mipmap flag.
std::string dds_image(uint32_t width, uint32_t height, const DdsPixelFormat &format, uint32_t dxgi_format,
                      const std::string &payload, uint32_t levels = 1, uint32_t caps2 = 0) {
   std::string data = "DDS ";
   auto put = [&data](uint32_t value) {
      for (int byte = 0; byte < 4; byte++) {
         data += static_cast<char>((value >> (8 * byte)) & 0xFF);
      }
   };

   put(124);
   put(0x1 | 0x2 | 0x4 | 0x1000 | (levels > 1 ? 0x20000 : 0));
   put(height);
   put(width);
   put(0);
   put(0);
   put(levels);

   for (int reserved = 0; reserved < 11; reserved++) {
      put(0);
   }

   put(32);
   put(format.flags);
   put(format.four_cc);
   put(format.bit_count);

   for (uint32_t mask : format.masks) {
      put(mask);
   }

   put(0x1000 | (levels > 1 ? 0x400000 | 0x8 : 0) | (caps2 != 0 ? 0x8 : 0));
   put(caps2);
   put(0);
   put(0);
   put(0);

   if (dxgi_format != 0) {
      put(dxgi_format);
      put(3);
      put(0);
      put(1);
      put(0);
   }

   return data + payload;
}

std::string bytes_of(std::initializer_list<int> values) {
   std::string data;

   for (int value : values) {
      data += static_cast<char>(value);
   }

   return data;
}

std::string load_rgba(const std::string &name, const std::string &file) {
   PSFXImage image;
   std::string error;

   write_effect(name, file);

   if (!ps_fx_load_image(g_scratch / name, reshadefx::texture_format::rgba8, image, error)) {
      return "error: " + error;
   }

   return std::string(image.pixels.begin(), image.pixels.end());
}

std::string hex_of(const std::string &bytes) {
   static const char digits[] = "0123456789abcdef";
   std::string text;

   for (char character : bytes) {
      auto byte = static_cast<unsigned char>(character);
      text += digits[byte >> 4];
      text += digits[byte & 0xF];
   }

   return text;
}

void expect_rgba(const std::string &name, const std::string &file, std::initializer_list<int> expected,
                 const std::string &message) {
   std::string decoded = load_rgba(name, file);
   std::string wanted = bytes_of(expected);

   expect(decoded == wanted, message + " (got " + (decoded.rfind("error: ", 0) == 0 ? decoded : hex_of(decoded))
             + ", expected " + hex_of(wanted) + ")");
}

void test_dds_channel_layouts() {
   expect_rgba("Dx10Rgba8.dds",
               dds_image(2, 1, dds_dx10(), 28, bytes_of({255, 0, 0, 128, 0, 255, 0, 64})),
               {255, 0, 0, 128, 0, 255, 0, 64},
               "a DX10 RGBA8 texture keeps its channel order, alpha and stride");
   expect_rgba("Dx10Rg8.dds",
               dds_image(2, 1, dds_dx10(), 49, bytes_of({200, 100, 50, 25})),
               {200, 100, 0, 255, 50, 25, 0, 255},
               "a DX10 RG8 texture reads red and green, as Direct3D samples it");
   expect_rgba("Dx10R8.dds",
               dds_image(2, 1, dds_dx10(), 61, bytes_of({200, 50})),
               {200, 0, 0, 255, 50, 0, 0, 255},
               "a DX10 R8 texture reads red only, as Direct3D samples it");
   expect_rgba("Dx10Rg8Levels.dds",
               dds_image(2, 2, dds_dx10(), 49, bytes_of({1, 2, 3, 4, 5, 6, 7, 8, 9, 10}), 2),
               {1, 2, 0, 255, 3, 4, 0, 255, 5, 6, 0, 255, 7, 8, 0, 255},
               "a DX10 RG8 texture with a mipmap level loads its first level");

   expect_rgba("Abgr8.dds",
               dds_image(1, 1, dds_masks(kDdsRgb | kDdsAlphaPixels, 32, 0xFF, 0xFF00, 0xFF0000, 0xFF000000),
                         0, bytes_of({10, 20, 30, 40})),
               {10, 20, 30, 40},
               "a legacy texture with red in its first byte follows its masks");
   expect_rgba("Xrgb8.dds",
               dds_image(1, 1, dds_masks(kDdsRgb, 32, 0xFF0000, 0xFF00, 0xFF, 0), 0, bytes_of({30, 20, 10, 0})),
               {10, 20, 30, 255},
               "a legacy texture without an alpha mask is opaque");
   expect_rgba("Rgb565.dds",
               dds_image(2, 1, dds_masks(kDdsRgb, 16, 0xF800, 0x07E0, 0x001F, 0), 0,
                         bytes_of({0x00, 0xF8, 0xE0, 0x07})),
               {255, 0, 0, 255, 0, 255, 0, 255},
               "a legacy 5:6:5 texture expands each field to eight bits");
   expect_rgba("Argb1555.dds",
               dds_image(1, 1, dds_masks(kDdsRgb | kDdsAlphaPixels, 16, 0x7C00, 0x03E0, 0x001F, 0x8000), 0,
                         bytes_of({0x1F, 0x80})),
               {0, 0, 255, 255},
               "a one-bit alpha mask reads fully opaque");

   // ReShade's decoder reads these layouts the same way; effects depend on it.
   expect_rgba("Argb8.dds",
               dds_image(1, 1, dds_masks(kDdsRgb | kDdsAlphaPixels, 32, 0xFF0000, 0xFF00, 0xFF, 0xFF000000), 0,
                         bytes_of({30, 20, 10, 40})),
               {10, 20, 30, 40},
               "a legacy texture with blue in its first byte follows its masks");
   expect_rgba("Rgb8.dds",
               dds_image(1, 1, dds_masks(kDdsRgb, 24, 0xFF0000, 0xFF00, 0xFF, 0), 0, bytes_of({30, 20, 10})),
               {10, 20, 30, 255},
               "a legacy 24-bit texture follows its masks");
   expect_rgba("RedOnly8.dds",
               dds_image(2, 1, dds_masks(kDdsRgb, 8, 0xFF, 0, 0, 0), 0, bytes_of({77, 9})),
               {77, 77, 77, 255, 9, 9, 9, 255},
               "a legacy texture with only a red mask reads grey, as ReShade reads it");
   expect_rgba("Luminance8Alpha8.dds",
               dds_image(1, 1, dds_masks(kDdsLuminance | kDdsAlphaPixels, 16, 0xFF, 0, 0, 0xFF00), 0,
                         bytes_of({77, 128})),
               {77, 77, 77, 128},
               "a legacy luminance texture reads grey with its alpha");
   expect_rgba("NoMasks.dds",
               dds_image(1, 1, dds_masks(kDdsRgb, 32, 0, 0, 0, 0), 0, bytes_of({30, 20, 10, 40})),
               {10, 20, 30, 40},
               "a legacy texture without masks reads blue, green, red and alpha, as ReShade reads it");

   std::string wide = load_rgba("Wide64.dds", dds_image(1, 1, dds_masks(kDdsRgb, 64, 0, 0, 0, 0), 0,
                                                        bytes_of({1, 2, 3, 4, 5, 6, 7, 8})));
   expect(wide.rfind("error: ", 0) == 0, "a legacy texture with 64 bits per texel is refused: " + hex_of(wide));

   std::string gapped = load_rgba("GappedMask.dds", dds_image(1, 1, dds_masks(kDdsRgb, 32, 0xF0F0, 0, 0, 0), 0,
                                                              bytes_of({1, 2, 3, 4})));
   expect(gapped.rfind("error: ", 0) == 0, "a mask with a gap in it is refused: " + hex_of(gapped));
}

void expect_cut_short(const std::string &name, const std::string &file, const std::string &what) {
   std::string decoded = load_rgba(name, file);
   expect(decoded.find("ends before") != std::string::npos,
          "a " + what + " is refused: " + (decoded.rfind("error: ", 0) == 0 ? decoded : hex_of(decoded)));
}

// The whole file loads, so only the read that needs its last byte can refuse
// the file without it.
void expect_refused_when_cut(const std::string &name, const std::string &whole, const std::string &what) {
   std::string decoded = load_rgba(name, whole);
   expect(decoded.rfind("error: ", 0) != 0, "the whole " + what + " loads: " + decoded);
   expect_cut_short("Cut" + name, whole.substr(0, whole.size() - 1), what + " missing its last byte");
}

void test_dds_truncation() {
   DdsPixelFormat argb = dds_masks(kDdsRgb | kDdsAlphaPixels, 32, 0xFF0000, 0xFF00, 0xFF, 0xFF000000);
   std::string header = dds_image(1, 1, argb, 0, "");
   std::string dx10_header = dds_image(1, 1, dds_dx10(), 28, "");

   expect_cut_short("Header.dds", header.substr(0, header.size() - 1), "DDS header cut short");
   expect_cut_short("Dx10Header.dds", dx10_header.substr(0, dx10_header.size() - 1), "DX10 header cut short");
   expect_refused_when_cut("Legacy.dds", dds_image(1, 1, argb, 0, bytes_of({1, 2, 3, 4})), "legacy texture");
   expect_refused_when_cut("Dx10.dds", dds_image(2, 1, dds_dx10(), 49, bytes_of({1, 2, 3, 4})), "DX10 texture");
   expect_refused_when_cut("Cubemap.dds",
                           dds_image(1, 1, argb, 0, std::string(6 * 4, '\x40'), 1, kDdsCubemapAllFaces),
                           "cubemap");
   expect_refused_when_cut("Dxt1.dds", dds_image(8, 4, dds_dxt('1'), 0, std::string(16, '\x55')), "DXT1 texture");
   expect_refused_when_cut("Dxt5.dds", dds_image(4, 4, dds_dxt('5'), 0, std::string(16, '\x55')), "DXT5 texture");
   expect_refused_when_cut("Bc1.dds", dds_image(4, 4, dds_dx10(), 71, std::string(8, '\x55')), "BC1 texture");

   expect_cut_short("NoTexels.dds", header, "legacy header without its texels");

   // Mipmap levels are skipped, never decoded: a file cut off within the last
   // face's levels still holds every texel loaded, and ReShade loads it.
   std::string levels = load_rgba("ShortLevels.dds", dds_image(2, 2, argb, 0, std::string(16, '\x40'), 2));
   expect(levels == std::string(16, '\x40'), "a file missing only its last mipmap level loads its first: " + levels);
}

std::string ordered_labels(const std::vector<PSFXTechniqueOrderItem> &items) {
   std::string text;

   for (size_t index : ps_fx_technique_order(items)) {
      text += (text.empty() ? "" : ",") + std::to_string(items[index].effect) + "/" + items[index].label;
   }

   return text;
}

PSFXTechniqueOrderItem technique_at(size_t position, size_t effect, const std::string &label) {
   PSFXTechniqueOrderItem item;
   item.position = position;
   item.effect = effect;
   item.label = label;

   return item;
}

// Techniques the preset doesn't list keep their effect's declaration order, and
// effects are ordered by their first technique's label. The order must not depend
// on which effect loaded first: a comparison that kept an effect's techniques
// equal while ordering other effects' techniques between them by label gave
// std::stable_sort no consistent order.
void test_technique_order() {
   constexpr size_t kUnlisted = 9;
   std::vector<PSFXTechniqueOrderItem> a_first = {
      technique_at(kUnlisted, 0, "Z"), technique_at(kUnlisted, 0, "A"), technique_at(kUnlisted, 1, "M")};
   std::vector<PSFXTechniqueOrderItem> b_first = {
      technique_at(kUnlisted, 1, "M"), technique_at(kUnlisted, 0, "Z"), technique_at(kUnlisted, 0, "A")};

   expect(ordered_labels(a_first) == "1/M,0/Z,0/A",
          "unlisted effects sort by their first technique and keep declaration order: " + ordered_labels(a_first));
   expect(ordered_labels(b_first) == "1/M,0/Z,0/A",
          "the order does not depend on which effect loaded first: " + ordered_labels(b_first));

   std::vector<PSFXTechniqueOrderItem> listed = {
      technique_at(kUnlisted, 0, "Z"), technique_at(1, 0, "A"), technique_at(0, 1, "M"), technique_at(kUnlisted, 2, "B")};

   expect(ordered_labels(listed) == "1/M,0/A,2/B,0/Z",
          "listed techniques come first in the preset's order: " + ordered_labels(listed));

   std::vector<PSFXTechniqueOrderItem> same_label = {
      technique_at(kUnlisted, 3, "SAME"), technique_at(kUnlisted, 2, "SAME"), technique_at(kUnlisted, 3, "OTHER")};

   expect(ordered_labels(same_label) == "2/SAME,3/SAME,3/OTHER",
          "effects whose first labels match keep their load order apart: " + ordered_labels(same_label));
}

// ReShade's uniform toggle keys: a bool flips, a list steps to its next item and
// back to the first after the last, and only with the modifiers the key names.
void test_uniform_toggle_keys() {
   PSFXCompileResult result = compile("Keys.fx", std::string(R"(
uniform bool Flip < ui_label = "Flip"; > = false;
uniform int Mode < ui_type = "combo"; ui_items = "One\0Two\0Three\0"; > = 0;
uniform float Strength < ui_type = "slider"; > = 0.5;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * Strength + (Flip ? 1.0 : 0.0) * Mode;
}
technique Keys { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");

   expect(result.success, "the toggle key effect compiles: " + result.errors);

   if (!result.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(result.module);

   auto index_of = [&store](const std::string &name) {
      for (size_t index = 0; index < store.variables().size(); index++) {
         if (store.variables()[index].info.name == name) {
            return index;
         }
      }

      return store.variables().size();
   };

   size_t flip = index_of("Flip");
   size_t mode = index_of("Mode");
   size_t strength = index_of("Strength");

   PSFXIni preset;
   preset.load_text("[Keys.fx]\nKeyFlip=70,0,1,0\nKeyMode=77,0,0,0\nKeyStrength=83,0,0,0\n");
   store.load_preset(preset, "Keys.fx");

   PSFXFrameInputs shift_f;
   shift_f.has_input = true;
   shift_f.key_pressed[70] = true;
   shift_f.key_down[70] = true;
   shift_f.key_down[0x10] = true;

   PSFXFrameInputs plain_f;
   plain_f.has_input = true;
   plain_f.key_pressed[70] = true;
   plain_f.key_down[70] = true;

   PSFXFrameInputs m;
   m.has_input = true;
   m.key_pressed[77] = true;
   m.key_down[77] = true;

   PSFXFrameInputs s;
   s.has_input = true;
   s.key_pressed[83] = true;
   s.key_down[83] = true;

   uint32_t value = 0;
   std::vector<size_t> changed = store.press_toggle_keys(plain_f);
   store.get_uints(flip, &value, 1);
   expect(changed.empty() && value == 0, "F without the Shift its key names leaves Flip alone");

   changed = store.press_toggle_keys(shift_f);
   store.get_uints(flip, &value, 1);
   expect(changed.size() == 1 && changed[0] == flip && value == 1, "Shift+F turns Flip on");

   store.press_toggle_keys(shift_f);
   store.get_uints(flip, &value, 1);
   expect(value == 0, "Shift+F again turns Flip off");

   int32_t item = -1;
   std::string items;

   for (int press = 0; press < 4; press++) {
      store.press_toggle_keys(m);
      store.get_ints(mode, &item, 1);
      items += std::to_string(item);
   }

   expect(items == "1201", "M steps Mode through its three items and back to the first: " + items);

   float before = 0.0f;
   float after = 0.0f;
   store.get_floats(strength, &before, 1);
   changed = store.press_toggle_keys(s);
   store.get_floats(strength, &after, 1);
   expect(changed.empty() && after == before, "a slider takes no toggle key");
}

// A recompile that keeps every uniform's name, type and place takes the new
// annotations and defaults and keeps the values; one that changes a source does not.
void test_uniform_refresh() {
   auto module_with = [](const std::string &name, const std::string &declarations) {
      return compile(name, declarations + R"(
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)" + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * Strength + Clock * 0.0;
}
technique Refresh { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");
   };

   PSFXCompileResult before = module_with("RefreshBefore.fx", R"(
uniform float Strength < ui_label = "Before"; ui_max = 1.0; > = 0.25;
uniform float Clock < source = "timer"; >;
)");
   PSFXCompileResult relabelled = module_with("RefreshAfter.fx", R"(
uniform float Strength < ui_label = "After"; ui_max = 4.0; > = 0.75;
uniform float Clock < source = "timer"; >;
)");
   PSFXCompileResult resourced = module_with("RefreshSource.fx", R"(
uniform float Strength < ui_label = "After"; ui_max = 4.0; > = 0.75;
uniform float Clock < source = "random"; >;
)");

   expect(before.success && relabelled.success && resourced.success,
          "the refresh effects compile: " + before.errors + relabelled.errors + resourced.errors);

   if (!before.success || !relabelled.success || !resourced.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(before.module);

   float edited = 0.5f;
   store.set_floats(0, &edited, 1);

   bool refreshed = store.refresh(relabelled.module);
   float value = 0.0f;
   store.get_floats(0, &value, 1);

   expect(refreshed, "a recompile with the same layout refreshes");
   expect(ps_fx_annotation_string(store.variables()[0].info.annotations, "ui_label") == "After",
          "it takes the new label");
   expect(value == 0.5f, "it keeps the edited value");

   store.reset(0);
   store.get_floats(0, &value, 1);
   expect(value == 0.75f, "a reset goes to the new default");

   expect(!store.refresh(resourced.module), "a changed source is not refreshed in place");
   expect(store.variables()[1].special == PSFXSpecial::timer, "and leaves the store as it was");
}

void test_mouse_scaling() {
   PSFXFrameInputs inputs;
   inputs.mouse_x = 0.5f;
   inputs.mouse_y = 0.25f;
   inputs.mouse_delta_x = 0.1f;
   inputs.mouse_delta_y = -0.05f;

   ps_fx_scale_mouse_to_frame(inputs, 1920, 1018);

   expect(near(inputs.mouse_x, 960.0f) && near(inputs.mouse_y, 254.5f), "the cursor lands in frame pixels");
   expect(near(inputs.mouse_delta_x, 192.0f) && near(inputs.mouse_delta_y, -50.9f), "movement lands in frame pixels");
}

// A recording renders with the time it was captured at. Its random values come
// from the seed and the frame number, so an export that starts at another
// frame, or a preview that jumps, gives a frame the same values.
void test_frame_clock() {
   PSFXCompileResult result = compile("RecordedTime.fx", std::string(R"(
uniform float Timer < source = "timer"; >;
uniform uint FrameCount < source = "framecount"; >;
uniform int Noise < source = "random"; min = 0; max = 1000000; >;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * (Timer + FrameCount + Noise);
}
technique RecordedTime { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");

   expect(result.success, "the recorded-time test effect compiles: " + result.errors);

   if (!result.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(result.module);

   size_t timer = store.variables().size();
   size_t frame_count = store.variables().size();
   size_t noise = store.variables().size();

   for (size_t index = 0; index < store.variables().size(); index++) {
      const std::string &name = store.variables()[index].info.name;
      timer = name == "Timer" ? index : timer;
      frame_count = name == "FrameCount" ? index : frame_count;
      noise = name == "Noise" ? index : noise;
   }

   bool all_listed = timer < store.variables().size() && frame_count < store.variables().size()
      && noise < store.variables().size();
   expect(all_listed, "the timer, frame count and random uniforms are listed");

   if (!all_listed) {
      return;
   }

   auto render_frame = [&store](uint32_t seed, uint64_t frame_number) {
      PSFXFrameClock clock;
      clock.frame_number = frame_number;
      clock.frame_time_ms = 1000.0 / 60.0;
      clock.timer_ms = frame_number * 1000 / 60;
      clock.date[0] = 2026;
      clock.date[1] = 9;
      clock.date[2] = 29;
      clock.date[3] = 12 * 3600;
      clock.seed = seed;

      PSFXFrameInputs inputs;
      uint32_t random_state = ps_fx_apply_frame_clock(clock, inputs);
      store.update_specials(inputs, random_state);

      return inputs;
   };

   PSFXFrameInputs inputs = render_frame(7, 90);
   float timer_value = 0.0f;
   uint32_t frame_value = 0;
   store.get_floats(timer, &timer_value, 1);
   store.get_uints(frame_count, &frame_value, 1);
   expect(near(timer_value, 1500.0f) && frame_value == 90, "timer and frame count are the recording's");
   expect(inputs.date[0] == 2026 && inputs.date[2] == 29 && inputs.date[3] == 12 * 3600,
          "the date is the recording's");
   expect(near(static_cast<float>(inputs.frame_time_ms), 1000.0f / 60.0f), "the frame time is the recording's");

   int32_t jumped = 0;
   store.get_ints(noise, &jumped, 1);

   for (uint64_t frame = 0; frame <= 90; frame++) {
      render_frame(7, frame);
   }

   int32_t played = 0;
   store.get_ints(noise, &played, 1);
   expect(played == jumped, "a frame's random value is the same whether playback jumped to it or ran through "
             "the frames before it (" + std::to_string(jumped) + ", " + std::to_string(played) + ")");

   render_frame(7, 91);
   int32_t next_frame = 0;
   store.get_ints(noise, &next_frame, 1);
   render_frame(8, 90);
   int32_t other_seed = 0;
   store.get_ints(noise, &other_seed, 1);
   expect(next_frame != played && other_seed != played, "random values change with the frame and the seed");
}

// An export resets what effects carry between frames once every effect has
// built, so the frames drawn while builds finished, as many as the build time
// allowed, leave nothing behind.
void test_sources_reset() {
   PSFXCompileResult result = compile("SourcesReset.fx", std::string(R"(
uniform float2 Swing < source = "pingpong"; min = 0.0; max = 10.0; step = 2.0; >;
uniform float Strength < ui_type = "slider"; > = 0.25;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * Swing.x * Strength;
}
technique SourcesReset { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");

   expect(result.success, "the sources-reset test effect compiles: " + result.errors);

   if (!result.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(result.module);

   size_t swing = store.variables().size();
   size_t strength = store.variables().size();

   for (size_t index = 0; index < store.variables().size(); index++) {
      swing = store.variables()[index].info.name == "Swing" ? index : swing;
      strength = store.variables()[index].info.name == "Strength" ? index : strength;
   }

   bool both_listed = swing < store.variables().size() && strength < store.variables().size();
   expect(both_listed, "the pingpong and slider uniforms are listed");

   if (!both_listed) {
      return;
   }

   float preset_strength = 0.75f;
   store.set_floats(strength, &preset_strength, 1);

   PSFXFrameInputs inputs;
   inputs.frame_time_ms = 500.0;
   uint32_t random_state = 1;
   store.update_specials(inputs, random_state);
   store.update_specials(inputs, random_state);

   float swung[2] = {};
   store.get_floats(swing, swung, 2);
   expect(near(swung[0], 2.0f), "pingpong moves 2 a second over two half-second frames (" +
                                   std::to_string(swung[0]) + ")");

   store.reset_sources();

   float reset[2] = {1.0f, 1.0f};
   float kept_strength = 0.0f;
   store.get_floats(swing, reset, 2);
   store.get_floats(strength, &kept_strength, 1);
   expect(reset[0] == 0.0f && reset[1] == 0.0f, "pingpong starts over after the reset");
   expect(near(kept_strength, 0.75f), "the preset's value survives the reset");

   PSFXUniformStore fresh;
   fresh.assign(result.module);

   uint32_t fresh_random = 1;
   uint32_t reset_random = 1;
   float fresh_swing[2] = {};
   float reset_swing[2] = {};
   fresh.update_specials(inputs, fresh_random);
   store.update_specials(inputs, reset_random);
   fresh.get_floats(swing, fresh_swing, 2);
   store.get_floats(swing, reset_swing, 2);
   expect(fresh_swing[0] == reset_swing[0] && fresh_swing[1] == reset_swing[1],
          "the first frame after the reset moves pingpong as the first frame after a build does");
}

// A tester's full-screen frame, the third size of a session, was dropped the
// moment it was added, so effects never built there and its frame resources
// were made again on every frame.
void test_frame_sizes_kept() {
   expect(ps_fx_frame_size_to_drop({5, 0}, 1, 2) == SIZE_MAX, "two sizes fit without dropping one");

   size_t full_screen = ps_fx_frame_size_to_drop({7, 9, 0}, 2, 2);
   expect(full_screen == 0, "a third size stays and the least recently used other size goes "
             "(dropped " + std::to_string(full_screen) + ")");

   size_t returning = ps_fx_frame_size_to_drop({1, 9, 5}, 0, 2);
   expect(returning == 2, "the size a frame renders at is never dropped, however long ago it was "
             "used (dropped " + std::to_string(returning) + ")");

   size_t first_frame = ps_fx_frame_size_to_drop({0, 0, 0}, 2, 2);
   expect(first_frame == 0, "before any frame, the oldest other size goes (dropped "
             + std::to_string(first_frame) + ")");
}

// Frames finishing every `step` seconds from 0, each `gpu_ms` long on the GPU;
// the index of the first that puts the watch over its limit, or -1.
int first_over_limit(PSFXLoadWatch &watch, double step, double gpu_ms, int frames) {
   for (int index = 0; index < frames; index++) {
      if (watch.over_limit_after(step * index, gpu_ms)) {
         return index;
      }
   }

   return -1;
}

void test_load_limit() {
   PSFXLoadWatch heavy_game;
   expect(first_over_limit(heavy_game, 0.05, 45.0, 200) == -1, "frames of 45 ms, a heavy but running game, never pause");

   // 150 ms frames: the 14th finishes 2.1 s in, the first past a whole window.
   PSFXLoadWatch too_slow;
   int paused_at = first_over_limit(too_slow, 0.15, 150.0, 40);
   expect(paused_at == 14, "frames of 150 ms pause once a whole window has been seen (at frame "
             + std::to_string(paused_at) + ")");
   expect(std::fabs(too_slow.average_ms() - 150.0) < 1.0e-9, "the notice gets the window's average");

   PSFXLoadWatch one_hitch;
   bool paused = false;

   for (int index = 0; index < 120; index++) {
      paused = one_hitch.over_limit_after(index / 30.0, index == 60 ? 400.0 : 30.0) || paused;
   }

   expect(!paused, "one slow frame among quick ones does not pause");

   too_slow.clear();
   expect(!too_slow.over_limit_after(10.0, 150.0) && !too_slow.over_limit_after(11.5, 150.0),
          "after a change, slow frames need a whole window again");
   expect(too_slow.over_limit_after(12.0, 150.0), "and pause once they have one");

   PSFXLoadWatch recovered;
   first_over_limit(recovered, 0.15, 150.0, 20);
   bool still_over = false;

   for (int index = 0; index < 100; index++) {
      still_over = recovered.over_limit_after(3.0 + index * 0.02, 20.0);
   }

   expect(!still_over, "frames that got quick again fall under the limit once the slow ones leave the window");
}

void test_frame_size_build_limit() {
   PSFXRateLimit builds(kPSFXFrameSizeBuildsPerWindow, kPSFXFrameSizeBuildWindowSeconds);
   size_t allowed = 0;

   // A frame size flipping every frame, as the dropped-size bug did.
   for (int frame = 0; frame < 600; frame++) {
      allowed += builds.allow(frame / 60.0) ? 1 : 0;
   }

   expect(allowed == kPSFXFrameSizeBuildsPerWindow, "a size flipping every frame is built only "
             + std::to_string(kPSFXFrameSizeBuildsPerWindow) + " times a minute (built "
             + std::to_string(allowed) + ")");
   expect(!builds.allow(59.9), "refused builds do not start a new window");
   expect(builds.allow(60.1), "a build is allowed again once the first leaves the window");
}

void test_texture_budget() {
   const uint64_t gib = 1024ull * 1024ull * 1024ull;
   uint64_t eight_gb_mac = 5726623744ull;
   uint64_t sixteen_gb_mac = 11453251584ull;

   expect(ps_fx_texture_budget(eight_gb_mac) == eight_gb_mac / 4, "an 8 GB Mac gives effects a quarter of its working set");
   expect(ps_fx_texture_budget(sixteen_gb_mac) == 2 * gib, "no Mac gives one frame size more than 2 GiB");
   expect(2 * ps_fx_texture_budget(eight_gb_mac) <= eight_gb_mac / 2, "the two sizes kept stay under half the working set");
   expect(ps_fx_texture_budget(0) == gib, "a device that reports no working set gets 1 GiB");
}

// A 2020 iMac: an AMD Radeon Pro 5300 with 4 GB, driving a 5K display, with Roblox already
// holding most of the card. Effects must not be what pushes it over.
void test_gpu_headroom() {
   const uint64_t mib = 1024ull * 1024ull;
   const uint64_t radeon_pro_5300 = 4278190080ull;
   const uint64_t five_k_request = ps_fx_frame_size_request(5120, 2880);

   expect(five_k_request == 4ull * 5120 * 2880 * 8, "a 5K frame needs four RGBA16F targets of room");
   expect(ps_fx_gpu_has_headroom(1800 * mib, five_k_request, radeon_pro_5300), "a card with 1.8 GB used has room for a 5K frame size");
   expect(!ps_fx_gpu_has_headroom(3600 * mib, five_k_request, radeon_pro_5300), "a card the game has filled to 3.6 GB has not");
   expect(ps_fx_gpu_has_headroom(3000 * mib, 100 * mib, radeon_pro_5300), "a small request still fits next to 3 GB");
   expect(!ps_fx_gpu_has_headroom(radeon_pro_5300, 1, radeon_pro_5300), "a full card refuses even one byte");
   expect(!ps_fx_gpu_has_headroom(radeon_pro_5300 * 2, 0, radeon_pro_5300), "a card over its working set refuses everything");
   expect(ps_fx_gpu_has_headroom(100 * mib, 100 * mib, 0), "a device that reports no working set is not limited here");

   uint64_t ceiling = radeon_pro_5300 / 100 * kPSFXGpuMemoryCeilingPercent;

   expect(ps_fx_gpu_has_headroom(ceiling - 10, 10, radeon_pro_5300), "a request that reaches the ceiling exactly is allowed");
   expect(!ps_fx_gpu_has_headroom(ceiling - 10, 11, radeon_pro_5300), "one byte past the ceiling is refused");
}

// A GPU reset another process causes discards every command buffer in flight; macOS
// Tahoe on AMD iMacs restarts the GPU on its own, and that must not turn effects off.
void test_gpu_errors_another_process_caused_are_not_blamed() {
   expect(ps_fx_gpu_error_blames_effects(2, "Caused GPU Timeout Error (00000002:kIOGPUCommandBufferCallbackErrorTimeout)"),
          "a timeout is the effects' to answer for");
   expect(ps_fx_gpu_error_blames_effects(3, "Caused GPU Address Fault Error (0000000b:kIOGPUCommandBufferCallbackErrorPageFault)"),
          "a page fault is the effects' to answer for");
   expect(ps_fx_gpu_error_blames_effects(1, "Internal Error (00000001:kIOGPUCommandBufferCallbackErrorInternal)"),
          "an internal error with no victim note is still blamed");
   expect(!ps_fx_gpu_error_blames_effects(1, "Discarded (victim of GPU error/recovery) (00000005:kIOGPUCommandBufferCallbackErrorInnocentVictim)"),
          "a command buffer discarded as an innocent victim is not blamed");
   expect(!ps_fx_gpu_error_blames_effects(kPSFXGpuErrorAccessRevoked, "Blacklisted (00000004:kIOGPUCommandBufferCallbackErrorBlacklisted)"),
          "a revoked GPU is not blamed");
   expect(ps_fx_gpu_error_blames_effects(0, ""), "no error text and no code is treated as the effects' failure");
}

void test_blocked_techniques() {
   expect(!ps_fx_technique_block_reason("OS_SnowScape").empty(), "OS_SnowScape is blocked");
   expect(!ps_fx_technique_block_reason("os_snowscape").empty(), "the OS_ prefix is matched in any case");
   expect(ps_fx_technique_block_reason("SnowScape").empty(), "a name without the prefix runs");
   expect(ps_fx_technique_block_reason("COS_Filter").empty(), "OS_ inside a name is not the prefix");
   expect(ps_fx_technique_block_reason("OS").empty(), "OS alone is not the prefix");
   expect(ps_fx_technique_block_reason("MXAO").empty(), "other techniques run");

   std::string reason = ps_fx_technique_block_reason("OS_Limbo");

   expect(reason.find("OS_") != std::string::npos, "the reason names the OS_ effects: " + reason);
}

// A preset, an `enabled` annotation and a recompile only ask for a technique;
// a quarantined effect stays off whichever of them asks.
void test_quarantine_policy() {
   std::string blocked = ps_fx_technique_block_reason("OS_Limbo");

   expect(ps_fx_technique_runs(true, "", false), "a wanted technique runs");
   expect(!ps_fx_technique_runs(false, "", false), "an unwanted technique stays off");
   expect(!ps_fx_technique_runs(true, "", true), "a wanted technique of a quarantined effect stays off");
   expect(!ps_fx_technique_runs(true, blocked, false), "a wanted blocked technique stays off");
   expect(!ps_fx_technique_runs(true, blocked, true), "a blocked technique of a quarantined effect stays off");
}

// A pass that samples a texture it also renders to compiles, as ReShade still
// runs it after error X3020, and that sampler is the one the build binds to a
// texture reading zero. Nothing here renders, so the feedback never reaches a GPU.
void test_render_target_reads() {
   PSFXCompileResult result = compile("Trail.fx", std::string(R"(
texture Trail { Width = 4; Height = 4; };
texture Source { Width = 4; Height = 4; };
sampler TrailSampler { Texture = Trail; };
sampler TrailAgain { Texture = Trail; };
sampler SourceSampler { Texture = Source; };
)") + kFullscreenTriangle + R"(
float4 AccumulatePS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(TrailSampler, texcoord) + tex2D(TrailAgain, texcoord) + tex2D(SourceSampler, texcoord);
}
technique Trails
{
   pass { VertexShader = FullscreenVS; PixelShader = AccumulatePS; RenderTarget = Trail; }
   pass { VertexShader = FullscreenVS; PixelShader = AccumulatePS; }
}
)");

   expect(result.success, "a pass sampling its own render target compiles: " + result.errors);
   expect(result.errors.find("X3020") != std::string::npos, "ReShade's own report stays: " + result.errors);

   std::string warning = "warning: Trails pass 0: '";
   size_t first = result.errors.find(warning);

   expect(first != std::string::npos && result.errors.find(warning, first + 1) == std::string::npos,
          "one warning names the texture read as zero, however many samplers read it: " + result.errors);
   expect(result.errors.find("Trails pass 1") == std::string::npos, "a pass rendering elsewhere is not warned about");

   if (result.module.techniques.size() != 1 || result.module.techniques[0].passes.size() != 2) {
      expect(false, "the technique has two passes");
      return;
   }

   const reshadefx::pass &feedback = result.module.techniques[0].passes[0];
   const reshadefx::pass &backbuffer = result.module.techniques[0].passes[1];
   int read_as_zero = 0;
   int read_as_texture = 0;

   for (const reshadefx::texture_binding &binding : feedback.texture_bindings) {
      const reshadefx::sampler &sampler = result.module.samplers[binding.index];
      bool is_trail = sampler.unique_name.find("Trail") != std::string::npos;
      bool zero = ps_fx_pass_renders_to(feedback, sampler.texture_name);

      expect(zero == is_trail, sampler.unique_name + (is_trail ? " reads as zero" : " reads its texture"));
      zero ? read_as_zero++ : read_as_texture++;
   }

   expect(read_as_zero == 2 && read_as_texture == 1, "both Trail samplers and not Source read as zero");

   for (const reshadefx::texture_binding &binding : backbuffer.texture_bindings) {
      const reshadefx::sampler &sampler = result.module.samplers[binding.index];

      expect(!ps_fx_pass_renders_to(backbuffer, sampler.texture_name),
             sampler.unique_name + " reads its texture in the pass that renders to the screen");
   }
}

// ReShade binds render targets from slot 0 up to the first empty slot, and a pass without
// slot 0 draws to the back buffer alone, so a texture named only in a later slot is read as
// itself (Scatter's last pass names NoiseTex in RenderTarget1 and samples it).
void test_render_target_slots() {
   PSFXCompileResult result = compile("Slots.fx", std::string(R"(
texture Trail { Width = 4; Height = 4; };
texture Other { Width = 4; Height = 4; };
sampler TrailSampler { Texture = Trail; };
sampler OtherSampler { Texture = Other; };
)") + kFullscreenTriangle + R"(
float4 ReadPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(TrailSampler, texcoord) + tex2D(OtherSampler, texcoord);
}
technique Slots
{
   pass { VertexShader = FullscreenVS; PixelShader = ReadPS; RenderTarget1 = Trail; }
   pass { VertexShader = FullscreenVS; PixelShader = ReadPS; RenderTarget0 = Other; RenderTarget2 = Trail; }
   pass { VertexShader = FullscreenVS; PixelShader = ReadPS; RenderTarget0 = Other; RenderTarget1 = Trail; }
}
)");

   expect(result.success, "passes with gaps in their render target slots compile: " + result.errors);

   if (result.module.techniques.size() != 1 || result.module.techniques[0].passes.size() != 3) {
      expect(false, "the technique has three passes");
      return;
   }

   const std::vector<reshadefx::pass> &passes = result.module.techniques[0].passes;
   std::string trail;
   std::string other;

   for (const reshadefx::texture &texture : result.module.textures) {
      (texture.name == "Trail" ? trail : other) = texture.unique_name;
   }

   expect(!trail.empty() && !other.empty(), "both textures are in the module");
   expect(!ps_fx_pass_renders_to(passes[0], trail), "a texture named only in slot 1 is not bound when slot 0 is empty");
   expect(!ps_fx_pass_renders_to(passes[1], trail), "a texture after an empty slot is not bound");
   expect(ps_fx_pass_renders_to(passes[1], other), "control: slot 0 is bound");
   expect(ps_fx_pass_renders_to(passes[2], trail), "control: slot 1 is bound when slots 0 and 1 are named");
}

// A loop with a float counter has to keep Direct3D's trip count on the GPU. Metal's relaxed
// and fast math let its compiler reassociate, unroll such a loop and merge the exit tests, so
// the blur loop of HDRMotionBlur ran 25 times instead of 20. A shader with a float counter
// loop turns reassociation off ahead of its code; one without is left as it was.
void test_renderer_id() {
   expect(ps_fx_renderer_id_from_text("0xb000", 7) == 0xb000, "a hexadecimal renderer id is read");
   expect(ps_fx_renderer_id_from_text("0XB100", 7) == 0xb100, "the hexadecimal prefix may be upper case");
   expect(ps_fx_renderer_id_from_text("45312", 7) == 45312, "a decimal renderer id is read");
   expect(ps_fx_renderer_id_from_text("0x21300", 7) == 0x21300, "the Vulkan 1.3 value is accepted");
   expect(ps_fx_renderer_id_from_text(nullptr, 7) == 7, "no setting keeps the fallback");
   expect(ps_fx_renderer_id_from_text("", 7) == 7, "an empty setting keeps the fallback");
   expect(ps_fx_renderer_id_from_text("0", 7) == 7, "zero is refused");
   expect(ps_fx_renderer_id_from_text("0x0", 7) == 7, "hexadecimal zero is refused");
   expect(ps_fx_renderer_id_from_text("-5", 7) == 7, "a negative value is refused");
   expect(ps_fx_renderer_id_from_text("0x100000", 7) == 7, "a value past 0xfffff is refused");
   expect(ps_fx_renderer_id_from_text("0xb000x", 7) == 7, "trailing text is refused");
   expect(ps_fx_renderer_id_from_text("vulkan", 7) == 7, "a word is refused");
   expect(ps_fx_renderer_id_from_text("12 ", 7) == 7, "trailing white space is refused");
   expect(kPSFXRendererId == 0xb000, "effects see Direct3D 11 at feature level 11_0 by default");

   // An effect that refuses to compile unless it sees the renderer the test asks for, so a wrong
   // value shows up as the effect's own error message.
   const std::string template_source =
      "#if __RENDERER__ != RENDERER_EXPECTED\n"
      "#error \"the effect saw another renderer\"\n"
      "#endif\n"
      "technique T { }\n";

   struct Case {
      uint32_t id;
      const char *expected;
      const char *label;
   };

   const Case cases[] = {
      {0xb000, "0xb000", "the default"},
      {0xb100, "0xb100", "Direct3D 11.1"},
      {0x21300, "0x21300", "Vulkan 1.3"},
   };

   for (const Case &each : cases) {
      PSFXCompileRequest request;

      request.source_file = write_effect("Renderer.fx", template_source);
      request.renderer_id = each.id;
      request.definitions.push_back({"RENDERER_EXPECTED", each.expected});

      PSFXCompileResult result = ps_fx_compile_on_large_stack(request);

      expect(result.success, std::string("an effect expecting ") + each.label + " sees it: " + result.errors);
   }

   PSFXCompileRequest mismatch;

   mismatch.source_file = write_effect("RendererMismatch.fx", template_source);
   mismatch.definitions.push_back({"RENDERER_EXPECTED", "0x21300"});

   PSFXCompileResult refused = ps_fx_compile_on_large_stack(mismatch);

   // The launch setting wins over the request, and a malformed one is ignored.
   PSFXCompileRequest by_environment;

   by_environment.source_file = write_effect("RendererEnvironment.fx", template_source);
   by_environment.definitions.push_back({"RENDERER_EXPECTED", "0xb100"});
   setenv("PS_FX_RENDERER_ID", "0xb100", 1);

   PSFXCompileResult from_environment = ps_fx_compile_on_large_stack(by_environment);

   expect(from_environment.success, "PS_FX_RENDERER_ID sets __RENDERER__: " + from_environment.errors);

   setenv("PS_FX_RENDERER_ID", "not a number", 1);

   PSFXCompileRequest ignored;

   ignored.source_file = write_effect("RendererIgnored.fx", template_source);
   ignored.definitions.push_back({"RENDERER_EXPECTED", "0xb000"});

   PSFXCompileResult kept = ps_fx_compile_on_large_stack(ignored);

   expect(kept.success, "a malformed PS_FX_RENDERER_ID leaves the default: " + kept.errors);
   unsetenv("PS_FX_RENDERER_ID");

   expect(!refused.success, "the default request does not report Vulkan");
   expect(refused.errors.find("another renderer") != std::string::npos,
          "the refusal is the effect's own message, got: " + refused.errors);
}

void test_field_of_view_uniforms() {
   PSFXCompileResult result = compile("FieldOfView.fx", std::string(R"(
uniform float SSR_FIELD_OF_VIEW < ui_type = "drag"; ui_min = 0.0; ui_max = 100.0; > = 50.0;
uniform float VERTICAL_FOV < ui_type = "drag"; ui_min = 15.0; ui_max = 120.0; > = 60.0;
uniform float Strength < ui_type = "slider"; > = 0.25;
uniform float FoV < ui_min = 0.0; ui_max = 0.5; > = 0.25;
uniform int GI_FOV = 90;
uniform float2 VERTICAL_FOV_PAIR = float2(1.0, 2.0);
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
)") + kFullscreenTriangle + R"(
float4 MainPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   return tex2D(BackBuffer, texcoord) * (SSR_FIELD_OF_VIEW + VERTICAL_FOV + Strength + FoV + GI_FOV + VERTICAL_FOV_PAIR.x);
}
technique FieldOfView { pass { VertexShader = FullscreenVS; PixelShader = MainPS; } }
)");

   expect(result.success, "the field-of-view test effect compiles: " + result.errors);

   if (!result.success) {
      return;
   }

   PSFXUniformStore store;
   store.assign(result.module);

   auto find_variable = [&store](const std::string &name) {
      for (size_t index = 0; index < store.variables().size(); index++) {
         if (store.variables()[index].info.name == name) {
            return index;
         }
      }

      return store.variables().size();
   };

   auto value_in = [&store](const std::vector<uint8_t> &bytes, size_t variable) {
      float value = 0.0f;

      std::memcpy(&value, bytes.data() + store.variables()[variable].info.offset, sizeof(value));

      return value;
   };

   const size_t quint = find_variable("SSR_FIELD_OF_VIEW");
   const size_t barbatos = find_variable("VERTICAL_FOV");
   const size_t strength = find_variable("Strength");
   const size_t fraction = find_variable("FoV");
   const size_t integer = find_variable("GI_FOV");
   const size_t pair = find_variable("VERTICAL_FOV_PAIR");

   expect(quint < store.variables().size() && barbatos < store.variables().size(), "both field-of-view uniforms exist");
   expect(ps_fx_is_field_of_view_uniform(store.variables()[quint].info), "qUINT SSR's field of view is recognised");
   expect(ps_fx_is_field_of_view_uniform(store.variables()[barbatos].info), "Barbatos's vertical field of view is recognised");
   expect(!ps_fx_is_field_of_view_uniform(store.variables()[strength].info), "an unrelated float is not");
   expect(!ps_fx_is_field_of_view_uniform(store.variables()[fraction].info), "a 0 to 0.5 FoV fraction is not guessed from its name");
   expect(!ps_fx_is_field_of_view_uniform(store.variables()[integer].info), "an integer GI_FOV is not");
   expect(!ps_fx_is_field_of_view_uniform(store.variables()[pair].info), "a vector is not, whatever its name");
   expect(ps_fx_has_field_of_view(store), "an effect declaring one can follow the camera");
   expect(!ps_fx_has_field_of_view(PSFXUniformStore()), "an effect with no such uniform cannot");

   expect(near(ps_fx_field_of_view_value(store.variables()[quint].info, 70.0f), 70.0f), "70 degrees fits qUINT's 0 to 100 slider");
   expect(near(ps_fx_field_of_view_value(store.variables()[quint].info, 140.0f), 100.0f), "a wide angle is held at the slider's top");
   expect(near(ps_fx_field_of_view_value(store.variables()[barbatos].info, 10.0f), 15.0f), "a narrow angle is held at the slider's bottom");

   std::vector<uint8_t> uploaded = store.storage();
   const std::vector<uint8_t> original = store.storage();

   size_t written = ps_fx_write_field_of_view(store, uploaded.data(), uploaded.size(), 70.0f);

   expect(written == 2, "two uniforms were written, not " + std::to_string(written));
   expect(near(value_in(uploaded, quint), 70.0f), "the copy holds 70 for qUINT SSR");
   expect(near(value_in(uploaded, barbatos), 70.0f), "the copy holds 70 for Barbatos");
   expect(near(value_in(uploaded, strength), 0.25f), "an unrelated uniform in the copy is untouched");
   expect(near(value_in(uploaded, fraction), 0.25f), "the FoV fraction in the copy is untouched");
   expect(store.storage() == original, "the store's own values did not change");

   float stored = 0.0f;

   store.get_floats(quint, &stored, 1);
   expect(near(stored, 50.0f), "the slider still reads the preset's value");

   const size_t first_end = std::min(store.variables()[quint].info.offset, store.variables()[barbatos].info.offset) + sizeof(float);
   std::vector<uint8_t> short_copy = store.storage();

   written = ps_fx_write_field_of_view(store, short_copy.data(), first_end, 70.0f);
   expect(written == 1, "a copy that ends after the first uniform is written for that one only, not " + std::to_string(written));
}

void test_strict_reassociation() {
   const std::string pragma = "#pragma clang fp reassociate(off)\n";
   const std::string float_source = std::string(kFullscreenTriangle) + R"(
float4 LoopPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float count = 0.0;

   for (float s = 0.0; s <= 1.0; s += 1.0 / 20.0) {
      count += texcoord.x;
   }

   return count / 32.0;
}
technique FloatLoop { pass { VertexShader = FullscreenVS; PixelShader = LoopPS; } }
)";
   const std::string integer_source = std::string(kFullscreenTriangle) + R"(
float4 LoopPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float count = 0.0;

   for (int s = 0; s < 20; s++) {
      count += texcoord.x;
   }

   return count / 32.0;
}
technique IntegerLoop { pass { VertexShader = FullscreenVS; PixelShader = LoopPS; } }
)";

   const std::string whole_step_source = std::string(kFullscreenTriangle) + R"(
float4 LoopPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float count = 0.0;

   for (float s = 0.0; s < 20.0; s++) {
      count += texcoord.x;
   }

   for (float s = 10.0; s >= 1.0; s -= 1.0) {
      count += texcoord.y;
   }

   return count / 32.0;
}
technique WholeStepLoop { pass { VertexShader = FullscreenVS; PixelShader = LoopPS; } }
)";

   const std::string outside_source = std::string(kFullscreenTriangle) + R"(
float4 LoopPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float count = 0.0;
   float s;

   for (s = 0.0; s <= 1.0; s += 1.0 / 20.0) {
      count += texcoord.x;
   }

   return count / 32.0 + s;
}
technique OutsideLoop { pass { VertexShader = FullscreenVS; PixelShader = LoopPS; } }
)";

   PSFXCompileResult floats = compile("FloatLoop.fx", float_source);
   PSFXCompileResult integers = compile("IntegerLoop.fx", integer_source);
   PSFXCompileResult whole_steps = compile("WholeStepLoop.fx", whole_step_source);
   PSFXCompileResult outside = compile("OutsideLoop.fx", outside_source);

   expect(floats.success, "a float counter loop compiles: " + floats.errors);
   expect(integers.success, "control: an integer counter loop compiles: " + integers.errors);

   const std::string float_msl = all_msl(floats);
   const std::string integer_msl = all_msl(integers);
   size_t first = float_msl.find(pragma);
   bool has_one = first != std::string::npos && float_msl.find(pragma, first + pragma.size()) == std::string::npos;

   expect(float_msl.find("for (") != std::string::npos, "the float counter loop survives translation");
   expect(has_one, "a float counter loop turns reassociation off, once");
   expect(integer_msl.find("for (") != std::string::npos, "control: the integer counter loop survives translation");
   expect(integer_msl.find(pragma) == std::string::npos, "control: an integer counter loop leaves reassociation alone");

   const std::string whole_step_msl = all_msl(whole_steps);

   expect(whole_steps.success, "control: float counters that step by whole numbers compile: " + whole_steps.errors);
   expect(whole_step_msl.find("for (") != std::string::npos, "control: the whole-number float loops survive translation");
   expect(whole_step_msl.find(pragma) == std::string::npos,
          "control: float counters that step by whole numbers are exact and leave reassociation alone");

   expect(outside.success, "a float counter declared before its loop compiles: " + outside.errors);
   expect(all_msl(outside).find(pragma) != std::string::npos,
          "a float counter declared before its loop turns reassociation off");

   for (const auto &entry : floats.entry_points) {
      const std::string &msl = entry.second.msl;
      size_t namespace_position = msl.find("using namespace metal;");
      size_t pragma_position = msl.find(pragma);
      size_t function_position = msl.find(entry.second.function_name + "(");

      if (pragma_position == std::string::npos) {
         expect(msl.find("for (") == std::string::npos, entry.first + " has no loop and no pragma");
         continue;
      }

      expect(msl.find("for (") != std::string::npos, entry.first + " carries the pragma because it has the loop");
      expect(namespace_position < pragma_position && pragma_position < function_position,
             entry.first + " turns reassociation off before its shader code");
   }
}

void test_look_request() {
   auto preset_of = [](const std::string &text) {
      std::optional<fs::path> preset = ps_fx_look_request_preset(text);

      return preset ? preset->u8string() : std::string("(refused)");
   };

   expect(preset_of("preset /Users/you/Presets/Glossy.ini\n") == "/Users/you/Presets/Glossy.ini",
          "a look request names the preset to load");
   expect(preset_of("  preset /a/b/../Look Two.INI  ") == "/a/Look Two.INI",
          "a look request keeps spaces in names, any case of .ini, and folds ..");
   expect(preset_of("reload") == "(refused)", "a look request cannot reload");
   expect(preset_of("effects off") == "(refused)", "a look request cannot turn effects off");
   expect(preset_of("preset Glossy.ini") == "(refused)", "a look request needs an absolute path");
   expect(preset_of("preset /Users/you/rains shaders.ini.txt") == "/Users/you/rains shaders.ini.txt",
          "a look request takes a .txt preset, as the preset list does");
   expect(preset_of("preset /Users/you/.zshrc") == "(refused)", "a look request only loads preset files");
   expect(preset_of("preset /a.ini\neffects off") == "(refused)", "a look request is one line");
   expect(preset_of("preset /" + std::string(2000, 'a') + ".ini") == "(refused)", "a look request is short");
}

int main() {
   g_scratch = fs::temp_directory_path() / ("ps_fx_unit_" + std::to_string(getpid()));
   std::error_code error;
   fs::create_directories(g_scratch, error);

   test_preset_list_merge();
   test_renamed_effect_files();
   test_ini_dialect();
   test_ini_paths();
   test_overlapping_saves();
   test_float_literals();
   test_depth_definitions_fold();
   test_uniform_presets();
   test_compiler_guards();
   test_include_resolution();
   test_narrow_position_input();
   test_performance_mode();
   test_virtual_keys();
   test_mouse_scaling();
   test_depth_ready_source();
   test_dds_mip_levels();
   test_dds_channel_layouts();
   test_dds_truncation();
   test_technique_order();
   test_uniform_toggle_keys();
   test_uniform_refresh();
   test_frame_sizes_kept();
   test_load_limit();
   test_frame_size_build_limit();
   test_texture_budget();
   test_gpu_headroom();
   test_gpu_errors_another_process_caused_are_not_blamed();
   test_blocked_techniques();
   test_quarantine_policy();
   test_render_target_reads();
   test_render_target_slots();
   test_strict_reassociation();
   test_renderer_id();
   test_field_of_view_uniforms();
   test_frame_clock();
   test_sources_reset();
   test_look_request();

   fs::remove_all(g_scratch, error);

   if (g_failures != 0) {
      std::fprintf(stderr, "%d FX unit test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("ReShade FX unit tests passed\n");

   return 0;
}
