// Translated from ReShade runtime.cpp (load_effect, update_effects,
// load_current_preset, save_current_preset, render_effects):
// Copyright (C) 2014 Patrick Mours
// SPDX-License-Identifier: BSD-3-Clause

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "PSFXRender.h"
#include "PSFXRuntime.h"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>

#include "PSDiagnostics.h"
#include "PSFXBlocklist.h"
#include "PSFXBuild.h"
#include "PSFXCompiler.h"
#include "PSFXFrameSizes.h"
#include "PSFXIni.h"
#include "PSFXLookRequest.h"
#include "PSFXPreset.h"
#include "PSFXSafety.h"
#include "PSFXTechniqueOrder.h"
#include "PSGameProfile.h"
#include "PSSteady.h"

namespace {

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;
using Definitions = std::vector<std::pair<std::string, std::string>>;

constexpr const char *kLogPath = "/tmp/prismshade_fx.txt";
constexpr unsigned kWorkerCount = 3;
constexpr size_t kWorkerStackBytes = 64u * 1024u * 1024u;
constexpr size_t kMaxPermutations = 2;

// A window being resized, or animating into full screen, changes the frame
// size every frame. Effects compile for a new size once it has held this long.
constexpr auto kFrameSizeSettleTime = std::chrono::milliseconds(300);
constexpr size_t kMaxSearchDirectories = 20000;
constexpr uint32_t kDefaultWidth = 1920;
constexpr uint32_t kDefaultHeight = 1080;
constexpr NSUInteger kUniformBufferMinimum = 64u * 1024u;
// GPU errors in a row, not blamed on a changed effect, that stop effects. Each
// is a GPU reset, and resets in a row have hung the driver (ADR 0019).
constexpr unsigned kMaxGpuFailures = 1;
constexpr uint64_t kConfirmFrames = 120;
// Distinct depth decodings kept encoded at once; each is a frame-sized texture.
constexpr size_t kMaxDepthDecodings = 4;
// A preset key, in its global section, that gives its effects depth as
// distance (ADR 0010). ReShade keeps keys it does not know.
constexpr const char *kRealDepthKey = "PrismShadeRealDepth";
constexpr const char *kMeasuredFovKey = "PrismShadeMeasuredFov";
// Depth-of-field effects, by file name, which read depth as distance in every
// preset (ADR 0011). On Roblox's own curve 0.1 is about 11 studs, so their
// hyperfocal and focus settings leave the background sharp.
constexpr const char *kDepthOfFieldEffects[] = {
   "CinematicDOF.fx", "DOF.fx", "FocalDOF.fx", "LightDoF.fx", "Pirate_Depth_DOF.fx", "qUINT_dof.fx",
};
// Steady effects smooths the techniques that read depth of effects named for ambient
// occlusion, reflections or global illumination (ADR 0064): parts of a name anywhere in it, and
// words only on their own. Depth of field never: smoothing its blur would undo it.
constexpr const char *kSteadiedNameParts[] = {
   "mxao", "ssao", "hbao", "gtao", "ssdo", "ssr", "reflection", "rtgi", "illumination", "ambientocclusion",
};
constexpr const char *kSteadiedNameWords[] = {"ao", "gi"};
// How often a smoothed effect's noise repeats, so its smoothing is no wider: qUINT MXAO jitters
// its samples over 4x4 pixels (`vpos % 4`); the rest are taken to dither over 8x8, as qUINT SSR
// does with `bayer(vpos, 3)`.
constexpr const char *kFourPixelNoiseNameParts[] = {"mxao"};
constexpr uint32_t kFourPixelNoise = 4;
constexpr uint32_t kEightPixelNoise = 8;
// A frame this slow on the GPU already freezes the display; the effects in it
// are treated as a fault before macOS has to reset the GPU.
constexpr double kSlowFrameSeconds = 0.5;
// Techniques are timed until this long after the Statistics page last asked,
// on the GPU at most this many in a frame.
constexpr auto kTechniqueTimesHold = std::chrono::seconds(1);
constexpr NSUInteger kTimedTechniques = 128;
constexpr const char *kGuardFileName = "fx-startup-guard.txt";

// Set once, before the runtime starts, by hosts other than the game.
std::string *g_host_support = nullptr;
std::string *g_host_log = nullptr;

struct FrameKey {
   uint32_t width = kDefaultWidth;
   uint32_t height = kDefaultHeight;
   MTLPixelFormat format = MTLPixelFormatRGB10A2Unorm;

   bool operator==(const FrameKey &other) const {
      return width == other.width && height == other.height && format == other.format;
   }

   bool operator<(const FrameKey &other) const {
      if (width != other.width) {
         return width < other.width;
      }

      if (height != other.height) {
         return height < other.height;
      }

      return format < other.format;
   }
};

// How an effect reads the depth texture back, from the RESHADE_DEPTH_*
// definitions it was compiled with: ReShade.fxh multiplies the sample, undoes
// the logarithmic curve, flips reversed depth, then linearizes with a near
// plane of 1 and this far plane. The defaults are ReShade.fxh's.
struct DepthDecoding {
   float far_plane = 1000.0f;
   float multiplier = 1.0f;
   uint32_t reversed = 1;
   uint32_t logarithmic = 0;

   bool operator==(const DepthDecoding &other) const {
      return far_plane == other.far_plane && multiplier == other.multiplier && reversed == other.reversed
         && logarithmic == other.logarithmic;
   }
};

// The depth encode shader's constants, laid out as its `Encode` struct.
struct DepthEncodeConstants {
   float near_plane = 0.0f;
   float far_plane = 0.0f;
   DepthDecoding decoding;
};

static_assert(sizeof(DepthEncodeConstants) == 24, "matches the encode shader's constant layout");

struct Effect {
   fs::path path;
   std::string name;
   uint64_t generation = 1;
   std::map<FrameKey, std::shared_ptr<const PSFXCompileResult>> compiled;
   std::shared_ptr<const PSFXCompileResult> latest;
   DepthDecoding depth_decoding;
   // Why depth can't be encoded for this effect as distance; while it reads
   // distance it then gets no depth rather than a guessed curve.
   std::string depth_problem;
   // Reads depth as distance even while the preset reads it as on Windows.
   bool depth_of_field = false;
   // Declares a field of view the measured camera can replace (ADR 0055, ADR 0068).
   bool has_field_of_view = false;
   // Sizes a compile is queued or running for, with the generation it compiles.
   std::map<FrameKey, uint64_t> compiling;
   Clock::time_point status_since = Clock::now();
   std::string errors;
   bool failed = false;
   double compile_ms = 0.0;
   PSFXUniformStore uniforms;
   uint64_t uniform_layout = 0;

   // Startup guard. An effect is confirmed once its current code and values
   // rendered kConfirmFrames clean frames; until then its name is in the
   // guard file, so a session that dies meanwhile starts the next one with it
   // turned off.
   uint64_t edit_count = 0;
   uint64_t confirmed_generation = 0;
   uint64_t confirmed_edit = UINT64_MAX;
   uint64_t pending_serial = 0;
   uint64_t pending_generation = 0;
   uint64_t pending_edit = 0;
   uint64_t shown_generation = 0;
};

struct Technique {
   uint64_t id = 0;
   size_t effect = 0;
   std::string name;
   std::vector<reshadefx::annotation> annotations;
   // Why the runtime never runs it (PSFXBlocklist.cpp); empty for the rest.
   std::string blocked;
   bool enabled = false;
   uint32_t toggle_key[4] = {};
   int64_t time_left_ms = 0;
   double cpu_ms = 0.0;
   double gpu_ms = 0.0;
};

// The frame's depth encoded for one decoding, and the frame it was last
// encoded for.
struct EncodedDepth {
   DepthDecoding decoding;
   id<MTLTexture> texture = nil;
   uint64_t serial = 0;
};

struct Permutation {
   FrameKey key;
   id<MTLDevice> device = nil;
   id<MTLCommandQueue> queue = nil;
   PSFXTextureRegistry registry;
   id<MTLTexture> color = nil;
   id<MTLTexture> color_srgb = nil;
   // The sRGB view of the scene texture the last frame ran on, kept so the view
   // is made once rather than every frame; the scene texture is the key.
   id<MTLTexture> scene_srgb = nil;
   uintptr_t scene_srgb_source = 0;
   id<MTLTexture> empty = nil;
   std::vector<EncodedDepth> depths;
   id<MTLTexture> raw_depth = nil;
   std::vector<std::shared_ptr<PSFXBuiltEffect>> built;
   std::vector<uint64_t> built_generation;
   // The uniform layout each built effect was compiled with, which the effect's one set of
   // uniform values has to share for the frame to read them.
   std::vector<uint64_t> built_layout;
   std::vector<std::string> errors;
   std::vector<char> queued;
   uint64_t last_used = 0;
};

struct Job {
   bool build = false;
   bool urgent = false;
   size_t effect = 0;
   uint64_t generation = 0;
   FrameKey key;
   std::shared_ptr<Permutation> permutation;
};

struct RenderItem {
   std::shared_ptr<PSFXBuiltEffect> built;
   size_t technique = 0;
   size_t effect = 0;
   NSUInteger uniform_offset = 0;
   uint64_t technique_id = 0;
   DepthDecoding depth_decoding;
   bool depth_known = true;
   bool reads_distance = false;
   // The run of steadied techniques this one belongs to, or -1, and whether it starts or ends it.
   int steady_run = -1;
   bool starts_steady_run = false;
   bool ends_steady_run = false;
};

// A run of steadied techniques: its key names them, and their noise repeats every
// `pattern_pixels`.
struct SteadyRun {
   uint64_t key = 0;
   uint32_t pattern_pixels = 8;
};

struct State {
   std::mutex mutex;
   std::condition_variable wake;
   std::deque<Job> jobs;
   unsigned background_running = 0;
   uint64_t generation_counter = 0;
   bool started = false;
   bool skip_disabled = false;
   bool performance_mode = false;
   bool disabled_by_environment = false;
   bool effects_enabled = true;
   bool fatal = false;
   unsigned gpu_failures = 0;

   // GPU fault attribution. Frames are numbered as they are encoded; a fault
   // is blamed on the effect whose settings changed last, and frames encoded
   // before that effect was turned off do not count against the others.
   uint64_t encode_serial = 0;
   uint64_t fault_cleared_serial = 0;
   size_t last_changed_effect = SIZE_MAX;
   std::string fault_notice;

   // Set when the preset could not be written, until a save lands.
   std::string save_notice;

   // The hard limits of ADR 0019. The load watch follows frames with the
   // effects that run now, at the current size and settings; frames encoded
   // up to load_watch_serial belong to earlier ones and are not counted.
   PSFXLoadWatch load_watch;
   uint64_t load_signature = 0;
   uint64_t load_watch_serial = 0;
   std::string load_pause;
   PSFXRateLimit frame_size_builds{kPSFXFrameSizeBuildsPerWindow, kPSFXFrameSizeBuildWindowSeconds};

   std::set<std::string> guard_on_disk;
   std::set<std::string> guard_requested;
   bool guard_write_scheduled = false;
   bool guard_write_failed = false;
   Clock::time_point guard_retry_at;
   std::set<std::string> quarantined;

   fs::path support;
   fs::path config_path;
   // Numbers each ReShade.ini or preset snapshot taken for saving, in the
   // order they were taken.
   uint64_t save_revision = 0;
   PSFXIni config;
   PSFXSettings settings;
   std::vector<fs::path> include_paths;
   std::vector<fs::path> texture_paths;

   PSFXIni preset;
   fs::path preset_path;
   Definitions preset_definitions;
   std::map<std::string, Definitions> effect_definitions;
   std::vector<std::string> technique_list;
   std::vector<std::string> sorting;
   bool real_depth = false;
   bool measured_fov = false;
   bool preset_dirty = false;
   bool save_scheduled = false;

   std::vector<Effect> effects;
   std::vector<Technique> techniques;
   std::vector<size_t> order;
   uint64_t next_technique_id = 1;

   std::vector<std::shared_ptr<Permutation>> permutations;
   FrameKey active;
   bool active_seen = false;
   uint32_t msl_version = 0;

   // The last game frame's size, from ReShade.ini, so effects compile while
   // the game loads rather than once its first scene appears.
   FrameKey remembered;
   bool remembered_valid = false;
   bool game_frames_seen = false;
   FrameKey settling_key;
   Clock::time_point settling_since;

   PSFXFrameInputs inputs;
   bool overlay_open = false;
   uint32_t random_state = 0x2545F491u;
   PSFXFrameClock frame_clock;
   bool frame_clock_set = false;
   uint64_t frame_count = 0;
   Clock::time_point start = Clock::now();
   Clock::time_point last_frame = Clock::now();
   uint64_t frames_rendered = 0;
   uint64_t frames_skipped_repeat = 0;
   size_t techniques_last_frame = 0;
   size_t techniques_awaiting_guard = 0;
   std::string bypass_reason;
   uint64_t last_epoch = 0;
   uintptr_t last_scene = 0;
   uint64_t rendered_set_hash = 0;
   std::vector<NSUInteger> uniform_offsets;
   std::vector<char> effect_listed;

   // Depth passes: an unchanged copy, for the snapshot and for effects that
   // read depth as on Windows, and the encode for effects that read distance,
   // from Roblox's depth texture or from that copy.
   id<MTLDevice> depth_pipelines_device = nil;
   id<MTLRenderPipelineState> depth_copy = nil;
   id<MTLRenderPipelineState> depth_encode = nil;
   id<MTLRenderPipelineState> depth_encode_float = nil;
   bool depth_pipelines_requested = false;
   bool clip_invalid_logged = false;

   // The frame's depth as the composite saw it, for effects after the UI.
   id<MTLTexture> depth_snapshot = nil;

   // Per-technique times, measured only while something shows them.
   Clock::time_point technique_times_requested;
   bool technique_times_measuring = false;
   bool gpu_times_unsupported = false;
   MTLTimestamp calibration_cpu = 0;
   MTLTimestamp calibration_gpu = 0;

