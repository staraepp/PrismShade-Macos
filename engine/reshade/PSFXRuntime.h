#pragma once

#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>
#include <utility>
#include <vector>

#include "PSFXUniforms.h"

// The ReShade FX runtime: discovers effects in the configured search paths,
// compiles them off the render thread, builds their Metal resources, applies
// presets, and renders enabled techniques in preset order. This header has no
// Metal types so overlay pages can use it; the render entry point lives in
// PSFXRender.h.
//
// Configuration follows ReShade.ini ([GENERAL] EffectSearchPaths,
// TextureSearchPaths, PresetPath, PreprocessorDefinitions, TechniqueSorting)
// and lives at <support>/reshade/ReShade.ini. Presets are ReShade preset files.

enum class PSFXEffectStatus {
   // Found in a search path, not compiled yet.
   discovered,
   // Waiting for, or running, the front end (preprocess, parse, translate).
   compiling,
   // Front end done: techniques and uniforms are known.
   compiled,
   // Waiting for, or running, the Metal build for the current frame size.
   building,
   // Ready to render at the current frame size.
   ready,
   // Failed; `errors` says why.
   failed,
};

struct PSFXEffectView {
   size_t index = 0;
   std::string name;
   std::filesystem::path path;
   PSFXEffectStatus status = PSFXEffectStatus::discovered;
   std::string errors;
   double status_seconds = 0.0;
   double compile_ms = 0.0;
   double build_ms = 0.0;
   bool has_enabled_technique = false;
   // The preset lists a technique of this file as `Technique@File.fx`. An effect
   // that fails to compile has no techniques to turn on, so this is how a preset's
   // wish for it shows.
   bool listed_in_preset = false;
   size_t uniform_count = 0;
   std::vector<std::pair<std::string, std::string>> used_definitions;
   std::vector<std::pair<std::string, std::string>> preset_definitions;
};

struct PSFXTechniqueView {
   size_t index = 0;
   size_t effect = 0;
   std::string name;
   std::string effect_name;
   std::string label;
   std::string tooltip;
   bool enabled = false;
   // Why the runtime refuses to run it; it stays off whatever turns it on.
   std::string blocked;
   bool hidden = false;
   bool forced = false;
   PSFXEffectStatus status = PSFXEffectStatus::discovered;
   uint32_t toggle_key[4] = {};
   double cpu_ms = 0.0;
   double gpu_ms = 0.0;
};

// A texture an effect declares, as ReShade's statistics list it.
struct PSFXTextureView {
   std::string name;
   // "1024x1024", "32x32x32" or "256".
   std::string size;
   uint32_t mipmaps = 0;
   std::string format;
   uint64_t bytes = 0;
   size_t effect_count = 0;
};

struct PSFXSettings {
   std::vector<std::string> effect_search_paths;
   std::vector<std::string> texture_search_paths;
   std::vector<std::pair<std::string, std::string>> global_definitions;
   std::filesystem::path preset_path;
   // ReShade's SkipLoadingDisabledEffects ("Load only enabled effects").
   bool skip_loading_disabled_effects = false;
};

struct PSFXRuntimeSummary {
   // False until the first frame starts the runtime.
   bool started = false;
   bool effects_enabled = true;
   size_t effect_count = 0;
   size_t technique_count = 0;
   size_t enabled_count = 0;
   size_t compiling_count = 0;
   size_t failed_count = 0;
   uint32_t frame_width = 0;
   uint32_t frame_height = 0;
   std::string frame_format;
   std::string bypass_reason;
   // Set when a GPU fault turned an effect off; cleared by a reload.
   std::string fault_notice;
   // Set when the preset could not be written, so edits are not being saved;
   // cleared once a save lands.
   std::string save_notice;
   // Names the blocked techniques the preset turns on, which stay off, and why.
   std::string blocked_notice;
   uint64_t frames_rendered = 0;
   uint64_t frames_skipped_repeat = 0;
   // Techniques the last frame that reached the effects drew; one that is
   // ready still sits out a frame while its name reaches the startup guard.
   size_t techniques_last_frame = 0;
   // Ready techniques that frame left out until the startup guard file names
   // their effects; the guard is written in the background, so they draw a few
   // frames later.
   size_t techniques_awaiting_guard = 0;
   std::filesystem::path preset_path;
   std::filesystem::path config_path;
   // The preset lists a technique that no loaded effect defines, or one whose
   // effect failed to load.
   bool preset_incomplete = false;
   // Of those, a technique whose effect is not installed or does not define it,
   // rather than one whose effect is installed and failed to compile.
   bool preset_missing_effects = false;
   // The effect files behind those, each once: ones no installed effect provides, and ones
   // installed that failed to load. A technique listed without a file name stands as itself.
   std::vector<std::string> preset_missing_files;
   std::vector<std::string> preset_failed_files;
};

// Folder holding ReShade.ini and the default preset.
std::filesystem::path ps_fx_support_directory();

