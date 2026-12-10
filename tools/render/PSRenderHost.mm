#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <vector>

#include "PSFXIni.h"
#include "PSFXRuntime.h"
#include "PSRenderHost.h"

// Renders frames captured in the game with the game's own ReShade FX runtime,
// outside Roblox, for the launcher's clip editor. Each command lists its
// arguments in its own file:
//
//   prismshade-render frame ...    one captured frame through a preset (PSRenderFrame.mm)
//   prismshade-render export ...   a recording through a preset into a video (PSRenderExport.mm)
//   prismshade-render poster ...   one recorded frame as a JPEG (PSRenderPoster.mm)
//   prismshade-render serve        recorded frames on request, for the preview (PSRenderServe.mm)
//
// The renderer keeps its own ReShade.ini, preset copy and startup guard in
// ~/Library/Application Support/PrismShade/Render and logs to
// /tmp/prismshade_render.txt. It reads the game's ReShade.ini for the search
// paths and depth definitions and never writes the game's files.

namespace fs = std::filesystem;

namespace {

constexpr const char *kGeneral = "GENERAL";
constexpr const char *kPrismShade = "PRISMSHADE";

fs::path home_directory() {
   const char *home = getenv("HOME");

   return home != nullptr ? fs::path(home) : fs::temp_directory_path();
}

// A search path from the game's ReShade.ini, made absolute against the game's
// support folder the way the runtime resolves it, so the renderer's own
// ReShade.ini finds the same folders.
std::string absolute_search_path(const std::string &value, const fs::path &game_support) {
   bool recursive = false;
   fs::path absolute = ps_fx_resolve_ini_path(value, game_support, getenv("HOME"), recursive);

   return absolute.u8string() + (recursive ? "/**" : "");
}

// The renderer's ReShade.ini: the game's search paths and definitions, the
// preset copy, effects after the UI, and only the preset's effects compiled.
bool write_render_config(const fs::path &support, const fs::path &preset_copy) {
   fs::path game_support = ps_fx_support_directory();
   PSFXIni game;
   PSFXIni config;
   bool game_has_config = game.load_file(game_support / "ReShade.ini");

   for (const char *key : {"EffectSearchPaths", "TextureSearchPaths"}) {
      std::vector<std::string> paths;

      if (game_has_config && game.get_strings(kGeneral, key, paths)) {
         std::vector<std::string> absolute;

         for (const std::string &path : paths) {
            absolute.push_back(absolute_search_path(path, game_support));
         }

         config.set_strings(kGeneral, key, absolute);
      }
   }

   std::vector<std::pair<std::string, std::string>> definitions;

   if (game_has_config && game.get_definitions(kGeneral, "PreprocessorDefinitions", definitions)) {
      config.set_definitions(kGeneral, "PreprocessorDefinitions", definitions);
   }

   config.set_string(kGeneral, "PresetPath", preset_copy.u8string());
   config.set_string(kGeneral, "SkipLoadingDisabledEffects", "1");
   config.set_string(kGeneral, "PerformanceMode", "0");
   config.set_string(kPrismShade, "ApplyEffectsAfterUI", "1");

   return config.save_file(support / "ReShade.ini");
}

void print_usage() {
   fprintf(stderr, "usage: prismshade-render frame --color <frame.png> --preset <preset.ini> --out <out.png> ...\n"
                   "       prismshade-render export --clip <recording.prismclip> --out <video.mp4> ...\n"
                   "       prismshade-render poster --clip <recording.prismclip> --out <poster.jpg> ...\n"
                   "       prismshade-render probe --clip <recording.prismclip> --frame <index> --out <prefix> ...\n"
                   "       prismshade-render serve\n");
}

}  // namespace

fs::path ps_render_support_directory() {
   return home_directory() / "Library" / "Application Support" / "PrismShade" / "Render";
}

bool ps_render_start_runtime(const fs::path &preset, const fs::path &support, const char *log) {
   fs::path preset_copy = support / "Work.ini";
   std::error_code error;

   fs::create_directories(support, error);
   fs::copy_file(preset, preset_copy, fs::copy_options::overwrite_existing, error);

   if (error) {
      fprintf(stderr, "could not copy the preset: %s\n", error.message().c_str());

      return false;
   }

   if (!write_render_config(support, preset_copy)) {
      fprintf(stderr, "could not write %s\n", (support / "ReShade.ini").c_str());

      return false;
   }

   ps_fx_set_host_paths(support, log);
   ps_fx_runtime_start();

   return true;
}

id<MTLTexture> ps_render_make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width,
                                      NSUInteger height, MTLStorageMode storage) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
   descriptor.storageMode = storage;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

   return [device newTextureWithDescriptor:descriptor];
}

bool ps_render_effects_complete(bool encoded) {
   std::vector<PSFXTechniqueView> techniques = ps_fx_techniques();
   size_t ready = 0;
   bool pending = false;

   for (const PSFXTechniqueView &technique : techniques) {
      if (!technique.enabled) {
         continue;
      }

      ready += technique.status == PSFXEffectStatus::ready ? 1 : 0;
      pending = pending || (technique.status != PSFXEffectStatus::ready && technique.status != PSFXEffectStatus::failed);
   }

   return encoded && !pending && ps_fx_summary().techniques_last_frame == ready;
}

void ps_render_print_effects() {
   for (const PSFXEffectView &effect : ps_fx_effects()) {
      if (!effect.has_enabled_technique) {
         continue;
      }

      bool failed = effect.status == PSFXEffectStatus::failed;
      printf("  %s %s%s%s\n", effect.name.c_str(), failed ? "failed" : "ready", failed ? ": " : "",
             failed ? effect.errors.c_str() : "");
   }
}

// An effect the preset turns on that did not build is left out of the render, which
// finishes without it; the warning is what tells the devs, as for one not installed.
void ps_render_print_failed_effect_warnings() {
   for (const PSFXEffectView &effect : ps_fx_effects()) {
      bool wanted = effect.has_enabled_technique || effect.listed_in_preset;

      if (!wanted || effect.status != PSFXEffectStatus::failed) {
         continue;
      }

      std::string reason = effect.errors.substr(0, effect.errors.find('\n'));

      if (reason.size() > 200) {
         reason = reason.substr(0, 200) + "...";
      }

      printf("warning: %s did not build, so the export leaves it out%s%s\n", effect.name.c_str(),
             reason.empty() ? "" : ": ", reason.c_str());
   }
}

int main(int argc, char **argv) {
   @autoreleasepool {
      std::string command = argc >= 2 ? argv[1] : "";

      if (command == "frame") {
         return ps_render_frame_command(argc, argv);
      }

      if (command == "export") {
         return ps_render_export_command(argc, argv);
      }

      if (command == "poster") {
         return ps_render_poster_command(argc, argv);
      }

      if (command == "probe") {
         return ps_render_probe_command(argc, argv);
      }

      if (command == "serve") {
         return ps_render_serve_command(argc, argv);
      }

      print_usage();

      return 2;
   }
}