   // Steady effects (ADR 0064): made on first use, and what it did last frame for the menu.
   PSSteady *steady = nullptr;
   std::string steady_status;
   uint64_t steady_last_serial = 0;
};

// Leaked on purpose: worker threads never exit, and tearing the state down
// at process exit would race them.
State &runtime() {
   static State *state = new State();

   return *state;
}

std::mutex &pool_mutex() {
   static std::mutex *mutex = new std::mutex();

   return *mutex;
}

std::vector<id<MTLBuffer>> &uniform_pool() {
   static std::vector<id<MTLBuffer>> *pool = new std::vector<id<MTLBuffer>>();

   return *pool;
}

void log_line(const std::string &line) {
   ps_diag_write(g_host_log != nullptr ? g_host_log->c_str() : kLogPath, line.c_str());
}

std::string trim(const std::string &text) {
   size_t first = text.find_first_not_of(" \t\r\n\"");

   if (first == std::string::npos) {
      return std::string();
   }

   return text.substr(first, text.find_last_not_of(" \t\r\n\"") - first + 1);
}

std::string upper(std::string text) {
   std::transform(text.begin(), text.end(), text.begin(),
                  [](char character) { return static_cast<char>(std::toupper(static_cast<unsigned char>(character))); });

   return text;
}

double seconds_since(Clock::time_point start) {
   return std::chrono::duration<double>(Clock::now() - start).count();
}

// ReShade.ini paths are relative to the file and often written on Windows:
// backslashes, a leading ".\", and a trailing "**" for recursive search. On a
// Mac they are also typed by hand, with "~" and sometimes quotes.
fs::path resolve_path(const std::string &value, const fs::path &base, bool &recursive) {
   return ps_fx_resolve_ini_path(value, base, getenv("HOME"), recursive);
}

// Every directory of the search paths, recursive where marked. Search paths
// keep the order they are listed in, as ReShade reads them one after another,
// so an effect or include in an earlier path wins over one with the same name
// in a later path. Directories within one recursive path are sorted. Bounded
// so a search path pointed at the whole disk cannot stall the worker.
std::vector<fs::path> expand_directories(const std::vector<std::string> &values, const fs::path &base) {
   std::vector<fs::path> directories;
   std::set<fs::path> seen;
   std::error_code error;

   for (const std::string &value : values) {
      bool recursive = false;
      fs::path path = resolve_path(value, base, recursive);

      if (!fs::is_directory(path, error)) {
         log_line("SEARCHPATH missing " + path.u8string());
         continue;
      }

      std::set<fs::path> found = {path};

      if (recursive) {
         for (fs::recursive_directory_iterator it(path, fs::directory_options::skip_permission_denied, error), end;
              it != end && seen.size() + found.size() < kMaxSearchDirectories; it.increment(error)) {
            if (it->is_directory(error)) {
               found.insert(it->path());
            }
         }
      }

      for (const fs::path &directory : found) {
         if (seen.insert(directory).second) {
            directories.push_back(directory);
         }
      }
   }

   return directories;
}

std::vector<fs::path> find_effect_files(const std::vector<std::string> &values, const fs::path &base) {
   std::vector<fs::path> files;
   std::unordered_set<std::string> names;
   std::error_code error;

   for (const fs::path &directory : expand_directories(values, base)) {
      std::vector<fs::path> found;

      for (fs::directory_iterator it(directory, fs::directory_options::skip_permission_denied, error), end;
           it != end; it.increment(error)) {
         if (it->is_regular_file(error) && it->path().extension() == ".fx") {
            found.push_back(it->path());
         }
      }

      std::sort(found.begin(), found.end());

      for (const fs::path &file : found) {
         // Presets name effects by file name, so two files with one name
         // cannot both be addressed; the first in search order wins.
         if (names.insert(file.filename().u8string()).second) {
            files.push_back(file);
         } else {
            log_line("DUPLICATE " + file.u8string() + " ignored, an effect with this name was found first");
         }
      }
   }

   return files;
}

std::string technique_label(const Technique &technique) {
   std::string label(ps_fx_annotation_string(technique.annotations, "ui_label"));

   return label.empty() ? technique.name : label;
}

std::string unique_name(const State &state, const Technique &technique) {
   return technique.name + '@' + state.effects[technique.effect].name;
}

void log_technique_change(const State &state, const Technique &technique, const char *cause) {
   log_line("TECHNIQUE " + unique_name(state, technique) + (technique.enabled ? " on (" : " off (") + cause + ")");
}

bool effect_has_enabled_technique(const State &state, size_t effect) {
   for (const Technique &technique : state.techniques) {
      if (technique.effect == effect && technique.enabled) {
         return true;
      }
   }

   return false;
}

// The same question for every effect in one pass. Asking effect by effect
// scans every technique each time, which a library of hundreds of effects
// turns into millions of steps per frame.
std::vector<char> effects_with_enabled_technique(const State &state) {
   std::vector<char> enabled(state.effects.size(), 0);

   for (const Technique &technique : state.techniques) {
      if (technique.enabled && technique.effect < enabled.size()) {
         enabled[technique.effect] = 1;
      }
   }

   return enabled;
}

Definitions definitions_for(const State &state, const std::string &effect_name) {
   Definitions definitions;
   auto effect_it = state.effect_definitions.find(effect_name);

   if (effect_it != state.effect_definitions.end()) {
      definitions.insert(definitions.end(), effect_it->second.begin(), effect_it->second.end());
   }

   definitions.insert(definitions.end(), state.preset_definitions.begin(), state.preset_definitions.end());
   definitions.insert(definitions.end(), state.settings.global_definitions.begin(),
                      state.settings.global_definitions.end());

   return definitions;
}

// A definition's number: first the value the effect compiled with, which is
// also what a header's default left, then the first of the definitions it was
// given, then `fallback`. A value that is not a plain number reads as
// `fallback`.
// A definition the effect was given but never consulted, which only matters
// to an effect that reads depth without ReShade.fxh.
float given_number(const Definitions &given, const std::string &name, float fallback) {
   auto found = std::find_if(given.begin(), given.end(),
                             [&name](const std::pair<std::string, std::string> &definition) { return definition.first == name; });

   if (found == given.end()) {
      return fallback;
   }

   std::string text;

   for (char character : found->second) {
      bool is_wrapping = character == '(' || character == ')' || std::isspace(static_cast<unsigned char>(character));

      if (!is_wrapping) {
         text += character;
      }
   }

   char *end = nullptr;
   float value = std::strtof(text.c_str(), &end);
   bool is_number = end != text.c_str() && (*end == '\0' || ((*end == 'f' || *end == 'F') && end[1] == '\0'));

   return is_number && std::isfinite(value) ? value : fallback;
}

// The decoding comes from the values the effect's own code folded its
// RESHADE_DEPTH_* macros to. When one didn't fold to a number, or the curve
// can't be inverted, `problem` says why and the decoding is not used.
DepthDecoding depth_decoding_for(const PSFXCompileResult &result, const Definitions &given, std::string &problem) {
   DepthDecoding decoding;

   auto value = [&result, &given](const std::string &name, float fallback) {
      auto found = std::find_if(result.depth_constants.begin(), result.depth_constants.end(),
                                [&name](const std::pair<std::string, float> &constant) { return constant.first == name; });

      return found != result.depth_constants.end() ? found->second : given_number(given, name, fallback);
   };

   decoding.far_plane = value("RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", 1000.0f);
   decoding.multiplier = value("RESHADE_DEPTH_MULTIPLIER", 1.0f);
   decoding.reversed = value("RESHADE_DEPTH_INPUT_IS_REVERSED", 1.0f) != 0.0f ? 1u : 0u;
   decoding.logarithmic = value("RESHADE_DEPTH_INPUT_IS_LOGARITHMIC", 0.0f) != 0.0f ? 1u : 0u;
   problem.clear();

   for (const std::string &name : result.unresolved_depth_definitions) {
      problem += (problem.empty() ? "" : ", ") + name;
   }

   if (!problem.empty()) {
      problem += " didn't evaluate to a number";
   } else if (!(decoding.far_plane > 1.0f)) {
      // ReShade's linearization needs a far plane beyond its near plane of 1.
      problem = "RESHADE_DEPTH_LINEARIZATION_FAR_PLANE is " + std::to_string(decoding.far_plane) + ", not beyond 1";
   } else if (decoding.multiplier == 0.0f) {
      problem = "RESHADE_DEPTH_MULTIPLIER is 0";
   }

   return decoding;
}

uint64_t uniform_layout_hash(const reshadefx::effect_module &module) {
   uint64_t hash = 1469598103934665603ull;
   auto mix = [&hash](uint64_t value) {
      hash ^= value;
      hash *= 1099511628211ull;
   };

   for (const reshadefx::uniform &uniform : module.uniforms) {
      for (char character : uniform.name) {
         mix(static_cast<unsigned char>(character));
      }

      mix(uniform.offset);
      mix(uniform.size);
      mix(uniform.type.base);
      mix(uniform.type.rows);
      mix(uniform.type.cols);
      mix(uniform.type.array_length);
   }

   mix(module.total_uniform_size);

   return hash;
}

void schedule_preset_save_locked(State &state);

// ReShade's technique order: the preset's sorting list first (by
// "Name@File.fx", then by bare name), then declaration order within an effect,
// then the remaining techniques alphabetically by label.
void sort_techniques_locked(State &state) {
   std::vector<std::string> sorting = state.sorting;

   if (sorting.empty()) {
      sorting = state.technique_list;
   }

   // Positions are looked up once per technique: with a whole effect library
   // loaded, searching the list inside the comparison held the runtime lock
   // for long enough to stall frames.
   std::unordered_map<std::string, size_t> listed_position;

   for (size_t index = sorting.size(); index-- > 0;) {
      listed_position[sorting[index]] = index;
   }

   std::vector<PSFXTechniqueOrderItem> items(state.techniques.size());

   for (size_t index = 0; index < state.techniques.size(); index++) {
      const Technique &technique = state.techniques[index];
      auto found = listed_position.find(unique_name(state, technique));

      if (found == listed_position.end()) {
         found = listed_position.find(technique.name);
      }

      items[index].position = found != listed_position.end() ? found->second : sorting.size();
      items[index].effect = technique.effect;
      items[index].label = upper(technique_label(technique));
   }

   state.order = ps_fx_technique_order(items);
}

bool technique_listed(const State &state, const Technique &technique) {
   std::string full = unique_name(state, technique);

   return std::find(state.technique_list.begin(), state.technique_list.end(), full) != state.technique_list.end()
      || std::find(state.technique_list.begin(), state.technique_list.end(), technique.name) != state.technique_list.end();
}

// "OS_SnowScape stays off. Blocked: ..." for the blocked techniques the preset turns on.
std::string blocked_notice_locked(const State &state) {
   std::string names;
   std::string reason;
   size_t count = 0;

   for (const Technique &technique : state.techniques) {
      if (technique.blocked.empty()) {
         continue;
      }

      bool forced = ps_fx_annotation_int(technique.annotations, "enabled") != 0;

      if (!forced && !technique_listed(state, technique)) {
         continue;
      }

      names += (names.empty() ? "" : ", ") + technique.name;
      reason = technique.blocked;
      count++;
   }

   if (count == 0) {
      return {};
   }

   return names + (count == 1 ? " stays off. " : " stay off. ") + reason + ".";
}

void load_technique_state_locked(State &state, Technique &technique) {
   bool forced = ps_fx_annotation_int(technique.annotations, "enabled") != 0;
   bool wanted = forced || technique_listed(state, technique);

   bool quarantined = state.quarantined.count(state.effects[technique.effect].name) != 0;

   if (wanted && !technique.blocked.empty()) {
      log_line("TECHNIQUE " + unique_name(state, technique) + " stays off (" + technique.blocked + ")");
   }

   technique.enabled = ps_fx_technique_runs(wanted, technique.blocked, quarantined);
   technique.time_left_ms = technique.enabled ? ps_fx_annotation_int(technique.annotations, "timeout") : 0;

   if (!state.preset.get_uints("", "Key" + unique_name(state, technique), technique.toggle_key, 4)
       && !state.preset.get_uints("", "Key" + technique.name, technique.toggle_key, 4)) {
      std::memset(technique.toggle_key, 0, sizeof(technique.toggle_key));
   }
}

void queue_job_locked(State &state, Job job, bool urgent) {
   job.urgent = urgent;

   if (urgent) {
      state.jobs.push_front(std::move(job));
   } else {
      state.jobs.push_back(std::move(job));
   }

   state.wake.notify_one();
}

void queue_compile_locked(State &state, size_t effect_index, const FrameKey &key, bool urgent) {
   Effect &effect = state.effects[effect_index];

   if (effect.compiling.count(key) != 0) {
      // Background work the frame now waits on moves to the front.
      auto queued = std::find_if(state.jobs.begin(), state.jobs.end(), [&](const Job &job) {
         return !job.build && job.effect == effect_index && job.key == key && !job.urgent;
      });

      if (urgent && queued != state.jobs.end()) {
         Job job = *queued;
         state.jobs.erase(queued);
         queue_job_locked(state, job, true);
      }

      return;
   }

   effect.compiling[key] = effect.generation;
   effect.status_since = Clock::now();

   Job job;
   job.effect = effect_index;
   job.generation = effect.generation;
   job.key = key;
   queue_job_locked(state, job, urgent);
}

void queue_build_locked(State &state, size_t effect_index, const std::shared_ptr<Permutation> &permutation) {
   Effect &effect = state.effects[effect_index];

   if (permutation->queued[effect_index] != 0) {
      return;
   }

   bool already_built = permutation->built[effect_index] != nullptr
      && permutation->built_generation[effect_index] == effect.generation;

   if (already_built || !permutation->errors[effect_index].empty()) {
      return;
   }

   auto compiled = effect.compiled.find(permutation->key);

   if (compiled == effect.compiled.end()) {
      queue_compile_locked(state, effect_index, permutation->key, true);

      return;
   }

   if (!compiled->second->success) {
      return;
   }

   permutation->queued[effect_index] = 1;
   effect.status_since = Clock::now();

   Job job;
   job.build = true;
   job.effect = effect_index;
   job.generation = effect.generation;
   job.key = permutation->key;
   job.permutation = permutation;
   queue_job_locked(state, job, true);
}

void request_builds_for_effect_locked(State &state, size_t effect_index) {
   for (const auto &permutation : state.permutations) {
      queue_build_locked(state, effect_index, permutation);
   }
}

// A recompile with the same layout keeps the values and takes the new labels, ranges and
// defaults; one that changes the layout or a uniform's source starts the uniforms again.
void adopt_uniforms_locked(State &state, Effect &effect, const reshadefx::effect_module &module) {
   uint64_t layout = uniform_layout_hash(module);
   bool refreshed = layout == effect.uniform_layout && effect.uniforms.refresh(module);

   if (!refreshed) {
      // Values edited since the last save carry over to the new layout by name.
      if (effect.uniform_layout != 0) {
         effect.uniforms.save_preset(state.preset, effect.name);
      }

      effect.uniforms.assign(module);
      effect.uniforms.load_preset(state.preset, effect.name);
      effect.edit_count++;
      effect.uniform_layout = layout;
   }

   effect.has_field_of_view = ps_fx_has_field_of_view(effect.uniforms);
}

void integrate_compile_locked(State &state, size_t effect_index, const FrameKey &key,
                              const PSFXCompileResult &result) {
   Effect &effect = state.effects[effect_index];
   std::vector<Technique> kept;
   std::vector<Technique> previous;

   for (Technique &technique : state.techniques) {
      (technique.effect == effect_index ? previous : kept).push_back(std::move(technique));
   }

   for (const reshadefx::technique &declared : result.module.techniques) {
      Technique technique;
      auto existing = std::find_if(previous.begin(), previous.end(),
                                   [&](const Technique &item) { return item.name == declared.name; });

      technique.effect = effect_index;
      technique.name = declared.name;
      technique.annotations = declared.annotations;
      technique.blocked = ps_fx_technique_block_reason(declared.name);

      if (existing != previous.end()) {
         // A recompile reloads the effect, as ReShade's reload does: a forced
         // technique runs again for its whole timeout, so one-shot passes fill
         // the textures of the new build, and then turns off again. A
         // quarantined effect stays off all the same.
         bool forced = ps_fx_annotation_int(declared.annotations, "enabled") != 0;
         bool quarantined = state.quarantined.count(effect.name) != 0;

         technique.id = existing->id;
         technique.enabled = ps_fx_technique_runs(existing->enabled || forced, technique.blocked, quarantined);
         std::memcpy(technique.toggle_key, existing->toggle_key, sizeof(technique.toggle_key));

         if (!technique.enabled) {
            technique.time_left_ms = 0;
         } else {
            technique.time_left_ms = forced ? ps_fx_annotation_int(declared.annotations, "timeout")
                                            : existing->time_left_ms;
         }
      } else {
         technique.id = state.next_technique_id++;
         load_technique_state_locked(state, technique);
      }

      kept.push_back(std::move(technique));
   }

   // Keep declaration order: effects in discovery order, techniques in file order.
   std::stable_sort(kept.begin(), kept.end(),
                    [](const Technique &left, const Technique &right) { return left.effect < right.effect; });
   state.techniques = std::move(kept);
   sort_techniques_locked(state);

   // An effect has one set of uniform values, so a compile for a size other than the one on
   // screen may take it over only while it keeps the layout; a frame of that size takes it
   // over itself when it is drawn.
   uint64_t layout = uniform_layout_hash(result.module);
   bool keeps_layout = layout == effect.uniform_layout;
   bool serves_active_size = key == state.active || effect.uniform_layout == 0;

   if (keeps_layout || serves_active_size) {
      adopt_uniforms_locked(state, effect, result.module);
   }
}

std::shared_ptr<Permutation> find_permutation_locked(State &state, const FrameKey &key, id<MTLDevice> device) {
   for (const auto &permutation : state.permutations) {
      if (permutation->key == key && permutation->device == device) {
         return permutation;
      }
   }

   return nullptr;
}

PSFXFrameConfig frame_config_locked(const State &state, const Permutation &permutation) {
   PSFXFrameConfig config;
   config.device = permutation.device;
   config.width = permutation.key.width;
   config.height = permutation.key.height;
   config.color_format = permutation.key.format;
   config.msl_version = state.msl_version != 0 ? state.msl_version : 301;
   config.texture_search_paths = state.texture_paths;

   return config;
}

id<MTLTexture> make_target(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                        width:width
                                                                                       height:height
                                                                                    mipmapped:NO];
   descriptor.storageMode = MTLStorageModePrivate;
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

   return [device newTextureWithDescriptor:descriptor];
}

bool frame_size_has_headroom(id<MTLDevice> device, const FrameKey &key) {
   return ps_fx_gpu_has_headroom(device.currentAllocatedSize, ps_fx_frame_size_request(key.width, key.height),
                                 device.recommendedMaxWorkingSetSize);
}

std::shared_ptr<Permutation> create_permutation_locked(State &state, const FrameKey &key, id<MTLDevice> device) {
   auto permutation = std::make_shared<Permutation>();
   permutation->key = key;
   permutation->device = device;
   permutation->queue = [device newCommandQueue];
   permutation->color = make_target(device, key.format, key.width, key.height);
   permutation->empty = make_target(device, MTLPixelFormatRGBA8Unorm, 1, 1);

   MTLPixelFormat srgb_format = ps_fx_srgb_variant(key.format);
   bool frame_has_srgb_view = permutation->color != nil && srgb_format != MTLPixelFormatInvalid;

   if (frame_has_srgb_view) {
      permutation->color_srgb = [permutation->color newTextureViewWithPixelFormat:srgb_format];
   }

   permutation->built.resize(state.effects.size());
   permutation->built_generation.resize(state.effects.size(), 0);
   permutation->built_layout.resize(state.effects.size(), 0);
   permutation->errors.resize(state.effects.size());
   permutation->queued.resize(state.effects.size(), 0);

   if (permutation->queue == nil || permutation->color == nil || permutation->empty == nil) {
      return nullptr;
   }

   // The 1x1 texture stands in for semantics nothing provides; it must read
   // as zero, as ReShade's empty view does.
   id<MTLCommandBuffer> command_buffer = [permutation->queue commandBuffer];
   MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
   clear.colorAttachments[0].texture = permutation->empty;
   clear.colorAttachments[0].loadAction = MTLLoadActionClear;
   clear.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
   clear.colorAttachments[0].storeAction = MTLStoreActionStore;
   [[command_buffer renderCommandEncoderWithDescriptor:clear] endEncoding];
   [command_buffer commit];

   state.permutations.push_back(permutation);
   std::string dropped;

   while (true) {
      std::vector<uint64_t> last_used;

      for (const auto &kept : state.permutations) {
         last_used.push_back(kept->last_used);
      }

      size_t in_use = state.permutations.size() - 1;
      size_t drop = ps_fx_frame_size_to_drop(last_used, in_use, kMaxPermutations);

      if (drop == SIZE_MAX) {
         break;
      }

      const FrameKey &gone = state.permutations[drop]->key;
      char dropped_size[96];
      snprintf(dropped_size, sizeof(dropped_size), "%ux%u %s", gone.width, gone.height,
               ps_fx_format_name(gone.format));
      dropped += (dropped.empty() ? "" : ", ") + std::string(dropped_size);
      state.permutations.erase(state.permutations.begin() + static_cast<std::ptrdiff_t>(drop));
   }

   char line[160];
   snprintf(line, sizeof(line), "PERMUTATION %ux%u %s", key.width, key.height, ps_fx_format_name(key.format));
   log_line(dropped.empty() ? std::string(line) : std::string(line) + " (dropped " + dropped + ")");

   return permutation;
}

// Performance Mode compiles an effect's preset values in; a compile takes
// only that effect's section, not the whole preset.
void copy_preset_section(const PSFXIni &from, const std::string &section, PSFXIni &to) {
   for (const std::string &key : from.key_names(section)) {
      to.set_strings(section, key, *from.find(section, key));
   }
}

bool same_preset_section(const PSFXIni &left, const PSFXIni &right, const std::string &section) {
   std::vector<std::string> keys = left.key_names(section);

   if (keys.size() != right.key_names(section).size()) {
      return false;
   }

   return std::all_of(keys.begin(), keys.end(), [&](const std::string &key) {
      const PSFXIni::Values *other = right.find(section, key);
      return other != nullptr && *other == *left.find(section, key);
   });
}

// Uniforms whose source only a ReShade add-on or Windows provides read zero
// here; the log says which, so an effect that looks wrong can be explained.
void log_unknown_sources(const std::string &effect_name, const reshadefx::effect_module &module) {
   std::set<std::string> unknown;

   for (const reshadefx::uniform &uniform : module.uniforms) {
      std::string_view source = ps_fx_annotation_string(uniform.annotations, "source");

      if (ps_fx_special_from_source(source) == PSFXSpecial::unknown) {
         unknown.insert(std::string(source));
      }
   }

   if (unknown.empty()) {
      return;
   }

   std::string names;

   for (const std::string &source : unknown) {
      names += (names.empty() ? "" : ", ") + source;
   }

   log_line("SOURCES " + effect_name + " reads zero from: " + names);
}

// A stale job leaves the mark of a newer job for the same size, which would
// otherwise be queued again by the next frame.
void finish_compiling_locked(Effect &effect, const Job &job) {
   auto mark = effect.compiling.find(job.key);

   if (mark != effect.compiling.end() && mark->second == job.generation) {
      effect.compiling.erase(mark);
   }
}

void run_compile(Job job) {
   State &state = runtime();
   PSFXCompileRequest request;
   std::string name;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (job.effect >= state.effects.size()) {
         return;
      }

      Effect &effect = state.effects[job.effect];

      if (effect.generation != job.generation) {
         finish_compiling_locked(effect, job);

         return;
      }

      name = effect.name;
      request.source_file = effect.path;
      request.include_paths = state.include_paths;
      request.definitions = definitions_for(state, effect.name);
      request.buffer_width = job.key.width;
      request.buffer_height = job.key.height;
      request.color_format = ps_fx_reshade_format(job.key.format);
      request.color_bit_depth = ps_fx_format_bit_depth(job.key.format);
      request.msl_version = state.msl_version != 0 ? state.msl_version : 301;
      request.performance_mode = state.performance_mode;

      if (state.performance_mode) {
         request.preset_section = effect.name;
         copy_preset_section(state.preset, effect.name, request.preset);
      }
   }

   auto result = std::make_shared<PSFXCompileResult>(ps_fx_compile(request));
   std::lock_guard<std::mutex> lock(state.mutex);

   if (job.effect >= state.effects.size()) {
      return;
   }

   Effect &effect = state.effects[job.effect];

   finish_compiling_locked(effect, job);

   if (effect.generation != job.generation) {
      return;
   }

   std::shared_ptr<const PSFXCompileResult> shared = result;

   // Results for sizes no frame uses any more only cost memory.
   for (auto it = effect.compiled.begin(); it != effect.compiled.end();) {
      bool in_use = it->first == state.active
         || std::any_of(state.permutations.begin(), state.permutations.end(),
                        [&it](const auto &permutation) { return permutation->key == it->first; });

      it = in_use ? std::next(it) : effect.compiled.erase(it);
   }

   effect.compiled[job.key] = shared;
   effect.latest = shared;
   std::string depth_problem;
   effect.depth_decoding = depth_decoding_for(*result, request.definitions, depth_problem);

   if (!depth_problem.empty() && depth_problem != effect.depth_problem) {
      log_line("DEPTH " + name + ": " + depth_problem + ", so it gets no depth while it reads distance");
   }

   effect.depth_problem = depth_problem;
   effect.errors = result->errors;
   effect.failed = !result->success;
   effect.compile_ms = result->preprocess_ms + result->parse_ms + result->translate_ms;
   effect.status_since = Clock::now();

   char line[512];
   snprintf(line, sizeof(line), "COMPILE %s %s %ux%u %.0fms entry=%zu techniques=%zu%s%s", name.c_str(),
            result->success ? "ok" : "failed", job.key.width, job.key.height, effect.compile_ms,
            result->entry_points.size(), result->module.techniques.size(),
            result->errors.empty() ? "" : " : ", result->errors.substr(0, 300).c_str());
   log_line(line);

   if (!result->success) {
      return;
   }

   log_unknown_sources(name, result->module);
   integrate_compile_locked(state, job.effect, job.key, *result);

   if (effect_has_enabled_technique(state, job.effect)) {
      request_builds_for_effect_locked(state, job.effect);
   }
}

void run_build(Job job) {
   State &state = runtime();
   std::shared_ptr<const PSFXCompileResult> compiled;
   PSFXFrameConfig config;
   std::shared_ptr<Permutation> permutation = job.permutation;
   std::string name;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (job.effect >= state.effects.size() || job.effect >= permutation->built.size()) {
         return;
      }

      Effect &effect = state.effects[job.effect];
      auto found = effect.compiled.find(permutation->key);

      if (effect.generation != job.generation || found == effect.compiled.end()) {
         permutation->queued[job.effect] = 0;

         return;
      }

      name = effect.name;
      compiled = found->second;
      config = frame_config_locked(state, *permutation);
   }

   std::string errors;
   ps_fx_release_effect_textures(permutation->registry, job.effect);
   std::shared_ptr<PSFXBuiltEffect> built;

   @try {
      try {
         built = ps_fx_build_effect(config, *compiled, permutation->registry, permutation->queue, job.effect, errors);
      } catch (const std::exception &exception) {
         errors += std::string("error: ") + exception.what() + "\n";
         built = nullptr;
      }
   } @catch (NSException *exception) {
      errors += std::string("error: Metal rejected the effect: ")
         + (exception.reason != nil ? exception.reason.UTF8String : "unknown reason") + "\n";
      built = nullptr;
   }

   if (built == nullptr) {
      ps_fx_release_effect_textures(permutation->registry, job.effect);
   }

   std::lock_guard<std::mutex> lock(state.mutex);

   permutation->queued[job.effect] = 0;

   if (job.effect >= state.effects.size() || state.effects[job.effect].generation != job.generation) {
      return;
   }

   Effect &effect = state.effects[job.effect];
   permutation->built[job.effect] = built;
   permutation->built_generation[job.effect] = job.generation;
   permutation->built_layout[job.effect] = uniform_layout_hash(compiled->module);
   permutation->errors[job.effect] = built == nullptr ? errors : std::string();
   effect.status_since = Clock::now();

   char line[512];
   snprintf(line, sizeof(line), "BUILD %s %s %ux%u %.0fms%s%s", name.c_str(), built != nullptr ? "ok" : "failed",
            config.width, config.height, built != nullptr ? built->build_ms : 0.0,
            errors.empty() ? "" : " : ", errors.substr(0, 300).c_str());
   log_line(line);
}