// A host other than the game, such as the clip renderer, keeps its own
// ReShade.ini, presets and startup guard in `support`, and its own log, so it
// never writes the game's. Call once, before ps_fx_runtime_start.
void ps_fx_set_host_paths(const std::filesystem::path &support, const std::filesystem::path &log);

// Ends the process at once as a stop its host asked for, not a crash: the
// startup guard is removed, so the effects it names start next time. Safe to
// call from a signal handler, which the process must then not return from.
void ps_fx_exit_cleanly_from_signal(void);

// Folder a new ReShade.ini searches, with every subfolder, for effects and
// their textures (ADR 0006).
std::filesystem::path ps_fx_shaders_directory();

// Loads ReShade.ini, the preset, and starts discovering and compiling
// effects. Safe to call more than once; later calls do nothing. Must not run
// during image initialization: the compiler's static tables may not exist yet.
void ps_fx_runtime_start();

// For the injected library's load-time constructor: the runtime starts on a
// background queue at the first presented frame instead. Processes that never
// present, such as Roblox's crash handler, never start it.
void ps_fx_runtime_request_start();

// Starts the runtime requested above, off the caller's thread. The present
// path calls it every frame, so effects discover and compile while the game
// loads, before its first scene; the render path calls it too.
void ps_fx_start_if_requested();

// While effects compile or build: how many are still loading, and how many
// are loading or loaded. False when nothing is loading.
bool ps_fx_loading_progress(size_t *remaining, size_t *total);

// For hosts that never render, such as the overlay preview: starts the
// runtime and compiles every effect for this frame size, so the effect list
// and variables fill in. Blocks while the search paths are scanned, so it
// must not run on a render thread. Does nothing once a frame has been seen.
void ps_fx_list_without_frames(uint32_t width, uint32_t height);

// Rescans the search paths and recompiles every effect, as ReShade's Reload.
void ps_fx_reload();

PSFXSettings ps_fx_settings();
// Writes ReShade.ini and reloads.
void ps_fx_apply_settings(const PSFXSettings &settings);

// Imports a ReShade.ini written on Windows: its preprocessor definitions and
// technique sorting are taken over; search paths that do not exist on this
// machine are ignored and reported.
bool ps_fx_import_reshade_ini(const std::filesystem::path &path, std::string &report);

bool ps_fx_effects_enabled();
void ps_fx_set_effects_enabled(bool enabled);

// Effects run beneath Roblox's UI, on the pre-tonemap scene, unless this is
// set. After the UI they see the final display image as ReShade does, and
// they change Roblox's UI too. Stored as ApplyEffectsAfterUI in ReShade.ini's
// [PRISMSHADE] section; PS_FX_STAGE=after-ui or before-ui overrides it for a
// launch. Reading it takes no lock, so the present hook may call it.
bool ps_fx_after_ui();
void ps_fx_set_after_ui(bool after_ui);

// Frame generation (ADR 0062): a frame halfway between two of the game's, shown between them.
// Stored as FrameGeneration in ReShade.ini's [PRISMSHADE] section; PS_FRAME_GENERATION=1 or 0
// overrides it for a launch. It needs the game's camera, which only hooks installed before the
// game builds its pipelines can read, so the saved value is read once at load
// (ps_fx_frame_generation_saved) and turning it on later takes effect at the next launch.
// Reading it takes no lock, so the present hook may call it.
bool ps_fx_frame_generation_saved();
bool ps_fx_frame_generation();
void ps_fx_set_frame_generation(bool enabled);

// Steady effects (ADR 0064): what runs of noisy depth effects (ambient occlusion, reflections,
// global illumination) add to the image is smoothed in the image and, with the game's camera,
// over time. Stored as SteadyEffects in ReShade.ini's [PRISMSHADE] section; PS_STEADY_EFFECTS=1
// or 0 overrides it for a launch. Smoothing over time needs the camera, read like frame
// generation's, so a switch turned on during a session smooths in the image only until the next
// launch. Reading it takes no lock, so the present hook may call it.
bool ps_fx_steady_effects_saved();
bool ps_fx_steady_effects();
void ps_fx_set_steady_effects(bool enabled);

// One line on what Steady effects did last frame, for the menu; empty while it is off.
std::string ps_fx_steady_status();

// Effects read Roblox's depth unchanged, as ReShade does on Windows, which is
// what presets made there are tuned for. A preset can instead give its effects
// depth as distance in studs (ADR 0010), stored as PrismShadeRealDepth=1 in its
// global section; turning it off removes the key. Loading a preset applies
// its choice. Depth-of-field effects read distance either way (ADR 0011).
bool ps_fx_real_depth();
void ps_fx_set_real_depth(bool enabled);

// An effect's field-of-view uniform (SSR_FIELD_OF_VIEW, VERTICAL_FOV) holds whatever angle the preset's
// author tuned by eye, as it does on Windows. A preset can instead make those uniforms follow the
// camera measured in the game (ADR 0055), stored as PrismShadeMeasuredFov=1 in its global section;
// turning it off removes the key. The measured angle goes into the values the effects read, never
// into the sliders or the saved preset, and it needs a game started with the camera measured.
// Reading it takes no lock, so the present hook may call it.
bool ps_fx_measured_fov();
void ps_fx_set_measured_fov(bool enabled);

// The camera the bridge measured. Every field is zero when it has no valid camera.
struct PSFXMeasuredCamera {
   float vertical_fov_degrees = 0.0f;
   float near_plane = 0.0f;
   float aspect = 0.0f;
};

// The bridge reports the camera it measured, or zeros when it has no valid camera. A field of view
// that is not a finite positive number counts as no camera. Safe to call from the present hook.
void ps_fx_set_measured_camera(float vertical_fov_degrees, float near_plane, float aspect);
PSFXMeasuredCamera ps_fx_measured_camera();

// A page that shows the measured camera asks every frame it draws, since the bridge reads the camera
// only while someone wants it. The request lapses a second after the last call. Safe to call from
// any thread.
void ps_fx_request_camera_readout();
bool ps_fx_camera_readout_requested();

// The angle effects receive now, or zero when the preset does not follow the camera, no camera
// was measured, or Performance Mode has compiled the preset's values into the shaders.
float ps_fx_applied_field_of_view();

// ReShade's Performance Mode, PerformanceMode in ReShade.ini's [GENERAL]
// section. Effects compile with their preset values as constants the Metal
// compiler folds, so those values cannot be edited until it is turned off.
// Switching recompiles every loaded effect; so does loading a preset that
// changes an effect's values while it is on.
bool ps_fx_performance_mode();
void ps_fx_set_performance_mode(bool enabled);

// The GPU time limit for frames with effects (ADR 0019): kPSFXLoadLimitMs,
// unless a host check lowers it to see the pause without loading the GPU.
// Setting it measures again from nothing and lifts a pause.
void ps_fx_set_load_limit_ms(double limit_ms);

PSFXRuntimeSummary ps_fx_summary();
std::vector<PSFXEffectView> ps_fx_effects();
// Techniques in render order.
std::vector<PSFXTechniqueView> ps_fx_techniques();

// Textures at the current frame size that effects with an enabled technique
// use, by name. Empty while nothing has rendered.
std::vector<PSFXTextureView> ps_fx_textures();

// Times each technique, on the CPU while it is encoded and on the GPU, as
// ReShade does while its statistics show. Timing stops a second after the
// last call, so a page showing the times calls this every frame it draws.
// PSFXTechniqueView::cpu_ms and gpu_ms are zero while nothing asks; gpu_ms
// stays zero on GPUs that cannot sample timestamps between passes.
void ps_fx_request_technique_times();

// Compiles an effect that has not been compiled yet, for example one skipped
// by SkipLoadingDisabledEffects, so its techniques and variables appear.
void ps_fx_request_effect(size_t effect);

void ps_fx_set_technique_enabled(size_t technique, bool enabled);
// Moves a technique to another position in the render order.
void ps_fx_move_technique(size_t technique, size_t new_position);

// Puts these techniques first, in this order; the rest keep their order after
// them.
void ps_fx_set_technique_order(const std::vector<size_t> &technique_ids);

// A technique's toggle key as ReShade stores it: a Windows virtual-key code,
// then Ctrl, Shift and Alt flags. A zero key removes it. Saved to the preset.
void ps_fx_set_technique_toggle_key(size_t technique_id, const uint32_t key[4]);

// Runs `edit` with the effect's uniform store while holding the runtime lock.
// Return true from `edit` when a value changed so the preset is saved. `edit`
// must not call back into this API: the lock is not recursive.
bool ps_fx_edit_uniforms(size_t effect, const std::function<bool(PSFXUniformStore &)> &edit);

// Resets every uniform of the effect to its default.
void ps_fx_reset_effect(size_t effect);

// Per-effect preset definitions; changing them recompiles the effect.
void ps_fx_set_effect_definitions(size_t effect,
                                  const std::vector<std::pair<std::string, std::string>> &definitions);
// Preset-wide definitions.
std::vector<std::pair<std::string, std::string>> ps_fx_preset_definitions();
void ps_fx_set_preset_definitions(const std::vector<std::pair<std::string, std::string>> &definitions);

std::filesystem::path ps_fx_preset_path();
std::vector<std::filesystem::path> ps_fx_preset_files();
bool ps_fx_load_preset(const std::filesystem::path &path);
bool ps_fx_save_preset();
bool ps_fx_save_preset_as(const std::filesystem::path &path);

// Input for the "key", "mouse*" and "overlay_*" uniform sources, fed by the
// overlay's input monitor. Key codes are Windows virtual-key codes.
void ps_fx_set_input(const PSFXFrameInputs &inputs);
void ps_fx_set_overlay_open(bool open);

// For hosts that render recordings: every frame from now on takes its time
// from `clock` instead of the wall clock (ps_fx_apply_frame_clock).
void ps_fx_set_frame_clock(const PSFXFrameClock &clock);