std::atomic<bool> g_exiting(false);
std::atomic<int> g_running_jobs(0);
std::atomic<bool> g_start_requested(false);
std::atomic<bool> g_start_dispatched(false);
std::atomic<bool> g_after_ui(false);
std::atomic<bool> g_frame_generation(false);
std::atomic<bool> g_steady_effects(false);
// Whether the loaded preset makes field-of-view uniforms follow the camera, readable without the state lock.
std::atomic<bool> g_measured_fov_enabled(false);
// The camera the bridge measured; zero while no valid camera was seen. The three values are written
// one after another, which is good enough for a number on a page and for an angle in a uniform.
std::atomic<float> g_measured_field_of_view(0.0f);
std::atomic<float> g_measured_near_plane(0.0f);
std::atomic<float> g_measured_aspect(0.0f);
constexpr int64_t kCameraReadoutLapseMilliseconds = 1000;
// Milliseconds on the steady clock of the last readout request; a lapse ago before the first.
std::atomic<int64_t> g_camera_readout_requested_ms(-kCameraReadoutLapseMilliseconds);

// Set once when the runtime starts, read at exit without taking any lock.
std::string *g_guard_path = nullptr;

// The same path as plain characters, for a signal handler, which may not
// touch a std::string.
char g_guard_path_chars[1024] = {0};

std::string errno_text(const std::string &path) {
   return path + ": " + std::strerror(errno);
}

// The file matters exactly when the machine goes down right after a write,
// so it is pushed to the disk rather than left in the cache. F_FULLFSYNC also
// flushes the drive's own cache; fsync is the fallback where it is refused.
bool sync_to_disk(int descriptor) {
   return fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0;
}

// Writes through a sibling renamed over the file, so a write that fails leaves
// the previous list in place. Returns why it failed, or an empty string once
// the list is on disk.
std::string write_guard_file(const std::string &path, const std::set<std::string> &names) {
   if (names.empty()) {
      bool removed = unlink(path.c_str()) == 0 || errno == ENOENT;

      return removed ? std::string() : errno_text(path);
   }

   std::string text;

   for (const std::string &name : names) {
      text += name + "\n";
   }

   std::string partial = path + ".partial";
   int file = open(partial.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);

   if (file < 0) {
      return errno_text(partial);
   }

   size_t offset = 0;

   while (offset < text.size()) {
      ssize_t written = write(file, text.data() + offset, text.size() - offset);

      if (written < 0 && errno == EINTR) {
         continue;
      }

      if (written <= 0) {
         break;
      }

      offset += static_cast<size_t>(written);
   }

   bool complete = offset == text.size();
   std::string failure = !complete ? errno_text(partial) : !sync_to_disk(file) ? errno_text(partial) : std::string();

   if (close(file) != 0 && failure.empty()) {
      failure = errno_text(partial);
   }

   if (failure.empty() && rename(partial.c_str(), path.c_str()) != 0) {
      failure = errno_text(path);
   }

   if (!failure.empty()) {
      unlink(partial.c_str());

      return failure;
   }

   // The rename is on disk only once the folder is.
   std::string folder = fs::path(path).parent_path().string();
   int directory = open(folder.c_str(), O_RDONLY);
   bool folder_synced = directory >= 0 && sync_to_disk(directory);

   if (directory >= 0) {
      close(directory);
   }

   return folder_synced ? std::string() : errno_text(folder);
}

// Process exit runs C++ static destructors, including the compiler's keyword
// tables, while a worker may still be compiling. This runs first and waits a
// bounded time for the jobs in flight; no new job starts after it.
void drain_workers_at_exit() {
   g_exiting = true;

   // A normal exit is not a crash: nothing needs turning off next launch.
   if (g_guard_path != nullptr) {
      unlink(g_guard_path->c_str());
   }

   for (int attempt = 0; attempt < 600 && g_running_jobs.load() > 0; attempt++) {
      usleep(5000);
   }
}

constexpr const char *kWarmupEffect = R"(uniform float Strength < ui_type = "slider"; > = 1.0;
texture BackBufferTex : COLOR;
sampler BackBuffer { Texture = BackBufferTex; };
texture WarmTex { Width = 8; Height = 8; Format = RGBA8; };
storage WarmStorage { Texture = WarmTex; };
void WarmVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD)
{
   texcoord.x = (id == 2) ? 2.0 : 0.0;
   texcoord.y = (id == 1) ? 2.0 : 0.0;
   position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}
float4 WarmPS(float4 position : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
   float4 color = tex2D(BackBuffer, texcoord);
   [loop] for (int index = 0; index < 4; index++) { color.rgb = max(max(color.r, color.g), color.b) * Strength; }
   return color;
}
void WarmCS(uint3 id : SV_DispatchThreadID) { tex2Dstore(WarmStorage, id.xy, float4(1.0, 1.0, 1.0, 1.0)); }
technique Warm
{
   pass { ComputeShader = WarmCS<8, 8>; DispatchSizeX = 1; DispatchSizeY = 1; }
   pass { VertexShader = WarmVS; PixelShader = WarmPS; }
}
)";

// Runs the whole compiler once so its function-local tables exist before the
// exit drain is registered: exit handlers run in reverse registration order,
// so the drain then runs before those tables are destroyed. The result is also
// a startup check of the compiler itself.
void warm_up_compiler_and_register_exit_drain() {
   fs::path file = fs::temp_directory_path() / ("prismshade_fx_warmup_" + std::to_string(getpid()) + ".fx");
   std::error_code error;

   {
      FILE *stream = fopen(file.c_str(), "wb");

      if (stream != nullptr) {
         fputs(kWarmupEffect, stream);
         fclose(stream);
      }
   }

   PSFXCompileRequest request;
   request.source_file = file;
   request.msl_version = 301;
   PSFXCompileResult result = ps_fx_compile(request);
   fs::remove(file, error);

   log_line(result.success ? "WARMUP compiler ok"
                           : "WARMUP compiler failed, effects will likely fail too: " + result.errors.substr(0, 400));
   atexit(drain_workers_at_exit);
}

void *worker_main(void *argument) {
   State &state = runtime();

   if (argument != nullptr) {
      warm_up_compiler_and_register_exit_drain();
   }

   for (;;) {
      Job job;

      // Urgent jobs sit at the front. Background compiles, which only fill
      // in the effect list, use one worker at a time once the game renders,
      // so they cost it little CPU; while it loads they use every worker.
      {
         std::unique_lock<std::mutex> lock(state.mutex);
         state.wake.wait(lock, [&state]() {
            bool has_job = !state.jobs.empty();
            bool worker_free_for_job = has_job
               && (state.jobs.front().urgent || state.background_running == 0 || !state.game_frames_seen);
            return worker_free_for_job && !g_exiting.load();
         });
         job = std::move(state.jobs.front());
         state.jobs.pop_front();
         state.background_running += job.urgent ? 0 : 1;
         g_running_jobs++;
      }

      bool background = !job.urgent;

      @autoreleasepool {
         if (job.build) {
            run_build(std::move(job));
         } else {
            run_compile(std::move(job));
         }
      }

      g_running_jobs--;

      if (background) {
         std::lock_guard<std::mutex> lock(state.mutex);
         state.background_running--;
         state.wake.notify_all();
      }
   }

   return nullptr;
}

void start_workers() {
   for (unsigned worker = 0; worker < kWorkerCount; worker++) {
      pthread_attr_t attributes;
      pthread_t thread;

      pthread_attr_init(&attributes);
      pthread_attr_setstacksize(&attributes, kWorkerStackBytes);
      pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
      pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_UTILITY, 0);

      // The first worker warms the compiler up before taking jobs.
      void *warm_up = worker == 0 ? reinterpret_cast<void *>(1) : nullptr;

      if (pthread_create(&thread, &attributes, worker_main, warm_up) != 0) {
         log_line("WORKER could not start a compiler thread");
      }

      pthread_attr_destroy(&attributes);
   }
}

const char *kGeneral = "GENERAL";
const char *kPrismShade = "PRISMSHADE";

struct SavedRevisions {
   std::mutex mutex;
   std::map<std::string, uint64_t> newest;
};

// Never destroyed: saves can still run on other queues while the process
// exits.
SavedRevisions &saved_revisions() {
   static SavedRevisions *saved = new SavedRevisions;

   return *saved;
}

// Snapshots are taken under the runtime lock and saved later on other queues,
// so two saves of one file can overlap or finish out of order. They take
// turns, and one older than the snapshot already written is dropped: every
// snapshot holds the whole file, so the newest one is all that must land.
bool save_snapshot(const PSFXIni &ini, const fs::path &path, uint64_t revision) {
   SavedRevisions &saved = saved_revisions();
   std::lock_guard<std::mutex> lock(saved.mutex);
   uint64_t &newest = saved.newest[path.string()];

   if (revision < newest) {
      return true;
   }

   if (!ini.save_file(path)) {
      log_line("SAVE could not write " + path.u8string());

      return false;
   }

   newest = revision;

   return true;
}

void write_default_config(const fs::path &path) {
   PSFXIni config;
   // ReShade's own default is a reshade-shaders folder beside ReShade.ini.
   // PrismShade keeps effects and textures in one Shaders folder instead
   // (ADR 0006); any search path ReShade.ini lists is still read. The
   // official pack is listed first so its ReShade.fxh wins over modified
   // copies that other packs ship in their own folders.
   std::vector<std::string> search_paths = {
      (ps_fx_shaders_directory() / "reshade-shaders" / "**").u8string(),
      (ps_fx_shaders_directory() / "**").u8string(),
   };

   config.set_strings(kGeneral, "EffectSearchPaths", search_paths);
   config.set_strings(kGeneral, "TextureSearchPaths", search_paths);
   config.set_string(kGeneral, "PresetPath", ".\\ReShadePreset.ini");
   // ReShade writes these four on first run. Roblox's depth is reversed-Z and
   // right side up, which is what the values already say; another game's profile says its own.
   const char *depth_is_reversed = ps_game_profile_active()->depth_reversed ? "1" : "0";

   config.set_definitions(kGeneral, "PreprocessorDefinitions", {
      {"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE", "1000.0"},
      {"RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN", "0"},
      {"RESHADE_DEPTH_INPUT_IS_REVERSED", depth_is_reversed},
      {"RESHADE_DEPTH_INPUT_IS_LOGARITHMIC", "0"},
   });
   save_snapshot(config, path, 0);
}

// Everything a reload reads from disk, gathered without the runtime lock so a
// slow disk or a large search path never stalls the render thread.
struct ReloadPlan {
   fs::path config_path;
   PSFXIni config;
   PSFXSettings settings;
   bool skip_disabled = false;
   bool performance_mode = false;
   bool after_ui = false;
   FrameKey remembered;
   bool remembered_valid = false;
   std::vector<fs::path> include_paths;
   std::vector<fs::path> texture_paths;
   std::vector<fs::path> effect_files;
   PSFXIni preset;
};

// A preset saved beside a browser-renamed download names "Name (1).fx" where the library holds
// "Name.fx"; it is read as the library's file, and saved under that name from then on.
void read_renamed_downloads(PSFXIni &preset, const std::vector<std::string> &library_files) {
   for (const PSFXRenamedFile &file : ps_fx_resolve_renamed_files(preset, library_files)) {
      log_line("PRESET reads " + file.preset_name + " as " + file.library_name);
   }
}

ReloadPlan gather_reload(const fs::path &support) {
   ReloadPlan plan;
   std::error_code error;
   std::string preset;

   plan.config_path = support / "ReShade.ini";
   fs::create_directories(support, error);
   fs::create_directories(ps_fx_shaders_directory(), error);

   if (!fs::exists(plan.config_path, error)) {
      write_default_config(plan.config_path);
   }

   plan.config.load_file(plan.config_path);

   PSFXSettings &settings = plan.settings;
   plan.config.get_strings(kGeneral, "EffectSearchPaths", settings.effect_search_paths);
   plan.config.get_strings(kGeneral, "TextureSearchPaths", settings.texture_search_paths);
   plan.config.get_definitions(kGeneral, "PreprocessorDefinitions", settings.global_definitions);
   plan.config.get_bool(kGeneral, "SkipLoadingDisabledEffects", plan.skip_disabled);
   settings.skip_loading_disabled_effects = plan.skip_disabled;
   plan.config.get_bool(kGeneral, "PerformanceMode", plan.performance_mode);
   plan.config.get_bool(kPrismShade, "ApplyEffectsAfterUI", plan.after_ui);

   uint32_t frame_size[2] = {};
   uint32_t frame_format = 0;
   bool has_frame = plan.config.get_uints(kPrismShade, "LastFrameSize", frame_size, 2)
      && plan.config.get_uints(kPrismShade, "LastFrameFormat", &frame_format, 1);
   bool frame_plausible = frame_size[0] >= 64 && frame_size[1] >= 64 && frame_size[0] <= 16384
      && frame_size[1] <= 16384 && frame_format != 0;

   if (has_frame && frame_plausible) {
      plan.remembered.width = frame_size[0];
      plan.remembered.height = frame_size[1];
      plan.remembered.format = static_cast<MTLPixelFormat>(frame_format);
      plan.remembered_valid = true;
   }

   if (const char *stage = getenv("PS_FX_STAGE")) {
      if (strcmp(stage, "after-ui") == 0 || strcmp(stage, "before-ui") == 0) {
         plan.after_ui = strcmp(stage, "after-ui") == 0;
      }
   }

   if (const char *override_paths = getenv("PS_FX_EFFECT_PATHS")) {
      settings.effect_search_paths = {override_paths};
   }

   if (plan.config.get_string(kGeneral, "PresetPath", preset) && !preset.empty()) {
      bool recursive = false;
      settings.preset_path = resolve_path(preset, support, recursive);
   }

   if (const char *override_preset = getenv("PS_FX_PRESET")) {
      settings.preset_path = override_preset;
   }

   if (settings.preset_path.empty() || !fs::is_directory(settings.preset_path.parent_path(), error)) {
      settings.preset_path = support / "ReShadePreset.ini";
   }

   plan.include_paths = expand_directories(settings.effect_search_paths, support);
   plan.texture_paths = expand_directories(settings.texture_search_paths, support);
   plan.effect_files = find_effect_files(settings.effect_search_paths, support);
   plan.preset.load_file(settings.preset_path);

   std::vector<std::string> library_files;

   for (const fs::path &file : plan.effect_files) {
      library_files.push_back(file.filename().u8string());
   }

   read_renamed_downloads(plan.preset, library_files);

   return plan;
}

void adopt_preset_locked(State &state, PSFXIni preset, const fs::path &path) {
   state.preset = std::move(preset);
   state.preset_path = path;
   state.technique_list.clear();
   state.sorting.clear();
   state.preset_definitions.clear();
   state.effect_definitions.clear();

   state.preset.get_strings("", "Techniques", state.technique_list);
   state.preset.get_strings("", "TechniqueSorting", state.sorting);
   state.preset.get_definitions("", "PreprocessorDefinitions", state.preset_definitions);

   bool real_depth = false;
   state.preset.get_bool("", kRealDepthKey, real_depth);
   state.real_depth = real_depth;

   // Effects follow the measured camera unless the preset turns it off (ADR 0068).
   bool measured_fov = true;
   state.preset.get_bool("", kMeasuredFovKey, measured_fov);
   state.measured_fov = measured_fov;
   g_measured_fov_enabled.store(measured_fov, std::memory_order_relaxed);

   if (state.sorting.empty()) {
      state.config.get_strings(kGeneral, "TechniqueSorting", state.sorting);
   }

   for (const std::string &section : state.preset.section_names()) {
      Definitions definitions;

      if (!section.empty() && state.preset.get_definitions(section, "PreprocessorDefinitions", definitions)) {
         state.effect_definitions[section] = definitions;
      }
   }
}

void invalidate_effect_locked(State &state, size_t effect_index) {
   Effect &effect = state.effects[effect_index];

   effect.generation = ++state.generation_counter;
   effect.compiled.clear();
   effect.compiling.clear();

   for (const auto &permutation : state.permutations) {
      if (effect_index < permutation->errors.size()) {
         permutation->errors[effect_index].clear();
      }
   }

   if (state.active_seen) {
      queue_compile_locked(state, effect_index, state.active, effect_has_enabled_technique(state, effect_index));
   }
}

// Effects that have not started loading, for example those
// SkipLoadingDisabledEffects holds back, compile with the current settings
// when they do, so they are left alone.
bool effect_loaded_or_loading(const Effect &effect) {
   return effect.latest != nullptr || !effect.compiling.empty();
}

void apply_preset_locked(State &state) {
   for (Technique &technique : state.techniques) {
      load_technique_state_locked(state, technique);
   }

   for (Effect &effect : state.effects) {
      if (effect.latest != nullptr && effect.latest->success) {
         effect.uniforms.load_preset(state.preset, effect.name);
         effect.edit_count++;
      }
   }

   sort_techniques_locked(state);

   std::vector<char> enabled = effects_with_enabled_technique(state);

   for (size_t index = 0; index < state.effects.size(); index++) {
      if (enabled[index] != 0) {
         request_builds_for_effect_locked(state, index);
      }
   }

   std::string enabled_names;

   for (const Technique &technique : state.techniques) {
      if (technique.enabled) {
         enabled_names += (enabled_names.empty() ? "" : ", ") + unique_name(state, technique);
      }
   }

   log_line("PRESET techniques on: " + (enabled_names.empty() ? std::string("none") : enabled_names));
}

bool effect_listed_in_preset(const State &state, const std::string &name) {
   return std::any_of(state.technique_list.begin(), state.technique_list.end(), [&name](const std::string &entry) {
      size_t at = entry.find('@');
      return at == std::string::npos || entry.compare(at + 1, std::string::npos, name) == 0;
   });
}

// Whether the preset names this file in a `Technique@File.fx` entry.
bool effect_listed_by_file_in_preset(const State &state, const std::string &name) {
   return std::any_of(state.technique_list.begin(), state.technique_list.end(), [&name](const std::string &entry) {
      size_t at = entry.find('@');
      return at != std::string::npos && entry.compare(at + 1, std::string::npos, name) == 0;
   });
}

// BUFFER_WIDTH and BUFFER_HEIGHT are compiled in, so nothing compiles before
// the first frame tells the real size. Effects the preset enables go first;
// the rest compile in the background so their techniques and variables show,
// unless SkipLoadingDisabledEffects asks for them to wait until requested.
void queue_initial_compiles_locked(State &state) {
   for (size_t index = 0; index < state.effects.size(); index++) {
      bool listed = effect_listed_in_preset(state, state.effects[index].name);

      if (!listed && !state.skip_disabled) {
         queue_compile_locked(state, index, state.active, false);
      }
   }

   for (size_t index = state.effects.size(); index-- > 0;) {
      if (effect_listed_in_preset(state, state.effects[index].name)) {
         queue_compile_locked(state, index, state.active, true);
      }
   }
}

bool is_depth_of_field_effect(const fs::path &file) {
   std::string name = file.filename().u8string();
   auto same_name = [&name](const char *listed) {
      size_t length = std::strlen(listed);
      auto same_letter = [](char a, char b) {
         return std::tolower(static_cast<unsigned char>(a)) == std::tolower(static_cast<unsigned char>(b));
      };

      return name.size() == length && std::equal(name.begin(), name.end(), listed, same_letter);
   };

   return std::any_of(std::begin(kDepthOfFieldEffects), std::end(kDepthOfFieldEffects), same_name);
}

bool named_as_noisy_depth_effect(const std::string &name) {
   std::string lower;

   for (char letter : name) {
      lower += static_cast<char>(std::tolower(static_cast<unsigned char>(letter)));
   }

   bool has_part = std::any_of(std::begin(kSteadiedNameParts), std::end(kSteadiedNameParts),
                               [&lower](const char *part) { return lower.find(part) != std::string::npos; });

   if (has_part) {
      return true;
   }

   std::string word;

   for (size_t index = 0; index <= lower.size(); index++) {
      bool is_letter = index < lower.size() && std::isalnum(static_cast<unsigned char>(lower[index])) != 0;

      if (is_letter) {
         word += lower[index];
         continue;
      }

      bool is_listed = std::any_of(std::begin(kSteadiedNameWords), std::end(kSteadiedNameWords),
                                   [&word](const char *listed) { return word == listed; });

      if (is_listed) {
         return true;
      }

      word.clear();
   }

   return false;
}

uint32_t noise_pattern_pixels(const std::string &effect_name, const std::string &technique_name) {
   std::string lower;

   for (char letter : effect_name + " " + technique_name) {
      lower += static_cast<char>(std::tolower(static_cast<unsigned char>(letter)));
   }

   bool repeats_every_four = std::any_of(std::begin(kFourPixelNoiseNameParts), std::end(kFourPixelNoiseNameParts),
                                         [&lower](const char *part) { return lower.find(part) != std::string::npos; });

   return repeats_every_four ? kFourPixelNoise : kEightPixelNoise;
}

bool technique_reads_depth(const PSFXBuiltTechnique &technique) {
   auto binds_depth = [](const std::vector<PSFXBinding> &bindings) {
      return std::any_of(bindings.begin(), bindings.end(),
                         [](const PSFXBinding &binding) { return binding.slot == PSFXTextureSlot::depth; });
   };

   return std::any_of(technique.passes.begin(), technique.passes.end(), [&binds_depth](const PSFXBuiltPass &pass) {
      return binds_depth(pass.textures) || binds_depth(pass.storages);
   });
}

// Marks the techniques Steady effects smooths and joins neighbours whose noise repeats as often
// into runs, each smoothed as one. Returns the runs, keyed by their techniques.
std::vector<SteadyRun> mark_steady_runs_locked(const State &state, std::vector<RenderItem> &items) {
   std::vector<SteadyRun> runs;
   int previous_run = -1;

   for (RenderItem &item : items) {
      const Effect &effect = state.effects[item.effect];
      const PSFXBuiltTechnique &technique = item.built->techniques[item.technique];
      std::string effect_name = effect.path.stem().u8string();
      bool named = named_as_noisy_depth_effect(effect_name) || named_as_noisy_depth_effect(technique.name);
      bool steadied = named && !effect.depth_of_field && technique_reads_depth(technique);

      if (!steadied) {
         previous_run = -1;
         continue;
      }

      uint32_t pattern_pixels = noise_pattern_pixels(effect_name, technique.name);
      bool joins_previous = previous_run >= 0 && runs[static_cast<size_t>(previous_run)].pattern_pixels == pattern_pixels;

      if (!joins_previous) {
         previous_run = static_cast<int>(runs.size());
         runs.push_back({14695981039346656037ull, pattern_pixels});
         item.starts_steady_run = true;
      }

      SteadyRun &run = runs[static_cast<size_t>(previous_run)];

      item.steady_run = previous_run;
      run.key = (run.key ^ item.technique_id) * 1099511628211ull;
   }

   for (size_t index = 0; index < items.size(); index++) {
      bool next_continues = index + 1 < items.size() && items[index + 1].steady_run == items[index].steady_run;

      items[index].ends_steady_run = items[index].steady_run >= 0 && !next_continues;
   }

   return runs;
}

void discover_effects_locked(State &state, const std::vector<fs::path> &files) {
   state.permutations.clear();
   state.techniques.clear();
   state.order.clear();
   state.jobs.clear();

   std::vector<Effect> effects;

   for (const fs::path &file : files) {
      Effect effect;
      effect.path = file;
      effect.name = file.filename().u8string();
      effect.depth_of_field = is_depth_of_field_effect(file);
      effect.generation = ++state.generation_counter;
      effects.push_back(std::move(effect));
   }

   state.effects = std::move(effects);

   char line[256];
   snprintf(line, sizeof(line), "DISCOVER %zu effects, %zu include directories, preset %s", state.effects.size(),
            state.include_paths.size(), state.preset_path.u8string().c_str());
   log_line(line);

   if (state.active_seen) {
      queue_initial_compiles_locked(state);
   }
}

void compose_preset_locked(State &state) {
   std::vector<std::string> enabled;
   std::vector<std::string> sorted;
   std::set<size_t> saved_effects;

   for (size_t index : state.order) {
      const Technique &technique = state.techniques[index];

      if (ps_fx_annotation_uint(technique.annotations, "nosave") != 0) {
         continue;
      }

      std::string full = unique_name(state, technique);
      // A preset keeps a blocked technique it lists, so it runs again once unblocked.
      bool kept_while_blocked = !technique.blocked.empty() && technique_listed(state, technique);

      if (technique.enabled || kept_while_blocked) {
         enabled.push_back(full);
      }

      if (technique.enabled || technique.toggle_key[0] != 0) {
         saved_effects.insert(technique.effect);
      }

      sorted.push_back(full);

      if (technique.toggle_key[0] != 0) {
         state.preset.set_uints("", "Key" + full, technique.toggle_key, 4);
      } else {
         state.preset.remove_key("", "Key" + full);
      }
   }

   // Entries of effects that have not compiled (still loading, failed, or
   // skipped) are unknown here but still belong to the preset: saving must not
   // drop them. Only effects that compiled and no longer declare the
   // technique, or that a crash turned off, lose their entries.
   auto keeps_unknown_entry = [&state](const std::string &entry) {
      size_t at = entry.find('@');
      std::string technique_name = entry.substr(0, at);
      std::string effect_name = at == std::string::npos ? std::string() : entry.substr(at + 1);
      bool known = std::any_of(state.techniques.begin(), state.techniques.end(), [&](const Technique &technique) {
         bool same_effect = effect_name.empty() || state.effects[technique.effect].name == effect_name;
         return same_effect && technique.name == technique_name;
      });

      if (known || state.quarantined.count(effect_name) != 0) {
         return false;
      }

      bool loaded = std::any_of(state.effects.begin(), state.effects.end(), [&](const Effect &effect) {
         bool named = effect_name.empty() || effect.name == effect_name;
         return named && effect.latest != nullptr && effect.latest->success;
      });

      return !loaded || effect_name.empty();
   };

   enabled = ps_fx_merge_preset_list(state.technique_list, enabled, keeps_unknown_entry);
   sorted = ps_fx_merge_preset_list(state.sorting, sorted, keeps_unknown_entry);

   if (state.preset.has("", "TechniqueSorting") || enabled != sorted) {
      state.preset.set_strings("", "TechniqueSorting", sorted);
   }

   state.preset.set_strings("", "Techniques", enabled);
   state.technique_list = enabled;
   state.sorting = sorted;

   if (!state.preset_definitions.empty()) {
      state.preset.set_definitions("", "PreprocessorDefinitions", state.preset_definitions);
   } else {
      state.preset.remove_key("", "PreprocessorDefinitions");
   }

   for (size_t effect_index : saved_effects) {
      const Effect &effect = state.effects[effect_index];
      auto definitions = state.effect_definitions.find(effect.name);

      if (definitions != state.effect_definitions.end() && !definitions->second.empty()) {
         state.preset.set_definitions(effect.name, "PreprocessorDefinitions", definitions->second);
      } else {
         state.preset.remove_key(effect.name, "PreprocessorDefinitions");
      }

      if (effect.latest != nullptr && effect.latest->success) {
         effect.uniforms.save_preset(state.preset, effect.name);
      }
   }
}

// A save that couldn't be written leaves its edits pending, unless a later
// save has written newer ones since, so the next save or preset switch writes
// them. It is not retried on its own, which would repeat a failing write. The
// overlay says so until a save lands, since a locked file otherwise shows as
// settings that quietly come back at the next start.
void keep_unsaved_edits(State &state, const fs::path &path, uint64_t revision) {
   std::lock_guard<std::mutex> lock(state.mutex);

   if (state.save_revision == revision) {
      state.preset_dirty = true;
   }

   state.save_notice = "Changes are not being saved: " + path.filename().u8string()
      + " could not be written. Unlock the file, or its folder, in Finder.";
}

void note_saved(State &state) {
   std::lock_guard<std::mutex> lock(state.mutex);
   state.save_notice.clear();
}

void schedule_preset_save_locked(State &state) {
   state.preset_dirty = true;

   if (state.save_scheduled) {
      return;
   }

   state.save_scheduled = true;

   dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(NSEC_PER_SEC)),
                  dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                     State &current = runtime();
                     PSFXIni copy;
                     fs::path path;
                     uint64_t revision = 0;

                     {
                        std::lock_guard<std::mutex> lock(current.mutex);
                        current.save_scheduled = false;

                        if (!current.preset_dirty) {
                           return;
                        }

                        compose_preset_locked(current);
                        current.preset_dirty = false;
                        path = current.preset_path;
                        copy = current.preset;
                        revision = ++current.save_revision;
                     }

                     if (save_snapshot(copy, path, revision)) {
                        note_saved(current);
                     } else {
                        keep_unsaved_edits(current, path, revision);
                     }
                  });
}

void request_depth_pipelines_locked(State &state, id<MTLDevice> device) {
   if (state.depth_pipelines_requested && state.depth_pipelines_device == device) {
      return;
   }

   state.depth_pipelines_requested = true;
   state.depth_pipelines_device = device;
   state.depth_copy = nil;
   state.depth_encode = nil;
   state.depth_encode_float = nil;

   // The encode turns Roblox's reversed-Z depth (1 at the near plane, 0 at
   // the far plane) into distance, then into the value the effect's decoding
   // turns back into that distance over its far plane: the inverse of
   // ReShade.fxh's linearization, reversal, logarithmic curve and multiplier,
   // in that order. Distances past the effect's far plane read as its far
   // plane, as the sky does.
   NSString *source = @"#include <metal_stdlib>\n"
      "using namespace metal;\n"
      "struct Position { float4 position [[position]]; };\n"
      "struct Decoding { float far_plane; float multiplier; uint reversed; uint logarithmic; };\n"
      "struct Encode { float near_plane; float far_plane; Decoding decoding; };\n"
      "vertex Position ps_fx_fullscreen(uint id [[vertex_id]]) {\n"
      "   float2 uv = float2((id << 1) & 2, id & 2);\n"
      "   Position out;\n"
      "   out.position = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
      "   return out;\n"
      "}\n"
      "static float encode_depth(float roblox, constant Encode &e) {\n"
      "   float distance = e.near_plane * e.far_plane / (e.near_plane + roblox * (e.far_plane - e.near_plane));\n"
      "   float far_plane = e.decoding.far_plane;\n"
      "   float linear_depth = saturate(distance / far_plane);\n"
      "   float value = linear_depth * far_plane / (1.0 + linear_depth * (far_plane - 1.0));\n"
      "   value = e.decoding.reversed != 0 ? 1.0 - value : value;\n"
      "   if (e.decoding.logarithmic != 0) {\n"
      "      value = log(0.01 * value + 1.0) / log(1.01);\n"
      "   }\n"
      "   return value / e.decoding.multiplier;\n"
      "}\n"
      "fragment float ps_fx_copy_depth(Position in [[stage_in]], depth2d<float> depth [[texture(0)]]) {\n"
      "   return depth.read(uint2(in.position.xy));\n"
      "}\n"
      "fragment float ps_fx_encode_depth(Position in [[stage_in]], depth2d<float> depth [[texture(0)]],\n"
      "                                  constant Encode &e [[buffer(0)]]) {\n"
      "   return encode_depth(depth.read(uint2(in.position.xy)), e);\n"
      "}\n"
      "fragment float ps_fx_encode_float_depth(Position in [[stage_in]], texture2d<float> depth [[texture(0)]],\n"
      "                                        constant Encode &e [[buffer(0)]]) {\n"
      "   return encode_depth(depth.read(uint2(in.position.xy)).r, e);\n"
      "}\n";

   // Metal calls the completion handler on the calling thread when the
   // library is already in its shader cache, so the compile starts from
   // another queue: the caller holds the runtime lock, and the handler takes it.
   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      NSError *error = nil;
      id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
      auto make_pipeline = [&](NSString *fragment_name) -> id<MTLRenderPipelineState> {
         MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
         descriptor.vertexFunction = [library newFunctionWithName:@"ps_fx_fullscreen"];
         descriptor.fragmentFunction = [library newFunctionWithName:fragment_name];
         descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;

         NSError *pipeline_error = nil;
         id<MTLRenderPipelineState> pipeline = library == nil
            ? nil
            : [device newRenderPipelineStateWithDescriptor:descriptor error:&pipeline_error];

         if (pipeline == nil) {
            NSError *reported = pipeline_error != nil ? pipeline_error : error;
            log_line(std::string("DEPTH pipeline ") + fragment_name.UTF8String + " failed: "
                     + (reported != nil ? reported.localizedDescription.UTF8String : "unknown"));
         }

         return pipeline;
      };

      id<MTLRenderPipelineState> copy = make_pipeline(@"ps_fx_copy_depth");
      id<MTLRenderPipelineState> encode = make_pipeline(@"ps_fx_encode_depth");
      id<MTLRenderPipelineState> encode_float = make_pipeline(@"ps_fx_encode_float_depth");

      State &current = runtime();
      std::lock_guard<std::mutex> lock(current.mutex);

      if (current.depth_pipelines_device == device) {
         current.depth_copy = copy;
         current.depth_encode = encode;
         current.depth_encode_float = encode_float;
      }
   });
}

// The float copy ps_fx_snapshot_depth makes of Roblox's depth.
bool depth_is_float_copy(id<MTLTexture> depth) {
   return depth != nil && depth.pixelFormat == MTLPixelFormatR32Float && depth.sampleCount == 1
      && depth.textureType == MTLTextureType2D && (depth.usage & MTLTextureUsageShaderRead) != 0;
}

bool depth_copy_accepts(id<MTLTexture> depth) {
   bool is_depth_format = depth.pixelFormat == MTLPixelFormatDepth32Float
      || depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8
      || depth.pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8;

   return depth.sampleCount == 1 && depth.textureType == MTLTextureType2D
      && (depth.usage & MTLTextureUsageShaderRead) != 0 && is_depth_format;
}

void encode_depth_pass(id<MTLCommandBuffer> command_buffer, id<MTLRenderPipelineState> pipeline, id<MTLTexture> depth,
                       id<MTLTexture> target, const DepthEncodeConstants *constants) {
   MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
   descriptor.colorAttachments[0].texture = target;
   descriptor.colorAttachments[0].loadAction = MTLLoadActionDontCare;
   descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:descriptor];
   [encoder setRenderPipelineState:pipeline];
   [encoder setFragmentTexture:depth atIndex:0];

   if (constants != nullptr) {
      [encoder setFragmentBytes:constants length:sizeof(*constants) atIndex:0];
   }

   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
}

// Roblox's depth unchanged, as ReShade gets it on Windows: the float copy as
// it is, or the depth texture copied out of its depth format. Nil while the
// copy pipeline compiles.
id<MTLTexture> srgb_view_of_scene(Permutation &permutation, id<MTLTexture> scene) {
   MTLPixelFormat srgb_format = ps_fx_srgb_variant(permutation.key.format);
   bool scene_has_srgb_view = srgb_format != MTLPixelFormatInvalid && scene.pixelFormat == permutation.key.format;

   if (!scene_has_srgb_view) {
      return nil;
   }

   uintptr_t source = reinterpret_cast<uintptr_t>((__bridge void *)scene);
   bool view_is_current = permutation.scene_srgb != nil && permutation.scene_srgb_source == source;

   if (!view_is_current) {
      permutation.scene_srgb = [scene newTextureViewWithPixelFormat:srgb_format];
      permutation.scene_srgb_source = source;
   }

   return permutation.scene_srgb;
}

id<MTLTexture> windows_depth_for(Permutation &permutation, id<MTLCommandBuffer> command_buffer,
                                 id<MTLRenderPipelineState> copy, id<MTLTexture> depth) {
   if (depth_is_float_copy(depth)) {
      return depth;
   }

   if (copy == nil || depth == nil) {
      return nil;
   }

   bool needs_texture = permutation.raw_depth == nil || permutation.raw_depth.width != depth.width
      || permutation.raw_depth.height != depth.height;

   if (needs_texture) {
      permutation.raw_depth = make_target(permutation.device, MTLPixelFormatR32Float, depth.width, depth.height);
   }

   if (permutation.raw_depth != nil) {
      encode_depth_pass(command_buffer, copy, depth, permutation.raw_depth, nullptr);
   }

   return permutation.raw_depth;
}

// The permutation's texture holding depth for `decoding`, written once per
// frame. A decoding seen for the first time takes the least recently used
// slot once kMaxDepthDecodings are kept.
id<MTLTexture> encoded_depth_for(Permutation &permutation, id<MTLCommandBuffer> command_buffer,
                                 id<MTLRenderPipelineState> pipeline, id<MTLTexture> depth, PSFXClipPlanes clip,
                                 const DepthDecoding &decoding, uint64_t serial) {
   std::vector<EncodedDepth> &depths = permutation.depths;
   auto found = std::find_if(depths.begin(), depths.end(),
                             [&decoding](const EncodedDepth &encoded) { return encoded.decoding == decoding; });

   if (found == depths.end()) {
      if (depths.size() < kMaxDepthDecodings) {
         depths.emplace_back();
         found = depths.end() - 1;
      } else {
         found = std::min_element(depths.begin(), depths.end(), [](const EncodedDepth &a, const EncodedDepth &b) {
            return a.serial < b.serial;
         });
      }

      found->decoding = decoding;
      found->serial = 0;
   }

   bool needs_texture = found->texture == nil || found->texture.width != depth.width
      || found->texture.height != depth.height;

   if (needs_texture) {
      found->texture = make_target(permutation.device, MTLPixelFormatR32Float, depth.width, depth.height);
      found->serial = 0;
   }

   if (found->texture == nil) {
      return nil;
   }

   if (found->serial != serial) {
      DepthEncodeConstants constants;
      constants.near_plane = clip.near_plane;
      constants.far_plane = clip.far_plane;
      constants.decoding = decoding;
      encode_depth_pass(command_buffer, pipeline, depth, found->texture, &constants);
      found->serial = serial;
   }

   return found->texture;
}

id<MTLBuffer> acquire_uniform_buffer(id<MTLDevice> device, NSUInteger length) {
   std::lock_guard<std::mutex> lock(pool_mutex());
   std::vector<id<MTLBuffer>> &pool = uniform_pool();

   for (auto it = pool.begin(); it != pool.end(); ++it) {
      if ((*it).device == device && (*it).length >= length) {
         id<MTLBuffer> buffer = *it;
         pool.erase(it);

         return buffer;
      }
   }

   return [device newBufferWithLength:std::max(length, kUniformBufferMinimum)
                              options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
}

void release_uniform_buffer(id<MTLBuffer> buffer) {
   std::lock_guard<std::mutex> lock(pool_mutex());
   std::vector<id<MTLBuffer>> &pool = uniform_pool();

   if (pool.size() < 8) {
      pool.push_back(buffer);
   }
}

std::vector<id<MTLCounterSampleBuffer>> &timestamp_pool() {
   static std::vector<id<MTLCounterSampleBuffer>> *pool = new std::vector<id<MTLCounterSampleBuffer>>();

   return *pool;
}

// Room for a start and an end timestamp per timed technique.
id<MTLCounterSampleBuffer> acquire_timestamp_buffer(id<MTLDevice> device) {
   {
      std::lock_guard<std::mutex> lock(pool_mutex());
      std::vector<id<MTLCounterSampleBuffer>> &pool = timestamp_pool();

      for (auto it = pool.begin(); it != pool.end(); ++it) {
         if ((*it).device == device) {
            id<MTLCounterSampleBuffer> buffer = *it;
            pool.erase(it);

            return buffer;
         }
      }
   }

   id<MTLCounterSet> timestamp_set = nil;

   for (id<MTLCounterSet> counter_set in device.counterSets) {
      if ([counter_set.name isEqualToString:MTLCommonCounterSetTimestamp]) {
         timestamp_set = counter_set;
      }
   }

   if (timestamp_set == nil) {
      return nil;
   }

   MTLCounterSampleBufferDescriptor *descriptor = [[MTLCounterSampleBufferDescriptor alloc] init];
   descriptor.counterSet = timestamp_set;
   descriptor.storageMode = MTLStorageModeShared;
   descriptor.sampleCount = kTimedTechniques * 2;
   descriptor.label = @"PrismShade technique times";

   return [device newCounterSampleBufferWithDescriptor:descriptor error:nil];
}

void release_timestamp_buffer(id<MTLCounterSampleBuffer> buffer) {
   std::lock_guard<std::mutex> lock(pool_mutex());
   std::vector<id<MTLCounterSampleBuffer>> &pool = timestamp_pool();

   if (pool.size() < 4) {
      pool.push_back(buffer);
   }
}

// Input that happened since the last frame is handed to effects once.
void clear_frame_input_deltas_locked(State &state) {
   state.inputs.mouse_wheel_delta = 0.0f;
   state.inputs.mouse_delta_x = 0.0f;
   state.inputs.mouse_delta_y = 0.0f;
   std::memset(state.inputs.key_pressed, 0, sizeof(state.inputs.key_pressed));
   std::memset(state.inputs.mouse_pressed, 0, sizeof(state.inputs.mouse_pressed));
}

void set_bypass_locked(State &state, const std::string &reason) {
   if (state.bypass_reason == reason) {
      return;
   }

   state.bypass_reason = reason;

   if (!reason.empty()) {
      log_line("BYPASS " + reason);
   }
}

// A command buffer carrying effects that fails on the GPU (a fault, a
// timeout) takes the game's frame with it and resets the GPU, so effects stop
// at the first failure no changed effect explains, until the next reload.
bool effect_confirmed(const Effect &effect) {
   return effect.confirmed_generation == effect.generation && effect.confirmed_edit == effect.edit_count;
}

dispatch_queue_t guard_queue() {
   static dispatch_queue_t queue = dispatch_queue_create("com.prismshade.fx.guard", DISPATCH_QUEUE_SERIAL);

   return queue;
}

// Brings the guard file in line with the effects that are enabled and not
// confirmed yet. One write is scheduled at a time and writes whatever is
// wanted when it runs, so a burst of changes costs one sync rather than one
// per change, and every finished write updates what the render path sees.
void request_guard_locked(State &state) {
   if (g_guard_path == nullptr) {
      return;
   }

   std::set<std::string> names;
   std::vector<char> enabled = effects_with_enabled_technique(state);

   for (size_t index = 0; index < state.effects.size(); index++) {
      if (enabled[index] != 0 && !effect_confirmed(state.effects[index])) {
         names.insert(state.effects[index].name);
      }
   }

   bool waiting_to_retry = state.guard_write_failed && Clock::now() < state.guard_retry_at;

   if (names == state.guard_requested || waiting_to_retry) {
      return;
   }

   state.guard_requested = names;

   if (state.guard_write_scheduled) {
      return;
   }

   state.guard_write_scheduled = true;
   std::string path = *g_guard_path;

   dispatch_async(guard_queue(), ^{
      State &current = runtime();
      std::set<std::string> wanted;

      {
         std::lock_guard<std::mutex> lock(current.mutex);
         current.guard_write_scheduled = false;
         wanted = current.guard_requested;
      }

      std::string failure = write_guard_file(path, wanted);

      std::lock_guard<std::mutex> lock(current.mutex);

      // The previous list is still on disk, so new code keeps waiting for its
      // name to reach it. The write is tried again a second later.
      if (!failure.empty()) {
         if (!current.guard_write_failed) {
            log_line("GUARD not written, new effect code waits until it is: " + failure);
         }

         current.guard_write_failed = true;
         current.guard_retry_at = Clock::now() + std::chrono::seconds(1);
         current.guard_requested = current.guard_on_disk;

         return;
      }

      if (current.guard_write_failed) {
         log_line("GUARD written again");
      }

      current.guard_write_failed = false;
      current.guard_on_disk = wanted;

      // Changes that arrived during the write are written next.
      if (current.guard_requested != wanted && !current.guard_write_scheduled) {
         current.guard_requested = wanted;
         request_guard_locked(current);
      }
   });
}

// Frames that stay long on the GPU starve the window server, which draws the
// whole screen; effects pause before that goes on (ADR 0019).
void note_frame_load_locked(State &state, double finished_seconds, double gpu_seconds, uint64_t serial) {
   bool counted = serial > state.load_watch_serial && state.load_pause.empty();

   if (!counted || !state.load_watch.over_limit_after(finished_seconds, gpu_seconds * 1000.0)) {
      return;
   }

   char notice[320];
   snprintf(notice, sizeof(notice),
            "Paused effects: frames took %.0f ms on the GPU with them on, over PrismShade's %.0f ms limit, which "
            "keeps the Mac's screen responsive. Turning an effect off or changing a setting lets them run again.",
            state.load_watch.average_ms(), state.load_watch.limit_ms());
   state.load_pause = notice;
   state.fault_notice = notice;
   log_line(std::string("LOAD ") + notice);
}

// Values are never clamped, so a loop count typed into a slider can keep the
// GPU busy until macOS kills the command buffer, and the game's frame with it.
// The effect changed last is turned off, and the preset saved without it, so
// the next launch does not fault again; effects stop entirely only when
// faults continue after that.
void note_gpu_result(id<MTLCommandBuffer> finished, uint64_t serial) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   double gpu_seconds = finished.GPUEndTime - finished.GPUStartTime;
   bool failed = finished.status == MTLCommandBufferStatusError;
   bool slow = !failed && gpu_seconds > kSlowFrameSeconds;

   if (!failed && !slow) {
      state.gpu_failures = 0;
      note_frame_load_locked(state, finished.GPUEndTime, gpu_seconds, serial);
      bool confirmed_any = false;

      for (Effect &effect : state.effects) {
         bool pending_current = effect.pending_serial != 0 && effect.pending_generation == effect.generation
            && effect.pending_edit == effect.edit_count;

         if (!effect_confirmed(effect) && pending_current && serial >= effect.pending_serial + kConfirmFrames) {
            effect.confirmed_generation = effect.generation;
            effect.confirmed_edit = effect.edit_count;
            confirmed_any = true;
         }
      }

      if (confirmed_any || !state.guard_requested.empty() || state.guard_write_failed) {
         request_guard_locked(state);
      }

      return;
   }

   char slow_text[96];
   snprintf(slow_text, sizeof(slow_text), "a frame took %.0f ms on the GPU", gpu_seconds * 1000.0);
   std::string reason = slow ? std::string(slow_text)
      : (finished.error != nil ? finished.error.localizedDescription.UTF8String : "unknown");
   bool someone_elses = failed && !ps_fx_gpu_error_blames_effects(finished.error != nil ? finished.error.code : 0, reason);

   if (someone_elses) {
      log_line("GPU frame with effects discarded by a GPU reset effects did not cause: " + reason);

      return;
   }

   log_line("GPU frame with effects failed: " + reason);

   if (serial <= state.fault_cleared_serial) {
      return;
   }

   size_t culprit = state.last_changed_effect;

   if (culprit < state.effects.size()) {
      for (Technique &technique : state.techniques) {
         if (technique.effect == culprit && technique.enabled) {
            technique.enabled = false;
            log_technique_change(state, technique, "GPU fault");
         }
      }

      state.last_changed_effect = SIZE_MAX;
      state.fault_cleared_serial = state.encode_serial;
      state.gpu_failures = 0;
      schedule_preset_save_locked(state);
      request_guard_locked(state);
      state.fault_notice = "Turned off " + state.effects[culprit].name
         + ": the GPU faulted after its settings changed (" + reason + ").";
      log_line("FAULT " + state.fault_notice);

      return;
   }

   state.gpu_failures++;

   if (state.gpu_failures >= kMaxGpuFailures) {
      state.fatal = true;
      set_bypass_locked(state, "the GPU failed a frame with effects (" + reason
                                  + "); effects stay off until they reload, so the GPU is not reset again");
      state.fault_notice = "Stopped effects: the GPU failed a frame with them on (" + reason
         + "). They stay off until they reload, so the Mac's GPU is not reset again.";
      log_line("FAULT " + state.fault_notice);
   }
}

// Starts or stops per-technique times as the Statistics page asks, and
// forgets the times of each technique that no longer renders. Returns
// whether this frame is timed; GPU times also need stage-boundary sampling.
bool update_technique_times_locked(State &state, id<MTLDevice> device, const std::vector<RenderItem> &items) {
   bool wanted = Clock::now() - state.technique_times_requested < kTechniqueTimesHold;

   if (!wanted) {
      state.technique_times_measuring = false;

      return false;
   }

   if (!state.technique_times_measuring) {
      state.technique_times_measuring = true;

      for (Technique &technique : state.techniques) {
         technique.cpu_ms = 0.0;
         technique.gpu_ms = 0.0;
      }

      // Intel and AMD drivers have crashed on reading counter sets (MoltenVK carries
      // workarounds for both), and the times are only a readout; Apple GPUs only.
      bool apple_gpu = [device supportsFamily:MTLGPUFamilyApple1];
      bool can_sample = apple_gpu && [device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary];

      if (can_sample) {
         [device sampleTimestamps:&state.calibration_cpu gpuTimestamp:&state.calibration_gpu];
      } else if (!state.gpu_times_unsupported) {
         state.gpu_times_unsupported = true;
         log_line(apple_gpu ? "GPU TIMES unavailable: this GPU cannot sample timestamps between passes"
                            : "GPU TIMES unavailable: counter sets are not read on Intel and AMD GPUs");
      }
   }

   for (Technique &technique : state.techniques) {
      bool rendered = std::any_of(items.begin(), items.end(), [&technique](const RenderItem &item) {
         return item.technique_id == technique.id;
      });

      if (!rendered) {
         technique.cpu_ms = 0.0;
         technique.gpu_ms = 0.0;
      }
   }

   return true;
}

// Smoothed like the grade's GPU time, so the numbers can be read.
double smoothed_ms(double previous, double sample) {
   return previous > 0.0 ? previous * 0.8 + sample * 0.2 : sample;
}

void note_cpu_times(const std::vector<RenderItem> &items, const std::vector<double> &encode_ms) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (!state.technique_times_measuring) {
      return;
   }

   for (size_t index = 0; index < items.size() && index < encode_ms.size(); index++) {
      for (Technique &technique : state.techniques) {
         if (technique.id == items[index].technique_id) {
            technique.cpu_ms = smoothed_ms(technique.cpu_ms, encode_ms[index]);
         }
      }
   }
}

// A technique's time runs from the start of its first encoder to the end of
// its last one, so work the GPU overlaps with a neighbouring technique counts
// in both. Readings the GPU did not write are skipped.
void note_gpu_times(id<MTLCounterSampleBuffer> timestamps, const std::vector<uint64_t> &technique_ids) {
   NSUInteger sample_count = technique_ids.size() * 2;
   NSData *resolved = [timestamps resolveCounterRange:NSMakeRange(0, sample_count)];

   if (resolved == nil || resolved.length < sample_count * sizeof(MTLCounterResultTimestamp)) {
      return;
   }

   const auto *samples = static_cast<const MTLCounterResultTimestamp *>(resolved.bytes);
   MTLTimestamp cpu_now = 0;
   MTLTimestamp gpu_now = 0;
   [timestamps.device sampleTimestamps:&cpu_now gpuTimestamp:&gpu_now];

   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   // GPU timestamps are in the GPU's own ticks; CPU timestamps are in
   // nanoseconds. Their rates since timing started convert one to the other.
   bool calibrated = gpu_now > state.calibration_gpu && cpu_now > state.calibration_cpu;

   if (!state.technique_times_measuring || !calibrated) {
      return;
   }

   double nanoseconds_per_tick = static_cast<double>(cpu_now - state.calibration_cpu)
      / static_cast<double>(gpu_now - state.calibration_gpu);

   for (size_t index = 0; index < technique_ids.size(); index++) {
      MTLTimestamp start = samples[index * 2].timestamp;
      MTLTimestamp end = samples[index * 2 + 1].timestamp;
      bool written = start != MTLCounterErrorValue && end != MTLCounterErrorValue && start != 0 && end > start;

      if (!written) {
         continue;
      }

      double gpu_ms = static_cast<double>(end - start) * nanoseconds_per_tick / 1e6;

      for (Technique &technique : state.techniques) {
         if (technique.id == technique_ids[index]) {
            technique.gpu_ms = smoothed_ms(technique.gpu_ms, gpu_ms);
         }
      }
   }
}

// Uniform toggle keys, as ReShade handles them before technique keys: only for
// effects that render, and saved like an edit. In Performance Mode a uniform
// compiled in as a constant is not in the store, so, as in ReShade, its key does
// nothing until Performance Mode is off.
void handle_uniform_toggle_keys_locked(State &state) {
   if (!state.effects_enabled) {
      return;
   }

   std::vector<char> rendering = effects_with_enabled_technique(state);

   for (size_t index = 0; index < state.effects.size(); index++) {
      Effect &effect = state.effects[index];
      bool loaded = effect.latest != nullptr && effect.latest->success;

      if (!loaded || rendering[index] == 0) {
         continue;
      }

      std::vector<size_t> changed = effect.uniforms.press_toggle_keys(state.inputs);

      if (changed.empty()) {
         continue;
      }

      for (size_t variable : changed) {
         log_line("UNIFORM " + effect.uniforms.variables()[variable].info.name + "@" + effect.name
                  + " changed by its toggle key");
      }

      effect.edit_count++;
      state.last_changed_effect = index;
      schedule_preset_save_locked(state);
   }
}

void handle_toggle_keys_locked(State &state) {
   if (!state.inputs.has_input) {
      return;
   }

   handle_uniform_toggle_keys_locked(state);

   for (Technique &technique : state.techniques) {
      if (!ps_fx_toggle_key_pressed(state.inputs, technique.toggle_key)) {
         continue;
      }

      if (!technique.blocked.empty()) {
         log_line("TECHNIQUE " + unique_name(state, technique) + " stays off (" + technique.blocked + ")");
         continue;
      }

      technique.enabled = !technique.enabled;
      technique.time_left_ms = technique.enabled ? ps_fx_annotation_int(technique.annotations, "timeout") : 0;
      log_technique_change(state, technique, "toggle key");

      // Turning it on is asking to try again, as from the menu.
      if (technique.enabled) {
         state.quarantined.erase(state.effects[technique.effect].name);
      }

      request_builds_for_effect_locked(state, technique.effect);
      schedule_preset_save_locked(state);
   }
}

void fill_frame_inputs_locked(State &state, PSFXFrameInputs &inputs) {
   Clock::time_point now = Clock::now();

   inputs = state.inputs;
   ps_fx_scale_mouse_to_frame(inputs, state.active.width, state.active.height);
   inputs.frame_time_ms = std::chrono::duration<double, std::milli>(now - state.last_frame).count();
   inputs.frame_count = state.frame_count;
   inputs.timer_ms = static_cast<uint64_t>(std::chrono::duration<double, std::milli>(now - state.start).count());
   inputs.overlay_open = state.overlay_open;

   std::time_t time = std::time(nullptr);
   std::tm local = {};
   localtime_r(&time, &local);
   inputs.date[0] = local.tm_year + 1900;
   inputs.date[1] = local.tm_mon + 1;
   inputs.date[2] = local.tm_mday;
   inputs.date[3] = local.tm_hour * 3600 + local.tm_min * 60 + local.tm_sec;

   if (state.frame_clock_set) {
      state.random_state = ps_fx_apply_frame_clock(state.frame_clock, inputs);
   }

   state.last_frame = now;
   state.frame_count++;
}

PSFXEffectStatus effect_status_locked(const State &state, size_t index, bool has_enabled_technique) {
   const Effect &effect = state.effects[index];

   if (!effect.compiling.empty()) {
      return PSFXEffectStatus::compiling;
   }

   if (effect.failed) {
      return PSFXEffectStatus::failed;
   }

   if (effect.latest == nullptr) {
      return PSFXEffectStatus::discovered;
   }

   if (!has_enabled_technique) {
      return PSFXEffectStatus::compiled;
   }

   for (const auto &permutation : state.permutations) {
      if (!(permutation->key == state.active) || index >= permutation->built.size()) {
         continue;
      }

      if (!permutation->errors[index].empty()) {
         return PSFXEffectStatus::failed;
      }

      bool ready = permutation->built[index] != nullptr && permutation->built_generation[index] == effect.generation;

      return ready ? PSFXEffectStatus::ready : PSFXEffectStatus::building;
   }

   return state.active_seen ? PSFXEffectStatus::building : PSFXEffectStatus::compiled;
}

std::string effect_errors_locked(const State &state, size_t index) {
   std::string errors = state.effects[index].errors;

   for (const auto &permutation : state.permutations) {
      if (permutation->key == state.active && index < permutation->errors.size()) {
         errors += permutation->errors[index];
      }
   }

   return errors;
}

void apply_reload_locked(State &state, ReloadPlan plan) {
   state.fatal = false;
   state.gpu_failures = 0;
   state.bypass_reason.clear();
   state.fault_notice.clear();
   state.config_path = plan.config_path;
   state.config = std::move(plan.config);
   state.settings = plan.settings;
   state.skip_disabled = plan.skip_disabled;
   state.performance_mode = plan.performance_mode;
   state.remembered = plan.remembered;
   state.remembered_valid = plan.remembered_valid;
   g_after_ui = plan.after_ui;
   state.include_paths = std::move(plan.include_paths);
   state.texture_paths = std::move(plan.texture_paths);
   adopt_preset_locked(state, std::move(plan.preset), plan.settings.preset_path);
   discover_effects_locked(state, plan.effect_files);
}

std::mutex &reload_mutex() {
   static std::mutex *mutex = new std::mutex();

   return *mutex;
}

void reload(State &state) {
   std::lock_guard<std::mutex> serial(reload_mutex());
   fs::path support;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (!state.started || state.disabled_by_environment) {
         return;
      }

      support = state.support;
   }

   ReloadPlan plan = gather_reload(support);
   std::lock_guard<std::mutex> lock(state.mutex);
   apply_reload_locked(state, std::move(plan));
}

}  // namespace

namespace {

fs::path support_directory_for_guard() {
   return ps_fx_support_directory() / kGuardFileName;
}

// Compiles for the last game frame's size, and builds the enabled effects, as
// soon as the runtime starts, so a game that opens at that size finds its
// effects ready. Another size compiles again once the game renders it.
void precompile_remembered_frame(State &state) {
   id<MTLDevice> device = MTLCreateSystemDefaultDevice();
   std::lock_guard<std::mutex> lock(state.mutex);
   bool can_precompile = device != nil && state.remembered_valid && !state.active_seen
      && !state.disabled_by_environment;

   if (!can_precompile) {
      return;
   }

   if (state.msl_version == 0) {
      state.msl_version = ps_fx_msl_version_for(device);
      log_line(std::string("MATH functions=") + (ps_fx_precise_functions_for(device) ? "precise" : "fast") + " on "
               + device.name.UTF8String);
   }

   if (!frame_size_has_headroom(device, state.remembered)) {
      return;
   }

   state.active = state.remembered;
   state.active_seen = true;
   create_permutation_locked(state, state.active, device);
   queue_initial_compiles_locked(state);

   char line[160];
   snprintf(line, sizeof(line), "PRECOMPILE %ux%u %s", state.active.width, state.active.height,
            ps_fx_format_name(state.active.format));
   log_line(line);
}

fs::path home_directory() {
   const char *home = getenv("HOME");

   return home != nullptr ? fs::path(home) : fs::temp_directory_path();
}

}  // namespace

fs::path ps_fx_support_directory() {
   if (g_host_support != nullptr) {
      return fs::u8path(*g_host_support);
   }

   fs::path support = home_directory() / "Library" / "Application Support" / "PrismShade";

   char game_folder[160];
   ps_game_profile_settings_folder(ps_game_profile_active(), getprogname(), game_folder, sizeof(game_folder));

   if (game_folder[0] != '\0') {
      support /= game_folder;
   }

   return support / "reshade";
}

void ps_fx_exit_cleanly_from_signal(void) {
   // unlink and _exit are safe inside a signal handler; nothing else here is.
   if (g_guard_path_chars[0] != '\0') {
      unlink(g_guard_path_chars);
   }

   _exit(0);
}

void ps_fx_set_host_paths(const fs::path &support, const fs::path &log) {
   g_host_support = new std::string(support.u8string());
   g_host_log = new std::string(log.u8string());
}

fs::path ps_fx_shaders_directory() {
   return home_directory() / "Library" / "Application Support" / "PrismShade" / "Shaders";
}

namespace {

// Runs on the diagnostics queue every few seconds. It never waits for the runtime lock: when
// the render thread holds it the line says so, and the next heartbeat tries again.
void fx_heartbeat(char *out, size_t capacity) {
   State &state = runtime();
   std::unique_lock<std::mutex> lock(state.mutex, std::try_to_lock);

   if (!lock.owns_lock()) {
      snprintf(out, capacity, "fx=busy");

      return;
   }

   size_t compiling = 0;
   size_t failed = 0;
   size_t enabled_techniques = 0;
   std::vector<char> enabled = effects_with_enabled_technique(state);

   for (const Technique &technique : state.techniques) {
      enabled_techniques += technique.enabled ? 1 : 0;
   }

   for (size_t index = 0; index < state.effects.size(); index++) {
      PSFXEffectStatus status = effect_status_locked(state, index, enabled[index] != 0);

      compiling += status == PSFXEffectStatus::compiling || status == PSFXEffectStatus::building ? 1 : 0;
      failed += status == PSFXEffectStatus::failed ? 1 : 0;
   }

   snprintf(out, capacity, "fx_effects=%zu fx_compiling=%zu fx_failed=%zu fx_enabled=%zu fx_frames=%llu fx_on=%d fx_fault=%d",
            state.effects.size(), compiling, failed, enabled_techniques,
            static_cast<unsigned long long>(state.frames_rendered), state.effects_enabled ? 1 : 0,
            state.fatal || !state.fault_notice.empty() ? 1 : 0);
}

}  // namespace

static_assert(kPSFXGpuErrorAccessRevoked == MTLCommandBufferErrorAccessRevoked,
              "the safety rule's error code must be Metal's");

void ps_fx_runtime_start() {
   State &state = runtime();

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.started) {
         return;
      }

      state.started = true;

      // The log is appended to by every process that runs effects, so each
      // session opens with a line saying whose it is.
      char started_at[32] = "";
      time_t now = time(nullptr);
      struct tm local = {};
      localtime_r(&now, &local);
      strftime(started_at, sizeof(started_at), "%Y-%m-%dT%H:%M:%S%z", &local);

      char line[256];
      snprintf(line, sizeof(line), "START pid=%d process=%s time=%s", getpid(),
               [NSProcessInfo processInfo].processName.UTF8String, started_at);
      log_line(line);
      ps_diag_add_heartbeat_source(fx_heartbeat);

      const char *flag = getenv("PS_FX");

      if (flag != nullptr && flag[0] == '0') {
         state.disabled_by_environment = true;
         log_line("START disabled by PS_FX=0");

         return;
      }

      state.support = ps_fx_support_directory();
      state.start = Clock::now();
   }

   // A guard file left behind means the last session ended while these
   // effects were starting or had just changed: the game or the machine went
   // down before they rendered cleanly. They start turned off this time.
   fs::path guard_path = support_directory_for_guard();
   std::set<std::string> quarantined;

   if (FILE *file = fopen(guard_path.c_str(), "r")) {
      char line[1024];

      while (fgets(line, sizeof(line), file) != nullptr) {
         std::string name = trim(line);

         if (!name.empty()) {
            quarantined.insert(name);
         }
      }

      fclose(file);
      unlink(guard_path.c_str());
   }

   g_guard_path = new std::string(guard_path.string());
   snprintf(g_guard_path_chars, sizeof(g_guard_path_chars), "%s", g_guard_path->c_str());

   {
      std::lock_guard<std::mutex> lock(state.mutex);
      state.quarantined = quarantined;
   }

   start_workers();
   reload(state);

   if (!quarantined.empty()) {
      std::string names;

      for (const std::string &name : quarantined) {
         names += (names.empty() ? "" : ", ") + name;
      }

      std::lock_guard<std::mutex> lock(state.mutex);
      state.fault_notice = "Turned off " + names
         + ": the last session ended before they rendered cleanly. Turn them back on to try again.";
      log_line("QUARANTINE " + names);
      schedule_preset_save_locked(state);
   }

   precompile_remembered_frame(state);
}

void ps_fx_list_without_frames(uint32_t width, uint32_t height) {
   ps_fx_runtime_start();

   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   bool can_list = state.started && !state.disabled_by_environment && !state.active_seen;

   if (!can_list || width == 0 || height == 0) {
      return;
   }

   state.active.width = width;
   state.active.height = height;
   state.active_seen = true;
   queue_initial_compiles_locked(state);
   log_line("LIST without frames");
}

void ps_fx_runtime_request_start() {
   g_start_requested = true;
}

void ps_fx_start_if_requested() {
   if (g_start_requested.load() && !g_start_dispatched.exchange(true)) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         ps_fx_runtime_start();
      });
   }
}

bool ps_fx_loading_progress(size_t *remaining, size_t *total) {
   // The present path asks every frame, so it never waits for the lock: while
   // a worker holds it, the last counts stand.
   static std::atomic<size_t> last_remaining(0);
   static std::atomic<size_t> last_total(0);

   State &state = runtime();
   std::unique_lock<std::mutex> lock(state.mutex, std::try_to_lock);

   if (lock.owns_lock()) {
      size_t counted_remaining = 0;
      size_t counted_total = 0;
      bool running = state.started && !state.disabled_by_environment;

      for (size_t index = 0; running && index < state.effects.size(); index++) {
         const Effect &effect = state.effects[index];
         bool building = std::any_of(state.permutations.begin(), state.permutations.end(), [index](const auto &permutation) {
            return index < permutation->queued.size() && permutation->queued[index] != 0;
         });
         bool loading = !effect.compiling.empty() || building;

         counted_remaining += loading ? 1 : 0;
         counted_total += loading || effect.latest != nullptr ? 1 : 0;
      }

      last_remaining = counted_remaining;
      last_total = counted_total;
   }

   *remaining = last_remaining.load();
   *total = last_total.load();

   return *remaining > 0;
}

void ps_fx_reload() {
   reload(runtime());
}

PSFXSettings ps_fx_settings() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.settings;
}

void ps_fx_apply_settings(const PSFXSettings &settings) {
   State &state = runtime();
   PSFXIni config;
   fs::path config_path;
   uint64_t revision = 0;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      state.config.set_strings(kGeneral, "EffectSearchPaths", settings.effect_search_paths);
      state.config.set_strings(kGeneral, "TextureSearchPaths", settings.texture_search_paths);
      state.config.set_definitions(kGeneral, "PreprocessorDefinitions", settings.global_definitions);
      state.config.set_string(kGeneral, "PresetPath", settings.preset_path.u8string());

      uint32_t skip_disabled = settings.skip_loading_disabled_effects ? 1u : 0u;
      state.config.set_uints(kGeneral, "SkipLoadingDisabledEffects", &skip_disabled, 1);
      config = state.config;
      config_path = state.config_path;
      revision = ++state.save_revision;
   }

   save_snapshot(config, config_path, revision);
   reload(state);
}

bool ps_fx_import_reshade_ini(const fs::path &path, std::string &report) {
   PSFXIni imported;

   if (!imported.load_file(path)) {
      report = "Could not read " + path.u8string();

      return false;
   }

   State &state = runtime();
   PSFXIni config;
   fs::path config_path;
   uint64_t revision = 0;
   Definitions definitions;
   std::vector<std::string> sorting;
   std::vector<std::pair<std::string, std::vector<std::string>>> search_paths;
   const fs::path base = path.parent_path();

   report.clear();

   // Search paths are checked against the disk before taking the lock.
   for (const char *key : {"EffectSearchPaths", "TextureSearchPaths"}) {
      std::vector<std::string> values;
      std::vector<std::string> kept;
      std::error_code error;

      imported.get_strings(kGeneral, key, values);

      for (const std::string &value : values) {
         bool recursive = false;
         fs::path resolved = resolve_path(value, base, recursive);

         if (fs::is_directory(resolved, error)) {
            kept.push_back(resolved.u8string() + (recursive ? "/**" : ""));
         } else {
            report += std::string(key) + ": '" + value + "' does not exist on this Mac and was skipped.\n";
         }
      }

      if (!kept.empty()) {
         search_paths.emplace_back(key, kept);
      }
   }

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (imported.get_definitions(kGeneral, "PreprocessorDefinitions", definitions)) {
         state.config.set_definitions(kGeneral, "PreprocessorDefinitions", definitions);
         report += "Imported " + std::to_string(definitions.size()) + " preprocessor definitions.\n";
      }

      if (imported.get_strings(kGeneral, "TechniqueSorting", sorting)) {
         state.config.set_strings(kGeneral, "TechniqueSorting", sorting);
      }

      for (const auto &entry : search_paths) {
         state.config.set_strings(kGeneral, entry.first, entry.second);
      }

      config = state.config;
      config_path = state.config_path;
      revision = ++state.save_revision;
   }

   save_snapshot(config, config_path, revision);
   reload(state);

   return true;
}

bool ps_fx_effects_enabled() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.effects_enabled;
}

void ps_fx_set_load_limit_ms(double limit_ms) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   state.load_watch = PSFXLoadWatch(limit_ms);
   state.load_signature = 0;
}

void ps_fx_set_effects_enabled(bool enabled) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   state.effects_enabled = enabled;
}

bool ps_fx_after_ui() {
   return g_after_ui.load(std::memory_order_relaxed);
}

void ps_fx_set_after_ui(bool after_ui) {
   if (g_after_ui.exchange(after_ui) == after_ui) {
      return;
   }

   log_line(std::string("STAGE effects run ") + (after_ui ? "after" : "before") + " Roblox's UI");

   // The switch applies at once; ReShade.ini is written off the caller's
   // thread, which may be the render thread.
   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      State &state = runtime();
      PSFXIni config;
      fs::path config_path;
      uint64_t revision = 0;

      {
         std::lock_guard<std::mutex> lock(state.mutex);

         state.config.set_string(kPrismShade, "ApplyEffectsAfterUI", g_after_ui.load() ? "1" : "0");
         config = state.config;
         config_path = state.config_path;
         revision = ++state.save_revision;
      }

      if (!config_path.empty()) {
         save_snapshot(config, config_path, revision);
      }
   });
}

namespace {

// Reads a [PRISMSHADE] switch with plain line scanning: this runs in the library's load-time
// constructor, before the INI reader's statics are certain to exist. `environment` set to 1 or 0
// overrides it for the launch.
bool read_saved_switch(const char *key, const char *environment, std::atomic<bool> &value) {
   if (const char *forced = getenv(environment)) {
      bool on = forced[0] == '1';

      value = on;

      return on;
   }

   std::ifstream file(ps_fx_support_directory() / "ReShade.ini");
   std::string line;
   bool in_section = false;
   bool on = false;

   while (std::getline(file, line)) {
      std::string text = trim(line);

      if (!text.empty() && text.front() == '[') {
         in_section = text == std::string("[") + kPrismShade + "]";

         continue;
      }

      size_t equals = text.find('=');
      bool names_the_switch = in_section && equals != std::string::npos && trim(text.substr(0, equals)) == key;

      if (names_the_switch) {
         on = trim(text.substr(equals + 1)) == "1";
      }
   }

   value = on;

   return on;
}

void save_switch(const char *key, const std::atomic<bool> &value) {
   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      State &state = runtime();
      PSFXIni config;
      fs::path config_path;
      uint64_t revision = 0;

      {
         std::lock_guard<std::mutex> lock(state.mutex);

         state.config.set_string(kPrismShade, key, value.load() ? "1" : "0");
         config = state.config;
         config_path = state.config_path;
         revision = ++state.save_revision;
      }

      if (!config_path.empty()) {
         save_snapshot(config, config_path, revision);
      }
   });
}

}  // namespace

bool ps_fx_frame_generation_saved() {
   return read_saved_switch("FrameGeneration", "PS_FRAME_GENERATION", g_frame_generation);
}

bool ps_fx_frame_generation() {
   return g_frame_generation.load(std::memory_order_relaxed);
}

void ps_fx_set_frame_generation(bool enabled) {
   if (g_frame_generation.exchange(enabled) == enabled) {
      return;
   }

   log_line(std::string("FRAMEGEN switch ") + (enabled ? "on" : "off"));
   save_switch("FrameGeneration", g_frame_generation);
}

bool ps_fx_steady_effects_saved() {
   return read_saved_switch("SteadyEffects", "PS_STEADY_EFFECTS", g_steady_effects);
}

bool ps_fx_steady_effects() {
   return g_steady_effects.load(std::memory_order_relaxed);
}

void ps_fx_set_steady_effects(bool enabled) {
   if (g_steady_effects.exchange(enabled) == enabled) {
      return;
   }

   log_line(std::string("STEADY switch ") + (enabled ? "on" : "off"));
   save_switch("SteadyEffects", g_steady_effects);
}

std::string ps_fx_steady_status() {
   if (!ps_fx_steady_effects()) {
      return std::string();
   }

   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.steady_status;
}

bool ps_fx_real_depth() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.real_depth;
}

void ps_fx_set_real_depth(bool enabled) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (state.real_depth == enabled) {
      return;
   }

   // Off is the default, so a preset that never turned it on stays as it was.
   state.real_depth = enabled;

   if (enabled) {
      state.preset.set_string("", kRealDepthKey, "1");
   } else {
      state.preset.remove_key("", kRealDepthKey);
   }

   schedule_preset_save_locked(state);
   log_line(std::string("DEPTH effects read ") + (enabled ? "distance (this preset)" : "depth as on Windows"));
}

bool ps_fx_measured_fov() {
   return g_measured_fov_enabled.load(std::memory_order_relaxed);
}

void ps_fx_set_measured_fov(bool enabled) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (state.measured_fov == enabled) {
      return;
   }

   // On is the default (ADR 0068), so following again leaves a preset as it was written.
   state.measured_fov = enabled;
   g_measured_fov_enabled.store(enabled, std::memory_order_relaxed);

   if (enabled) {
      state.preset.remove_key("", kMeasuredFovKey);
   } else {
      state.preset.set_string("", kMeasuredFovKey, "0");
   }

   schedule_preset_save_locked(state);
   log_line(std::string("FOV effects' field of view ") + (enabled ? "follows the measured camera (this preset)" : "stays as the preset sets it"));
}

void ps_fx_set_measured_camera(float vertical_fov_degrees, float near_plane, float aspect) {
   bool usable = std::isfinite(vertical_fov_degrees) && vertical_fov_degrees > 0.0f;
   bool near_usable = usable && std::isfinite(near_plane) && near_plane > 0.0f;
   bool aspect_usable = usable && std::isfinite(aspect) && aspect > 0.0f;

   g_measured_field_of_view.store(usable ? vertical_fov_degrees : 0.0f, std::memory_order_relaxed);
   g_measured_near_plane.store(near_usable ? near_plane : 0.0f, std::memory_order_relaxed);
   g_measured_aspect.store(aspect_usable ? aspect : 0.0f, std::memory_order_relaxed);
}

PSFXMeasuredCamera ps_fx_measured_camera() {
   PSFXMeasuredCamera camera;

   camera.vertical_fov_degrees = g_measured_field_of_view.load(std::memory_order_relaxed);
   camera.near_plane = g_measured_near_plane.load(std::memory_order_relaxed);
   camera.aspect = g_measured_aspect.load(std::memory_order_relaxed);

   return camera;
}

static int64_t steady_milliseconds() {
   using namespace std::chrono;

   return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

void ps_fx_request_camera_readout() {
   g_camera_readout_requested_ms.store(steady_milliseconds(), std::memory_order_relaxed);
}

bool ps_fx_camera_readout_requested() {
   int64_t requested = g_camera_readout_requested_ms.load(std::memory_order_relaxed);

   return steady_milliseconds() - requested < kCameraReadoutLapseMilliseconds;
}

float ps_fx_applied_field_of_view() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   // Performance Mode compiles preset values into the shaders, so nothing the uniform buffer holds reaches them.
   bool applies = state.measured_fov && !state.performance_mode;

   return applies ? g_measured_field_of_view.load(std::memory_order_relaxed) : 0.0f;
}

bool ps_fx_performance_mode() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.performance_mode;
}

void ps_fx_set_performance_mode(bool enabled) {
   State &state = runtime();

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (state.performance_mode == enabled) {
         return;
      }

      // Values edited since the last save become the constants, so they reach
      // the preset before anything recompiles, as a recompile that changes an
      // effect's uniform layout writes them.
      for (const Effect &effect : state.effects) {
         if (effect.latest != nullptr && effect.latest->success) {
            effect.uniforms.save_preset(state.preset, effect.name);
         }
      }

      state.performance_mode = enabled;
      state.config.set_string(kGeneral, "PerformanceMode", enabled ? "1" : "0");

      // ReShade reloads every effect after the switch.
      for (size_t index = 0; index < state.effects.size(); index++) {
         if (effect_loaded_or_loading(state.effects[index])) {
            invalidate_effect_locked(state, index);
         }
      }
   }

   log_line(std::string("PERFORMANCE MODE ") + (enabled ? "on" : "off"));

   // ReShade.ini is written off the caller's thread, which may be the render
   // thread.
   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      State &current = runtime();
      PSFXIni config;
      fs::path config_path;
      uint64_t revision = 0;

      {
         std::lock_guard<std::mutex> lock(current.mutex);

         config = current.config;
         config_path = current.config_path;
         revision = ++current.save_revision;
      }

      if (!config_path.empty()) {
         save_snapshot(config, config_path, revision);
      }
   });
}

PSFXRuntimeSummary ps_fx_summary() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   PSFXRuntimeSummary summary;

   summary.started = state.started && !state.disabled_by_environment;
   summary.effects_enabled = state.effects_enabled && !state.fatal;
   summary.effect_count = state.effects.size();
   summary.technique_count = state.techniques.size();
   summary.frame_width = state.active_seen ? state.active.width : 0;
   summary.frame_height = state.active_seen ? state.active.height : 0;
   summary.frame_format = state.active_seen ? ps_fx_format_name(state.active.format) : "";
   summary.bypass_reason = state.disabled_by_environment ? "disabled by PS_FX=0" : state.bypass_reason;
   summary.fault_notice = state.fault_notice;
   summary.save_notice = state.save_notice;
   summary.blocked_notice = blocked_notice_locked(state);
   summary.frames_rendered = state.frames_rendered;
   summary.frames_skipped_repeat = state.frames_skipped_repeat;
   summary.techniques_last_frame = state.techniques_last_frame;
   summary.techniques_awaiting_guard = state.techniques_awaiting_guard;
   summary.preset_path = state.preset_path;
   summary.config_path = state.config_path;

   for (const Technique &technique : state.techniques) {
      summary.enabled_count += technique.enabled ? 1 : 0;
   }

   std::vector<char> enabled = effects_with_enabled_technique(state);

   for (size_t index = 0; index < state.effects.size(); index++) {
      PSFXEffectStatus status = effect_status_locked(state, index, enabled[index] != 0);

      summary.compiling_count += status == PSFXEffectStatus::compiling || status == PSFXEffectStatus::building ? 1 : 0;
      summary.failed_count += status == PSFXEffectStatus::failed ? 1 : 0;
   }

   for (const std::string &listed : state.technique_list) {
      size_t at = listed.find('@');
      std::string name = listed.substr(0, at);
      bool known = std::any_of(state.techniques.begin(), state.techniques.end(),
                               [&name](const Technique &technique) { return technique.name == name; });

      if (known || summary.compiling_count != 0) {
         continue;
      }

      // An effect that failed to compile has no techniques, so the preset's wish for
      // it is unknown; that is a failure to load, not a file that is not installed.
      std::string file = at == std::string::npos ? "" : listed.substr(at + 1);
      bool failed_to_load = !file.empty()
         && std::any_of(state.effects.begin(), state.effects.end(),
                        [&file](const Effect &effect) { return effect.name == file && effect.failed; });

      summary.preset_incomplete = true;
      summary.preset_missing_effects = summary.preset_missing_effects || !failed_to_load;

      std::vector<std::string> &files = failed_to_load ? summary.preset_failed_files : summary.preset_missing_files;
      const std::string &shown = file.empty() ? name : file;

      if (std::find(files.begin(), files.end(), shown) == files.end()) {
         files.push_back(shown);
      }
   }

   return summary;
}

std::vector<PSFXEffectView> ps_fx_effects() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   std::vector<PSFXEffectView> views;
   std::vector<char> enabled = effects_with_enabled_technique(state);

   views.reserve(state.effects.size());

   for (size_t index = 0; index < state.effects.size(); index++) {
      const Effect &effect = state.effects[index];
      PSFXEffectView view;

      view.index = index;
      view.name = effect.name;
      view.path = effect.path;
      view.status = effect_status_locked(state, index, enabled[index] != 0);
      view.errors = effect_errors_locked(state, index);
      view.status_seconds = seconds_since(effect.status_since);
      view.compile_ms = effect.compile_ms;
      view.has_enabled_technique = enabled[index] != 0;
      view.listed_in_preset = effect_listed_by_file_in_preset(state, effect.name);
      view.uniform_count = effect.uniforms.variables().size();

      if (effect.latest != nullptr) {
         view.used_definitions = effect.latest->used_definitions;
      }

      auto definitions = state.effect_definitions.find(effect.name);

      if (definitions != state.effect_definitions.end()) {
         view.preset_definitions = definitions->second;
      }

      for (const auto &permutation : state.permutations) {
         if (permutation->key == state.active && index < permutation->built.size() && permutation->built[index] != nullptr) {
            view.build_ms = permutation->built[index]->build_ms;
         }
      }

      views.push_back(std::move(view));
   }

   return views;
}

std::vector<PSFXTechniqueView> ps_fx_techniques() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   std::vector<PSFXTechniqueView> views;
   std::vector<char> enabled = effects_with_enabled_technique(state);
   std::vector<PSFXEffectStatus> statuses(state.effects.size());

   for (size_t index = 0; index < state.effects.size(); index++) {
      statuses[index] = effect_status_locked(state, index, enabled[index] != 0);
   }

   views.reserve(state.order.size());

   for (size_t index : state.order) {
      const Technique &technique = state.techniques[index];
      PSFXTechniqueView view;

      view.index = technique.id;
      view.effect = technique.effect;
      view.name = technique.name;
      view.effect_name = state.effects[technique.effect].name;
      view.label = technique_label(technique);
      view.tooltip = std::string(ps_fx_annotation_string(technique.annotations, "ui_tooltip"));
      view.enabled = technique.enabled;
      view.blocked = technique.blocked;
      view.hidden = ps_fx_annotation_int(technique.annotations, "hidden") != 0;
      view.forced = ps_fx_annotation_int(technique.annotations, "enabled") != 0;
      view.status = statuses[technique.effect];
      std::memcpy(view.toggle_key, technique.toggle_key, sizeof(view.toggle_key));
      view.cpu_ms = state.technique_times_measuring ? technique.cpu_ms : 0.0;
      view.gpu_ms = state.technique_times_measuring ? technique.gpu_ms : 0.0;
      views.push_back(std::move(view));
   }

   return views;
}

namespace {

const char *texture_format_name(reshadefx::texture_format format) {
   switch (format) {
      case reshadefx::texture_format::r8: return "R8";
      case reshadefx::texture_format::r16f: return "R16F";
      case reshadefx::texture_format::r16: return "R16";
      case reshadefx::texture_format::r32f: return "R32F";
      case reshadefx::texture_format::r32u: return "R32U";
      case reshadefx::texture_format::r32i: return "R32I";
      case reshadefx::texture_format::rg8: return "RG8";
      case reshadefx::texture_format::rg16f: return "RG16F";
      case reshadefx::texture_format::rg16: return "RG16";
      case reshadefx::texture_format::rg32f: return "RG32F";
      case reshadefx::texture_format::rgba8: return "RGBA8";
      case reshadefx::texture_format::rgba16f: return "RGBA16F";
      case reshadefx::texture_format::rgba16: return "RGBA16";
      case reshadefx::texture_format::rgba32f: return "RGBA32F";
      case reshadefx::texture_format::rgba32u: return "RGBA32U";
      case reshadefx::texture_format::rgba32i: return "RGBA32I";
      case reshadefx::texture_format::rgb10a2: return "RGB10A2";
      case reshadefx::texture_format::rg11b10f: return "RG11B10F";
      case reshadefx::texture_format::unknown:
      default: return "unknown";
   }
}

std::string texture_size_text(const reshadefx::texture &info) {
   switch (info.type) {
      case reshadefx::texture_type::texture_1d:
         return std::to_string(info.width);
      case reshadefx::texture_type::texture_3d:
         return std::to_string(info.width) + "x" + std::to_string(info.height) + "x" + std::to_string(info.depth);
      case reshadefx::texture_type::texture_2d:
      default:
         return std::to_string(info.width) + "x" + std::to_string(info.height);
   }
}

}  // namespace

std::vector<PSFXTextureView> ps_fx_textures() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   std::vector<PSFXTextureView> views;

   if (!state.active_seen) {
      return views;
   }

   auto active = std::find_if(state.permutations.begin(), state.permutations.end(),
                              [&state](const std::shared_ptr<Permutation> &permutation) {
                                 return permutation->key == state.active;
                              });

   if (active == state.permutations.end()) {
      return views;
   }

   std::vector<char> enabled = effects_with_enabled_technique(state);
   PSFXTextureRegistry &registry = (*active)->registry;
   std::lock_guard<std::mutex> registry_lock(registry.lock);

   for (const auto &entry : registry.textures) {
      const PSFXTexture &texture = *entry.second;
      bool is_rendering = std::any_of(texture.users.begin(), texture.users.end(), [&enabled](size_t user) {
         return user < enabled.size() && enabled[user] != 0;
      });

      if (!is_rendering) {
         continue;
      }

      PSFXTextureView view;
      view.name = entry.first;
      view.size = texture_size_text(texture.info);
      view.mipmaps = texture.info.levels > 0 ? texture.info.levels - 1 : 0;
      view.format = texture_format_name(texture.info.format);
      view.bytes = texture.bytes;
      view.effect_count = texture.users.size();
      views.push_back(std::move(view));
   }

   std::sort(views.begin(), views.end(),
             [](const PSFXTextureView &left, const PSFXTextureView &right) { return left.name < right.name; });

   return views;
}

void ps_fx_request_effect(size_t effect) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (effect >= state.effects.size() || !state.active_seen) {
      return;
   }

   if (state.effects[effect].compiled.count(state.active) == 0) {
      queue_compile_locked(state, effect, state.active, true);
   }
}

void ps_fx_set_technique_enabled(size_t technique_id, bool enabled) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   for (Technique &technique : state.techniques) {
      if (technique.id != technique_id || technique.enabled == enabled) {
         continue;
      }

      if (enabled && !technique.blocked.empty()) {
         log_line("TECHNIQUE " + unique_name(state, technique) + " stays off (" + technique.blocked + ")");
         continue;
      }

      technique.enabled = enabled;
      technique.time_left_ms = enabled ? ps_fx_annotation_int(technique.annotations, "timeout") : 0;
      log_technique_change(state, technique, "menu");

      if (enabled) {
         state.last_changed_effect = technique.effect;
         state.quarantined.erase(state.effects[technique.effect].name);
         // A build that failed before is retried when the devs ask again.
         for (const auto &permutation : state.permutations) {
            if (technique.effect < permutation->errors.size()) {
               permutation->errors[technique.effect].clear();
            }
         }

         request_builds_for_effect_locked(state, technique.effect);
      }

      schedule_preset_save_locked(state);
   }
}

void ps_fx_move_technique(size_t technique_id, size_t new_position) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   std::vector<std::string> names;
   std::string moved;

   for (size_t index : state.order) {
      const Technique &technique = state.techniques[index];

      if (technique.id == technique_id) {
         moved = unique_name(state, technique);
      } else {
         names.push_back(unique_name(state, technique));
      }
   }

   if (moved.empty()) {
      return;
   }

   names.insert(names.begin() + static_cast<std::ptrdiff_t>(std::min(new_position, names.size())), moved);
   state.sorting = names;
   sort_techniques_locked(state);
   schedule_preset_save_locked(state);
}

void ps_fx_set_technique_toggle_key(size_t technique_id, const uint32_t key[4]) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   for (Technique &technique : state.techniques) {
      if (technique.id != technique_id) {
         continue;
      }

      if (std::memcmp(technique.toggle_key, key, sizeof(technique.toggle_key)) != 0) {
         std::memcpy(technique.toggle_key, key, sizeof(technique.toggle_key));
         schedule_preset_save_locked(state);
      }

      return;
   }
}

void ps_fx_set_technique_order(const std::vector<size_t> &technique_ids) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);
   std::vector<std::string> names;
   std::set<size_t> placed;
   std::unordered_map<size_t, size_t> index_of_id;

   for (size_t index = 0; index < state.techniques.size(); index++) {
      index_of_id[state.techniques[index].id] = index;
   }

   for (size_t technique_id : technique_ids) {
      auto found = index_of_id.find(technique_id);

      if (found != index_of_id.end() && placed.insert(technique_id).second) {
         names.push_back(unique_name(state, state.techniques[found->second]));
      }
   }

   // Techniques the caller did not name keep their relative order after the
   // named ones.
   for (size_t index : state.order) {
      const Technique &technique = state.techniques[index];

      if (placed.count(technique.id) == 0) {
         names.push_back(unique_name(state, technique));
      }
   }

   state.sorting = names;
   sort_techniques_locked(state);
   schedule_preset_save_locked(state);
}

bool ps_fx_edit_uniforms(size_t effect, const std::function<bool(PSFXUniformStore &)> &edit) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (effect >= state.effects.size()) {
      return false;
   }

   bool changed = edit(state.effects[effect].uniforms);

   if (changed) {
      state.effects[effect].edit_count++;
      state.last_changed_effect = effect;
      schedule_preset_save_locked(state);
   }

   return changed;
}

void ps_fx_reset_effect(size_t effect) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (effect < state.effects.size()) {
      state.effects[effect].uniforms.reset_all();
      state.effects[effect].edit_count++;
      state.last_changed_effect = effect;
      schedule_preset_save_locked(state);
   }
}

void ps_fx_set_effect_definitions(size_t effect, const Definitions &definitions) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (effect >= state.effects.size()) {
      return;
   }

   state.effect_definitions[state.effects[effect].name] = definitions;
   state.last_changed_effect = effect;
   invalidate_effect_locked(state, effect);
   schedule_preset_save_locked(state);
}

Definitions ps_fx_preset_definitions() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.preset_definitions;
}

void ps_fx_set_preset_definitions(const Definitions &definitions) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   state.preset_definitions = definitions;

   for (size_t index = 0; index < state.effects.size(); index++) {
      invalidate_effect_locked(state, index);
   }

   schedule_preset_save_locked(state);
}

fs::path ps_fx_preset_path() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.preset_path;
}

std::vector<fs::path> ps_fx_preset_files() {
   fs::path directory = ps_fx_preset_path().parent_path();
   std::vector<fs::path> files;
   std::error_code error;

   for (fs::directory_iterator it(directory, fs::directory_options::skip_permission_denied, error), end;
        it != end; it.increment(error)) {
      bool is_ini = it->path().extension() == ".ini" || it->path().extension() == ".txt";

      if (it->is_regular_file(error) && is_ini && it->path().filename() != "ReShade.ini") {
         files.push_back(it->path());
      }
   }

   std::sort(files.begin(), files.end());

   return files;
}

bool ps_fx_load_preset(const fs::path &path) {
   State &state = runtime();
   std::error_code error;

   if (fs::exists(path, error) && !fs::is_regular_file(path, error)) {
      return false;
   }

   // As in ReShade, edits the debounced save has not written yet go to the
   // current preset before the new one is read, which may be the same file.
   {
      PSFXIni previous_preset;
      fs::path previous_path;
      uint64_t previous_revision = 0;

      {
         std::lock_guard<std::mutex> lock(state.mutex);

         if (state.preset_dirty) {
            compose_preset_locked(state);
            state.preset_dirty = false;
            previous_preset = state.preset;
            previous_path = state.preset_path;
            previous_revision = ++state.save_revision;
         }
      }

      if (!previous_path.empty()) {
         save_snapshot(previous_preset, previous_path, previous_revision);
      }
   }

   // A missing file is an empty preset, as in ReShade; it is created on save.
   PSFXIni preset;
   preset.load_file(path);

   PSFXIni config;
   fs::path config_path;
   uint64_t revision = 0;

   {
      std::lock_guard<std::mutex> lock(state.mutex);
      Definitions previous_global = state.preset_definitions;
      std::map<std::string, Definitions> previous_effect = state.effect_definitions;
      PSFXIni previous_values = state.performance_mode ? state.preset : PSFXIni();

      std::vector<std::string> library_files;

      for (const Effect &effect : state.effects) {
         library_files.push_back(effect.name);
      }

      read_renamed_downloads(preset, library_files);
      adopt_preset_locked(state, std::move(preset), path);

      // A preset's definitions change compiled code, so effects they touch are
      // recompiled; everything else keeps running while the values apply.
      bool global_changed = previous_global != state.preset_definitions;

      for (size_t index = 0; index < state.effects.size(); index++) {
         const std::string &name = state.effects[index].name;
         auto before = previous_effect.find(name);
         auto after = state.effect_definitions.find(name);
         bool presence_changed = (before == previous_effect.end()) != (after == state.effect_definitions.end());
         bool values_changed = before != previous_effect.end() && after != state.effect_definitions.end()
            && before->second != after->second;

         // Performance Mode compiled the old preset's values in.
         bool constants_changed = state.performance_mode && effect_loaded_or_loading(state.effects[index])
            && !same_preset_section(previous_values, state.preset, name);

         if (global_changed || presence_changed || values_changed || constants_changed) {
            invalidate_effect_locked(state, index);
         }
      }

      apply_preset_locked(state);

      // SkipLoadingDisabledEffects held back the effects earlier presets did not
      // list; the ones this preset lists load now, as they would at startup.
      if (state.skip_disabled && state.active_seen) {
         for (size_t index = 0; index < state.effects.size(); index++) {
            bool listed = effect_listed_in_preset(state, state.effects[index].name);

            if (listed && !effect_loaded_or_loading(state.effects[index])) {
               queue_compile_locked(state, index, state.active, true);
            }
         }
      }

      state.config.set_string(kGeneral, "PresetPath", path.u8string());
      config = state.config;
      config_path = state.config_path;
      revision = ++state.save_revision;
   }

   save_snapshot(config, config_path, revision);
   log_line("PRESET loaded " + path.u8string());

   return true;
}

bool ps_fx_save_preset() {
   State &state = runtime();
   PSFXIni preset;
   fs::path path;
   uint64_t revision = 0;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      compose_preset_locked(state);
      state.preset_dirty = false;
      preset = state.preset;
      path = state.preset_path;
      revision = ++state.save_revision;
   }

   if (!save_snapshot(preset, path, revision)) {
      keep_unsaved_edits(state, path, revision);

      return false;
   }

   note_saved(state);

   return true;
}

// The new file is written first; only once it exists does it become the
// active preset, so a failed Save As leaves the active preset, ReShade.ini and
// any unsaved edits as they were.
bool ps_fx_save_preset_as(const fs::path &path) {
   State &state = runtime();
   PSFXIni preset;
   uint64_t revision = 0;
   bool had_edits = false;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      compose_preset_locked(state);
      had_edits = state.preset_dirty;
      state.preset_dirty = false;
      preset = state.preset;
      revision = ++state.save_revision;
   }

   if (!save_snapshot(preset, path, revision)) {
      if (had_edits) {
         keep_unsaved_edits(state, path, revision);
      }

      return false;
   }

   note_saved(state);

   PSFXIni config;
   fs::path config_path;
   uint64_t config_revision = 0;

   {
      std::lock_guard<std::mutex> lock(state.mutex);
      bool changed_since = state.preset_dirty || state.save_revision != revision;

      state.preset_path = path;
      state.config.set_string(kGeneral, "PresetPath", path.u8string());
      config = state.config;
      config_path = state.config_path;
      config_revision = ++state.save_revision;

      // Edits made while the file was written belong in it too.
      if (changed_since) {
         schedule_preset_save_locked(state);
      } else {
         state.preset_dirty = false;
      }
   }

   save_snapshot(config, config_path, config_revision);

   return true;
}

void ps_fx_set_input(const PSFXFrameInputs &inputs) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   // Presses and movement accumulate until a frame consumes them.
   bool key_pressed[256];
   bool mouse_pressed[5];
   std::memcpy(key_pressed, state.inputs.key_pressed, sizeof(key_pressed));
   std::memcpy(mouse_pressed, state.inputs.mouse_pressed, sizeof(mouse_pressed));
   float wheel = state.inputs.mouse_wheel_delta;
   float delta_x = state.inputs.mouse_delta_x;
   float delta_y = state.inputs.mouse_delta_y;

   state.inputs = inputs;
   state.inputs.has_input = true;
   state.inputs.mouse_wheel_delta += wheel;
   state.inputs.mouse_delta_x += delta_x;
   state.inputs.mouse_delta_y += delta_y;

   for (size_t key = 0; key < 256; key++) {
      state.inputs.key_pressed[key] = state.inputs.key_pressed[key] || key_pressed[key];
   }

   for (size_t button = 0; button < 5; button++) {
      state.inputs.mouse_pressed[button] = state.inputs.mouse_pressed[button] || mouse_pressed[button];
   }
}

void ps_fx_set_overlay_open(bool open) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   state.overlay_open = open;
}

void ps_fx_set_frame_clock(const PSFXFrameClock &clock) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   state.frame_clock = clock;
   state.frame_clock_set = true;
}

void ps_fx_request_technique_times() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   state.technique_times_requested = Clock::now();
}

namespace {

constexpr const char *kControlRequest = "/tmp/prismshade_fx_request";

// The look-request file beside ReShade.ini, through which the launcher switches presets by game
// (ADR 0065); empty until ReShade.ini's place is known.
std::string look_request_path() {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   return state.config_path.empty() ? std::string()
                                    : (state.config_path.parent_path() / kPSFXLookRequestName).u8string();
}

// Loads the preset a look request names, at most every 30th frame like the control request.
// Anything but a preset load is refused and the file is deleted either way.
void poll_look_request() {
   std::string path = look_request_path();

   if (path.empty() || access(path.c_str(), F_OK) != 0) {
      return;
   }

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      std::string request;

      if (FILE *file = fopen(path.c_str(), "r")) {
         char line[1100];

         if (fgets(line, sizeof(line), file) != nullptr) {
            request = line;
         }

         fclose(file);
      }

      unlink(path.c_str());

      std::optional<fs::path> preset = ps_fx_look_request_preset(request);
      std::error_code error;
      bool exists = preset && fs::is_regular_file(*preset, error);
      bool applied = exists && ps_fx_load_preset(*preset);
      std::string named = preset ? preset->filename().u8string() : std::string("(not a preset request)");

      log_line(std::string("LOOK ") + (applied ? "applied " : exists ? "failed " : "ignored ") + named);
   });
}

// PS_FX_CONTROL=1 lets verification drive the runtime without the overlay:
// writing "preset <path>", "reload", "effects on", "effects off",
// "stage after-ui" or "stage before-ui" to /tmp/prismshade_fx_request applies
// it and deletes the file. The render thread only checks that the file
// exists, every 30th frame.
void poll_control_request() {
   static int enabled = -1;
   static uint64_t polls = 0;

   if (enabled < 0) {
      const char *flag = getenv("PS_FX_CONTROL");
      enabled = flag != nullptr && flag[0] == '1' ? 1 : 0;
   }

   if ((polls++ % 30) != 0) {
      return;
   }

   poll_look_request();

   if (enabled == 0 || access(kControlRequest, F_OK) != 0) {
      return;
   }

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      std::string request;

      if (FILE *file = fopen(kControlRequest, "r")) {
         char line[1024];

         if (fgets(line, sizeof(line), file) != nullptr) {
            request = trim(line);
         }

         fclose(file);
      }

      unlink(kControlRequest);

      bool applied = false;

      if (request.compare(0, 7, "preset ") == 0) {
         applied = ps_fx_load_preset(fs::u8path(trim(request.substr(7))));
      } else if (request == "reload") {
         ps_fx_reload();
         applied = true;
      } else if (request == "effects on" || request == "effects off") {
         ps_fx_set_effects_enabled(request == "effects on");
         applied = true;
      } else if (request == "stage after-ui" || request == "stage before-ui") {
         ps_fx_set_after_ui(request == "stage after-ui");
         applied = true;
      } else if (request == "performance on" || request == "performance off") {
         ps_fx_set_performance_mode(request == "performance on");
         applied = true;
      } else if (request == "steady on" || request == "steady off") {
         ps_fx_set_steady_effects(request == "steady on");
         applied = true;
      }

      log_line(std::string("CONTROL ") + (applied ? "applied " : "ignored ") + request);
   });
}

}  // namespace

namespace {

// Records a game frame's format and size in ReShade.ini for the next launch's
// early compile. ReShade.ini is written off the render thread.
void remember_frame_locked(State &state, const FrameKey &key) {
   if (state.remembered_valid && state.remembered == key) {
      return;
   }

   uint32_t size[2] = {key.width, key.height};
   uint32_t format = static_cast<uint32_t>(key.format);

   state.remembered = key;
   state.remembered_valid = true;
   state.config.set_uints(kPrismShade, "LastFrameSize", size, 2);
   state.config.set_uints(kPrismShade, "LastFrameFormat", &format, 1);

   dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      State &current = runtime();
      PSFXIni config;
      fs::path config_path;
      uint64_t revision = 0;

      {
         std::lock_guard<std::mutex> lock(current.mutex);

         config = current.config;
         config_path = current.config_path;
         revision = ++current.save_revision;
      }

      if (!config_path.empty()) {
         save_snapshot(config, config_path, revision);
      }
   });
}

}  // namespace

id<MTLTexture> ps_fx_snapshot_depth(id<MTLCommandBuffer> command_buffer, id<MTLTexture> depth) {
   State &state = runtime();

   if (command_buffer == nil || depth == nil || !depth_copy_accepts(depth)) {
      return nil;
   }

   id<MTLRenderPipelineState> depth_copy = nil;
   id<MTLTexture> snapshot = nil;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (!state.started || state.fatal) {
         return nil;
      }

      request_depth_pipelines_locked(state, depth.device);
      depth_copy = state.depth_copy;

      bool needs_target = state.depth_snapshot == nil || state.depth_snapshot.width != depth.width
         || state.depth_snapshot.height != depth.height || state.depth_snapshot.device != depth.device;

      if (needs_target) {
         state.depth_snapshot = make_target(depth.device, MTLPixelFormatR32Float, depth.width, depth.height);
      }

      snapshot = state.depth_snapshot;
   }

   if (depth_copy == nil || snapshot == nil) {
      return nil;
   }

   encode_depth_pass(command_buffer, depth_copy, depth, snapshot, nullptr);

   return snapshot;
}

void ps_fx_reset_history(id<MTLCommandBuffer> command_buffer) {
   State &state = runtime();
   std::shared_ptr<Permutation> permutation;
   PSFXFrameConfig config;

   if (command_buffer == nil) {
      return;
   }

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (!state.started || !state.active_seen) {
         return;
      }

      for (Effect &effect : state.effects) {
         effect.uniforms.reset_sources();
      }

      permutation = find_permutation_locked(state, state.active, command_buffer.device);

      if (permutation == nullptr) {
         return;
      }

      config = frame_config_locked(state, *permutation);
   }

   std::string warnings;
   ps_fx_reset_textures(config, permutation->registry, command_buffer, warnings);
   log_line("RESET HISTORY" + (warnings.empty() ? std::string() : " " + warnings));
}

bool ps_fx_depth_ready(id<MTLDevice> device) {
   State &state = runtime();
   std::lock_guard<std::mutex> lock(state.mutex);

   if (device == nil) {
      return false;
   }

   request_depth_pipelines_locked(state, device);

   return state.depth_copy != nil && state.depth_encode != nil && state.depth_encode_float != nil;
}

bool ps_fx_render(id<MTLCommandBuffer> command_buffer, PSFXStage stage, id<MTLTexture> scene,
                  id<MTLTexture> depth, PSFXClipPlanes clip, uint64_t scene_epoch, const PSFrameCamera *camera) {
   State &state = runtime();

   if (command_buffer == nil || scene == nil) {
      return false;
   }

   ps_fx_start_if_requested();
   poll_control_request();

   std::shared_ptr<Permutation> permutation;
   std::vector<RenderItem> items;
   id<MTLRenderPipelineState> depth_encode = nil;
   id<MTLRenderPipelineState> depth_copy = nil;
   id<MTLBuffer> uniforms = nil;
   id<MTLCounterSampleBuffer> timestamps = nil;
   bool measure_times = false;
   std::vector<double> encode_ms;
   uint64_t serial = 0;
   PSFXFrameInputs inputs;
   size_t uniform_bytes = 0;
   PSSteady *steady = nullptr;
   std::vector<SteadyRun> steady_runs;
   std::string steady_names;

   {
      std::lock_guard<std::mutex> lock(state.mutex);

      if (!state.started || state.disabled_by_environment) {
         return false;
      }

      // Checked before the frame key: each stage has its own target format,
      // and the other stage must not switch the effects' frame.
      bool stage_active = (stage == PSFXStage::after_ui) == g_after_ui.load(std::memory_order_relaxed);

      if (!stage_active) {
         return false;
      }

      // The same scene reached again without a new render: effects already
      // ran on it, and running them again would stack them.
      bool repeated = scene_epoch != 0 && scene_epoch == state.last_epoch
         && reinterpret_cast<uintptr_t>((__bridge void *)scene) == state.last_scene;

      if (repeated) {
         state.frames_skipped_repeat++;

         return false;
      }

      if (state.fatal) {
         return false;
      }

      state.techniques_awaiting_guard = 0;

      bool scene_usable = scene.sampleCount == 1 && scene.textureType == MTLTextureType2D
         && (scene.usage & MTLTextureUsageRenderTarget) != 0 && (scene.usage & MTLTextureUsageShaderRead) != 0;

      if (!scene_usable) {
         set_bypass_locked(state, "scene texture is not a single-sample, readable render target");

         return false;
      }

      FrameKey key;
      key.width = static_cast<uint32_t>(scene.width);
      key.height = static_cast<uint32_t>(scene.height);
      key.format = scene.pixelFormat;

      if (state.msl_version == 0) {
         state.msl_version = ps_fx_msl_version_for(scene.device);
         log_line(std::string("MATH functions=") + (ps_fx_precise_functions_for(scene.device) ? "precise" : "fast")
                  + " on " + scene.device.name.UTF8String);
      }

      state.game_frames_seen = true;

      bool size_changes = state.active_seen && !(state.active == key);
      bool size_has_resources = find_permutation_locked(state, key, scene.device) != nullptr;

      if (size_changes && !size_has_resources) {
         Clock::time_point now = Clock::now();

         if (!(state.settling_key == key)) {
            state.settling_key = key;
            state.settling_since = now;
         }

         if (now - state.settling_since < kFrameSizeSettleTime) {
            set_bypass_locked(state, "the frame size is changing");

            return false;
         }
      }

      if (!state.active_seen || !(state.active == key)) {
         bool first_frame = !state.active_seen;

         state.active = key;
         state.active_seen = true;
         remember_frame_locked(state, key);

         if (first_frame) {
            queue_initial_compiles_locked(state);
         }

         char line[160];
         snprintf(line, sizeof(line), "FRAME %ux%u %s", key.width, key.height, ps_fx_format_name(key.format));
         log_line(line);
      }

      permutation = find_permutation_locked(state, key, scene.device);

      if (permutation == nullptr && !frame_size_has_headroom(scene.device, key)) {
         set_bypass_locked(state, "the GPU has too little free memory for effects at this frame size; effects "
                                  "start when the game leaves room");

         return false;
      }

      if (permutation == nullptr) {
         double now = std::chrono::duration<double>(Clock::now().time_since_epoch()).count();

         if (!state.frame_size_builds.allow(now)) {
            set_bypass_locked(state, "the frame size changed too often; effects wait until it has not changed for "
                                     "a while, to spare the GPU driver");

            return false;
         }

         permutation = create_permutation_locked(state, key, scene.device);

         if (permutation == nullptr) {
            set_bypass_locked(state, "could not allocate the effect frame resources");

            return false;
         }

         std::vector<char> enabled = effects_with_enabled_technique(state);

         for (size_t index = 0; index < state.effects.size(); index++) {
            if (enabled[index] != 0) {
               request_builds_for_effect_locked(state, index);
            }
         }
      }

      permutation->last_used = state.frame_count;

      handle_toggle_keys_locked(state);

      if (!state.effects_enabled) {
         set_bypass_locked(state, "effects are turned off");
         clear_frame_input_deltas_locked(state);

         return false;
      }

      fill_frame_inputs_locked(state, inputs);

      bool depth_is_depth_format = depth != nil && depth_copy_accepts(depth);
      bool depth_is_float = depth_is_float_copy(depth);
      bool clip_valid = std::isfinite(clip.near_plane) && std::isfinite(clip.far_plane) && clip.near_plane > 0.0f
         && clip.far_plane > clip.near_plane;

      // Each effect reads depth one way or the other (ADR 0010, ADR 0011), so
      // a frame can need both.
      bool real_depth = state.real_depth;

      if (clip_valid && depth_is_depth_format) {
         depth_encode = state.depth_encode;
      } else if (clip_valid && depth_is_float) {
         depth_encode = state.depth_encode_float;
      }

      depth_copy = depth_is_depth_format ? state.depth_copy : nil;

      bool distance_ready = depth_encode != nil;
      bool windows_ready = depth_copy != nil || depth_is_float;

      // An effect given the measured angle also reads distance, the depth that angle is true for.
      // With no camera, or no distance to give, it keeps the preset's angle and the depth that
      // angle was tuned on (ADR 0068). Performance Mode compiles preset values into the shaders,
      // so nothing uploaded reaches them.
      bool follows_camera = state.measured_fov && !state.performance_mode;
      float measured_degrees = follows_camera ? g_measured_field_of_view.load(std::memory_order_relaxed) : 0.0f;
      auto takes_camera = [measured_degrees, distance_ready](const Effect &effect) {
         bool camera_measured = measured_degrees > 0.0f;
         bool distance_usable = distance_ready && effect.depth_problem.empty();

         return camera_measured && distance_usable && effect.has_field_of_view;
      };

      std::vector<char> &effect_listed = state.effect_listed;
      effect_listed.assign(state.effects.size(), 0);
      bool needs_guard = false;

      for (size_t order_index : state.order) {
         Technique &technique = state.techniques[order_index];

         bool runs = technique.enabled && technique.blocked.empty();

         if (!runs || technique.effect >= permutation->built.size()) {
            continue;
         }

         Effect &effect = state.effects[technique.effect];
         const std::shared_ptr<PSFXBuiltEffect> &built = permutation->built[technique.effect];
         bool current = built != nullptr && permutation->built_generation[technique.effect] == effect.generation;

         if (!current) {
            request_builds_for_effect_locked(state, technique.effect);
            continue;
         }

         if (permutation->built_layout[technique.effect] != effect.uniform_layout) {
            auto compiled_here = effect.compiled.find(permutation->key);

            if (compiled_here == effect.compiled.end() || !compiled_here->second->success) {
               continue;
            }

            adopt_uniforms_locked(state, effect, compiled_here->second->module);

            if (permutation->built_layout[technique.effect] != effect.uniform_layout) {
               continue;
            }
         }

         auto found = std::find_if(built->techniques.begin(), built->techniques.end(),
                                   [&technique](const PSFXBuiltTechnique &item) { return item.name == technique.name; });

         if (found == built->techniques.end()) {
            continue;
         }

         // New code waits one frame for its name to reach the guard file.
         // Changed values of code already on screen keep rendering meanwhile,
         // so dragging a slider never blinks the effect.
         if (!effect_confirmed(effect)) {
            bool guarded = state.guard_on_disk.count(effect.name) != 0;
            bool code_on_screen = effect.shown_generation == effect.generation;
            bool pending_current = effect.pending_serial != 0 && effect.pending_generation == effect.generation
               && effect.pending_edit == effect.edit_count;

            needs_guard = true;

            if (!guarded && !code_on_screen) {
               state.techniques_awaiting_guard++;
               continue;
            }

            if (!pending_current) {
               effect.pending_serial = state.encode_serial + 1;
               effect.pending_generation = effect.generation;
               effect.pending_edit = effect.edit_count;
            }
         }

         RenderItem item;
         item.built = built;
         item.technique = static_cast<size_t>(found - built->techniques.begin());
         item.effect = technique.effect;
         item.technique_id = technique.id;
         item.depth_decoding = effect.depth_decoding;
         item.depth_known = effect.depth_problem.empty();
         item.reads_distance = real_depth || effect.depth_of_field || takes_camera(effect);
         items.push_back(item);
         effect_listed[technique.effect] = 1;
      }

      bool any_reads_distance = std::any_of(items.begin(), items.end(),
                                            [](const RenderItem &item) { return item.reads_distance; });

      if (any_reads_distance && !clip_valid && !state.clip_invalid_logged) {
         state.clip_invalid_logged = true;

         char line[160];
         snprintf(line, sizeof(line), "DEPTH clip planes near=%g far=%g are not usable: effects reading distance get no depth",
                  clip.near_plane, clip.far_plane);
         log_line(line);
      }

      if (needs_guard) {
         request_guard_locked(state);
      }

      // The techniques reaching the frame are logged whenever that set
      // changes, so a capture can be matched to what actually rendered.
      uint64_t rendered_hash = 14695981039346656037ull;

      for (const RenderItem &item : items) {
         rendered_hash = (rendered_hash ^ item.technique_id) * 1099511628211ull;
      }

      if (rendered_hash != state.rendered_set_hash) {
         state.rendered_set_hash = rendered_hash;
         std::string names;

         for (const RenderItem &item : items) {
            auto found = std::find_if(state.techniques.begin(), state.techniques.end(),
                                      [&item](const Technique &technique) { return technique.id == item.technique_id; });

            if (found != state.techniques.end()) {
               names += (names.empty() ? "" : ", ") + unique_name(state, *found);
            }
         }

         log_line("RENDERING " + (names.empty() ? std::string("nothing") : names));
      }

      // The load pause holds while the same effects run at the same size with
      // the same settings; any change measures again from nothing.
      uint64_t load_signature = rendered_hash;

      for (const RenderItem &item : items) {
         const Effect &effect = state.effects[item.effect];
         load_signature = (load_signature ^ effect.generation) * 1099511628211ull;
         load_signature = (load_signature ^ effect.edit_count) * 1099511628211ull;
      }

      load_signature = (load_signature ^ ((uint64_t(key.width) << 32) | key.height)) * 1099511628211ull;

      if (load_signature != state.load_signature) {
         state.load_signature = load_signature;
         state.load_watch.clear();
         state.load_watch_serial = state.encode_serial;

         if (!state.load_pause.empty()) {
            log_line("LOAD pause lifted: the effects that run, their settings or the frame size changed");

            if (state.fault_notice == state.load_pause) {
               state.fault_notice.clear();
            }

            state.load_pause.clear();
         }
      }

      if (!state.load_pause.empty() && !items.empty()) {
         clear_frame_input_deltas_locked(state);
         set_bypass_locked(state, "paused, frames with effects were too slow on the GPU");

         return false;
      }

      // Uniform blocks go into one buffer, each at a 256-byte boundary.
      std::vector<NSUInteger> &offsets = state.uniform_offsets;
      offsets.assign(state.effects.size(), 0);

      for (size_t index = 0; index < state.effects.size(); index++) {
         if (effect_listed[index] == 0) {
            continue;
         }

         Effect &effect = state.effects[index];
         bool reads_distance = real_depth || effect.depth_of_field || takes_camera(effect);

         // An effect whose depth can't be encoded as distance gets none, and
         // bufready_depth tells it so.
         inputs.depth_ready = reads_distance ? distance_ready && effect.depth_problem.empty() : windows_ready;
         effect.uniforms.update_specials(inputs, state.random_state);
         offsets[index] = uniform_bytes;
         uniform_bytes += (effect.uniforms.storage().size() + 255u) & ~static_cast<size_t>(255u);
      }

      uniforms = items.empty() ? nil : acquire_uniform_buffer(scene.device, std::max<size_t>(uniform_bytes, 256));

      if (uniforms != nil) {
         auto *contents = static_cast<uint8_t *>(uniforms.contents);

         // The measured angle goes into the uploaded copy only, so the sliders and the saved
         // preset keep the numbers the person set (ADR 0055).
         for (size_t index = 0; index < state.effects.size(); index++) {
            const std::vector<uint8_t> &storage = state.effects[index].uniforms.storage();

            if (effect_listed[index] != 0 && !storage.empty()) {
               std::memcpy(contents + offsets[index], storage.data(), storage.size());

               if (takes_camera(state.effects[index])) {
                  ps_fx_write_field_of_view(state.effects[index].uniforms, contents + offsets[index], storage.size(),
                                            measured_degrees);
               }
            }
         }
      }

      for (RenderItem &item : items) {
         item.uniform_offset = offsets[item.effect];
      }

      // Techniques with a "timeout" annotation turn themselves off, counting
      // only frames they rendered, as in ReShade: one still compiling keeps
      // its whole timeout.
      for (Technique &technique : state.techniques) {
         bool counting_down = technique.enabled && technique.time_left_ms > 0;
         bool rendered = counting_down && std::any_of(items.begin(), items.end(), [&technique](const RenderItem &item) {
            return item.technique_id == technique.id;
         });

         if (rendered) {
            technique.time_left_ms -= static_cast<int64_t>(inputs.frame_time_ms);

            if (technique.time_left_ms <= 0) {
               technique.enabled = false;
               log_technique_change(state, technique, "timeout");
            }
         }
      }

      clear_frame_input_deltas_locked(state);
      state.techniques_last_frame = items.size();

      if (items.empty()) {
         bool any_enabled = std::any_of(state.techniques.begin(), state.techniques.end(),
                                        [](const Technique &technique) { return technique.enabled; });

         state.steady_status = ps_fx_steady_effects() ? "No ambient occlusion, reflection or illumination effect is on"
                                                      : "";

         set_bypass_locked(state, any_enabled ? "enabled effects are still compiling or failed" : "");

         return false;
      }

      if (uniforms == nil) {
         set_bypass_locked(state, "could not allocate the effect uniform buffer");

         return false;
      }

      set_bypass_locked(state, "");

      serial = ++state.encode_serial;

      for (const RenderItem &item : items) {
         state.effects[item.effect].shown_generation = state.effects[item.effect].generation;
      }

      measure_times = update_technique_times_locked(state, scene.device, items);

      if (measure_times && !state.gpu_times_unsupported) {
         timestamps = acquire_timestamp_buffer(scene.device);

         if (timestamps == nil) {
            state.gpu_times_unsupported = true;
            log_line("GPU TIMES unavailable: could not create a timestamp sample buffer");
         }
      }

      request_depth_pipelines_locked(state, scene.device);

      bool steady_on = ps_fx_steady_effects();

      if (steady_on && state.steady == nullptr) {
         state.steady = ps_steady_create(scene.device);
      }

      if (steady_on) {
         steady_runs = mark_steady_runs_locked(state, items);

         for (const RenderItem &item : items) {
            auto found = std::find_if(state.techniques.begin(), state.techniques.end(),
                                      [&item](const Technique &technique) { return technique.id == item.technique_id; });

            if (item.steady_run >= 0 && found != state.techniques.end()) {
               steady_names += (steady_names.empty() ? "" : ", ") + technique_label(*found);
            }
         }
      }

      bool steady_ready = steady_on && !steady_runs.empty() && ps_steady_ready(state.steady, scene.pixelFormat);

      // History left from frames that were not smoothed, or before the switch was last off,
      // belongs to another moment.
      if (steady_ready && state.steady_last_serial + 1 != serial) {
         ps_steady_reset(state.steady);
      }

      steady = steady_ready ? state.steady : nullptr;
      state.steady_last_serial = steady_ready ? serial : state.steady_last_serial;

      if (!steady_on) {
         state.steady_status.clear();
      } else if (steady_runs.empty()) {
         state.steady_status = "No ambient occlusion, reflection or illumination effect is on";
      } else if (!steady_ready) {
         std::string problem = ps_steady_problem(state.steady);

         state.steady_status = problem.empty() ? "Starting" : "Not available: " + problem;
      }

      state.last_epoch = scene_epoch;
      state.last_scene = reinterpret_cast<uintptr_t>((__bridge void *)scene);
   }

   PSSteadyVerdict steady_verdict = PSSteadyVerdict::skipped;

   @try {
      bool any_reads_windows = std::any_of(items.begin(), items.end(),
                                           [](const RenderItem &item) { return !item.reads_distance; });
      id<MTLTexture> windows_depth = any_reads_windows || steady != nullptr
         ? windows_depth_for(*permutation, command_buffer, depth_copy, depth) : nil;
      PSFrameCamera steady_camera = camera != nullptr ? *camera : PSFrameCamera();
      std::vector<char> steady_kept(steady_runs.size(), 0);
      PSFXFrameTargets targets;
      targets.backbuffer = scene;
      targets.backbuffer_srgb = srgb_view_of_scene(*permutation, scene);
      targets.color = permutation->color;
      targets.color_srgb = permutation->color_srgb;
      targets.empty = permutation->empty;
      targets.stencil = permutation->registry.stencil;
      targets.uniforms = uniforms;

      if (measure_times) {
         encode_ms.assign(items.size(), 0.0);
      }

      for (size_t index = 0; index < items.size(); index++) {
         const RenderItem &item = items[index];
         bool is_timed = timestamps != nil && index < kTimedTechniques;
         Clock::time_point encode_start = measure_times ? Clock::now() : Clock::time_point();

         targets.depth = !item.reads_distance ? windows_depth
            : depth_encode == nil || !item.depth_known ? nil
            : encoded_depth_for(*permutation, command_buffer, depth_encode, depth, clip, item.depth_decoding, serial);
         targets.uniform_offset = item.uniform_offset;
         targets.timestamps = is_timed ? timestamps : nil;
         targets.timestamp_index = index * 2;

         size_t run = static_cast<size_t>(std::max(item.steady_run, 0));
         bool begins_steady = steady != nullptr && item.starts_steady_run && windows_depth != nil;

         if (begins_steady) {
            steady_kept[run] = ps_steady_begin(steady, command_buffer, scene, static_cast<uint32_t>(run),
                                               steady_runs[run].key) ? 1 : 0;
         }

         ps_fx_encode_technique(command_buffer, item.built->techniques[item.technique], targets);

         if (item.ends_steady_run && steady_kept[run] != 0) {
            steady_verdict = ps_steady_finish(steady, command_buffer, scene, windows_depth, steady_camera,
                                              static_cast<uint32_t>(run), steady_runs[run].pattern_pixels);
         }

         if (measure_times) {
            encode_ms[index] = std::chrono::duration<double, std::milli>(Clock::now() - encode_start).count();
         }
      }
   } @catch (NSException *exception) {
      std::lock_guard<std::mutex> lock(state.mutex);

      // Metal refused a command. Stop running effects for the rest of the
      // session rather than risk the game's frame; the reason is shown.
      state.fatal = true;
      set_bypass_locked(state, std::string("Metal rejected an effect command: ")
                                  + (exception.reason != nil ? exception.reason.UTF8String : "unknown"));
      release_uniform_buffer(uniforms);

      if (timestamps != nil) {
         release_timestamp_buffer(timestamps);
      }

      return false;
   }

   std::shared_ptr<Permutation> retained_permutation = permutation;
   std::vector<std::shared_ptr<PSFXBuiltEffect>> retained;

   if (measure_times) {
      note_cpu_times(items, encode_ms);
   }

   std::vector<uint64_t> timed_ids;

   for (const RenderItem &item : items) {
      retained.push_back(item.built);

      if (timestamps != nil && timed_ids.size() < kTimedTechniques) {
         timed_ids.push_back(item.technique_id);
      }
   }

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      (void)retained_permutation;
      (void)retained;

      release_uniform_buffer(uniforms);
      note_gpu_result(finished, serial);

      if (timestamps != nil) {
         if (finished.status == MTLCommandBufferStatusCompleted) {
            note_gpu_times(timestamps, timed_ids);
         }

         release_timestamp_buffer(timestamps);
      }
   }];

   std::lock_guard<std::mutex> lock(state.mutex);
   state.frames_rendered++;

   if (steady != nullptr) {
      bool camera_known = camera != nullptr && camera->valid;
      const char *how = steady_verdict == PSSteadyVerdict::over_time ? "in the image and over time"
         : steady_verdict == PSSteadyVerdict::skipped                 ? nullptr
         : camera == nullptr                                         ? "in the image; over time from the next launch"
         : camera_known                                              ? "in the image; over time from the next frame"
                                                                     : "in the image; the camera is not known";

      state.steady_status = how != nullptr ? "Smoothing " + steady_names + " " + how : "Waiting for depth";
   }

   if (state.frames_rendered == 1 || state.frames_rendered % 600 == 0) {
      char line[160];
      snprintf(line, sizeof(line), "RENDER frames=%llu skippedRepeat=%llu techniques=%zu",
               static_cast<unsigned long long>(state.frames_rendered),
               static_cast<unsigned long long>(state.frames_skipped_repeat), items.size());
      log_line(line);
   }

   return true;
}
