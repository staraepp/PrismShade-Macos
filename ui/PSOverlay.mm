#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/task_info.h>
#include <float.h>
#include <math.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <optional>
#include <os/lock.h>

#include "PSConfig.h"
#include "PSBuildInfo.h"
#include "PSDiagnostics.h"
#include "PSEngine.h"
#include "PSFXRuntime.h"
#include "PSFrameGenStatus.h"
#include "PSFrameGenStage.h"
#include "PSFinder.h"
#include "PSRenderPass.h"
#include "PSParamIndex.h"
#include "PSLut.h"
#include "PSOverlay.h"
#include "PSOverlayBackground.h"
#include "PSHooking.h"
#include "PSInput.h"
#include "PSAboutPage.h"
#include "PSAttribution.h"
#include "PSHomePage.h"
#include "PSLegacyPage.h"
#include "PSLogPage.h"
#include "PSLutPanel.h"
#include "PSMaterialTheme.h"
#include "PSOverlayFonts.h"
#include "PSOverlayPages.h"
#include "PSOverlayPrefs.h"
#include "PSOverlayShell.h"
#include "PSOverlayTheme.h"
#include "PSOverlayThemeFiles.h"
#include "PSOverlayWalkthrough.h"
#include "PSPanelRegistry.h"
#include "PSParamWidgets.h"
#include "PSPresetsPage.h"
#include "PSRecorder.h"
#include "PSRecordingControls.h"
#include "PSSettingsPage.h"
#include "PSSimplePage.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"
#include "imgui_internal.h"
#include "backends/imgui_impl_metal.h"

static bool g_overlay_ready = false;
static _Atomic bool g_overlay_visible = false;
static float g_overlay_scale = 1.0f;
static double g_overlay_last_time = 0.0;

// What the font atlas and style were last built from, so they are rebuilt only
// when one of these actually changes.
static char g_atlas_font_name[PS_PREFS_FONT_NAME_MAX] = "";
static float g_atlas_main_drawn = 0.0f;
static float g_atlas_osd_drawn = 0.0f;
static float g_atlas_scale = 0.0f;
static unsigned int g_applied_revision = 0;
static bool g_applied_once = false;
static ImFont *g_osd_font = NULL;
static unsigned long long g_overlay_frames = 0;
// What the last encode drew onto, so the same drawing can go onto frame generation's images.
static bool g_overlay_drew_last = false;
static NSUInteger g_overlay_drew_width = 0;
static NSUInteger g_overlay_drew_height = 0;
static MTLPixelFormat g_overlay_drew_format = MTLPixelFormatInvalid;

static double g_cost_drain = 0.0;
static double g_cost_frame = 0.0;
static double g_cost_encode = 0.0;
static double g_cost_wait = 0.0;
static _Atomic double g_cost_gpu = 0.0;
static _Atomic unsigned long long g_gpu_samples = 0;

static double g_present_last = 0.0;
static double g_present_total = 0.0;
static double g_present_worst = 0.0;
static unsigned long long g_present_count = 0;
static bool g_present_was_visible = false;

#define PS_HISTORY 180

static float g_interval_history[PS_HISTORY] = {0.0f};
static int g_interval_cursor = 0;
static int g_interval_filled = 0;
static unsigned long long g_present_frames = 0;
static unsigned long long g_present_missed = 0;

// Device facts captured from the live drawable each frame, so the readout
// describes the surface actually being presented rather than an assumption.
static char g_device_name[64] = "";
static unsigned long g_drawable_width = 0;
static unsigned long g_drawable_height = 0;
static unsigned long g_pixel_format = 0;
static double g_device_allocated_mb = 0.0;
static double g_device_working_set_mb = 0.0;

static int ps_overlay_refresh_hz(void) {
   static int cached = 0;

   if (cached > 0) {
      return cached;
   }

   NSScreen *screen = [NSScreen mainScreen];
   NSInteger maximum = screen != nil ? screen.maximumFramesPerSecond : 60;

   cached = maximum > 0 ? (int)maximum : 60;

   return cached;
}

static double ps_overlay_now_ms(void) {
   static mach_timebase_info_data_t timebase;
   static dispatch_once_t once;

   dispatch_once(&once, ^{
      mach_timebase_info(&timebase);
   });

   double ticks = (double)mach_absolute_time();

   return ticks * (double)timebase.numer / (double)timebase.denom / 1.0e6;
}

// Compared by drawn size, so a live slider only rebuilds the atlas when the
// size it produces actually changes.
static float ps_overlay_drawn_size(const PSOverlayPrefs *prefs, float scale, float backing_scale) {
   return ps_fonts_drawn_size(ps_fonts_find(prefs->font_name), prefs->font_size * scale, backing_scale);
}

static bool ps_overlay_atlas_is_current(const PSOverlayPrefs *prefs, float backing_scale) {
   bool same_font = strcmp(g_atlas_font_name, prefs->font_name) == 0;
   bool same_size = fabsf(g_atlas_main_drawn - ps_overlay_drawn_size(prefs, 1.0f, backing_scale)) < 0.001f;
   bool same_osd = fabsf(g_atlas_osd_drawn - ps_overlay_drawn_size(prefs, prefs->osd_text_scale, backing_scale)) <
                   0.001f;
   bool same_density = fabsf(g_atlas_scale - backing_scale) < 0.01f;

   return same_font && same_size && same_osd && same_density;
}

// Fonts are rasterised in device pixels for the drawable's density and laid out
// in points, and the style scales with the font as ReShade's does with its
// 13 px default. Rebuilt between frames, before NewFrame, so the GPU texture
// can be recreated safely.
static void ps_overlay_build_fonts_and_style(id<MTLDevice> device, float backing_scale, bool recreate_texture) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();

   if (!ps_overlay_atlas_is_current(prefs, backing_scale)) {
      PSFontSet fonts = ps_fonts_build(prefs->font_name, prefs->font_size, prefs->osd_text_scale, backing_scale);

      g_osd_font = fonts.osd;
      ps_material_set_fonts(fonts.medium, fonts.headline, fonts.icons);
      snprintf(g_atlas_font_name, sizeof(g_atlas_font_name), "%s", prefs->font_name);
      g_atlas_main_drawn = ps_overlay_drawn_size(prefs, 1.0f, backing_scale);
      g_atlas_osd_drawn = ps_overlay_drawn_size(prefs, prefs->osd_text_scale, backing_scale);
      g_atlas_scale = backing_scale;

      if (recreate_texture) {
         ImGui_ImplMetal_DestroyFontsTexture();
         ImGui_ImplMetal_CreateFontsTexture(device);
      }

      char line[192];
      snprintf(line, sizeof(line), "overlay fonts font=%s drawn=%.1fpt density=%.2f", prefs->font_name,
               (double)fonts.main_points, (double)backing_scale);
      ps_diag_write("/tmp/prismshade_ui.txt", line);
   }

   const PSFontEntry *font = ps_fonts_find(prefs->font_name);
   float drawn_points = ps_fonts_drawn_size(font, prefs->font_size, backing_scale);
   float style_scale = drawn_points / 13.0f;

   ps_theme_apply(prefs, style_scale);
   ps_param_widgets_set_scale(style_scale);
}

static PSInputBinding input_binding(PSKeyBinding binding) {
   return PSInputBinding{binding.code, binding.modifiers};
}

static void ps_overlay_publish_bindings(const PSOverlayPrefs *prefs) {
   PSInputBindings bindings;

   bindings.overlay = input_binding(prefs->overlay_key);
   bindings.effects = input_binding(prefs->effects_key);
   bindings.reload = input_binding(prefs->reload_key);
   bindings.previous_preset = input_binding(prefs->previous_preset_key);
   bindings.next_preset = input_binding(prefs->next_preset_key);
   bindings.fps = input_binding(prefs->fps_key);
   bindings.frametime = input_binding(prefs->frametime_key);
   bindings.record = input_binding(prefs->record_key);

   ps_input_set_bindings(&bindings);
}

// The shortcut keys the main thread saw since the last present. As in
// ReShade, the effect toggle key turns the ReShade effects on or off, and
// the FPS and frame time keys switch their OSD item between off and always.
static void ps_overlay_apply_key_requests(PSOverlayPrefs *prefs) {
   PSInputRequests requests;
   ps_input_take_requests(&requests);

   if (requests.effect_toggles % 2 == 1) {
      ps_fx_set_effects_enabled(!ps_fx_effects_enabled());
   }

   if (requests.reloads > 0) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         ps_fx_reload();
      });
   }

   if (requests.record_toggles % 2 == 1) {
      ps_recording_toggle("stopped with the Record key");
   }

   bool toggles_fps = requests.fps_toggles % 2 == 1;
   bool toggles_frametime = requests.frametime_toggles % 2 == 1;

   if (toggles_fps) {
      prefs->show_fps = prefs->show_fps != PS_OSD_HIDDEN ? PS_OSD_HIDDEN : PS_OSD_ALWAYS;
   }

   if (toggles_frametime) {
      prefs->show_frametime = prefs->show_frametime != PS_OSD_HIDDEN ? PS_OSD_HIDDEN : PS_OSD_ALWAYS;
   }

   if (toggles_fps || toggles_frametime) {
      ps_overlay_prefs_save();
   }
}

static void ps_overlay_init(id<MTLDevice> device, float backing_scale) {
   ps_panel_lut_set_device(device);

   if (g_overlay_ready) {
      return;
   }

   IMGUI_CHECKVERSION();
   ImGui::CreateContext();

   ImGuiIO &io = ImGui::GetIO();
   io.IniFilename = NULL;
   io.LogFilename = NULL;
   io.BackendFlags |= ImGuiBackendFlags_HasMouseCursors;

   // ReShade's Ctrl conventions: physical Ctrl stays Ctrl, and the input layer
   // reports Cmd as Ctrl too. ImGui's macOS mode would swap them and turn
   // Ctrl+click into a right-click.
   io.ConfigMacOSXBehaviors = false;

   ImGuiPlatformIO &platform_io = ImGui::GetPlatformIO();
   platform_io.Platform_GetClipboardTextFn = [](ImGuiContext *) { return ps_input_clipboard_text(); };
   platform_io.Platform_SetClipboardTextFn = [](ImGuiContext *, const char *text) {
      ps_input_set_clipboard_text(text);
   };

   ps_overlay_build_fonts_and_style(device, backing_scale, false);
   g_applied_revision = ps_overlay_prefs()->revision;

   ImGui_ImplMetal_Init(device);

   g_overlay_ready = true;

   char line[128];
   snprintf(line, sizeof(line), "overlay init scale=%.2f", backing_scale);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}


static const char *pixel_format_name(unsigned long format) {
   if (format == MTLPixelFormatBGRA8Unorm) {
      return "BGRA8Unorm";
   }

   if (format == MTLPixelFormatBGRA8Unorm_sRGB) {
      return "BGRA8Unorm sRGB";
   }

   if (format == MTLPixelFormatRGB10A2Unorm) {
      return "RGB10A2Unorm";
   }

   if (format == MTLPixelFormatRGBA16Float) {
      return "RGBA16Float";
   }

   return "unknown";
}

static const char *thermal_state_name(void) {
   NSProcessInfoThermalState state = [NSProcessInfo processInfo].thermalState;

   if (state == NSProcessInfoThermalStateNominal) {
      return "Nominal";
   }

   if (state == NSProcessInfoThermalStateFair) {
      return "Fair";
   }

   if (state == NSProcessInfoThermalStateSerious) {
      return "Serious";
   }

   return "Critical";
}

static double process_footprint_mb(void) {
   task_vm_info_data_t info;
   mach_msg_type_number_t count = TASK_VM_INFO_COUNT;

   kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO,
                                    (task_info_t)&info, &count);

   if (result != KERN_SUCCESS) {
      return 0.0;
   }

   return (double)info.phys_footprint / (1024.0 * 1024.0);
}

// The footprint syscall and the thermal query change on the order of seconds,
// so they are sampled about once a second rather than on every frame the System
// section is open.
static double cached_footprint_mb(void) {
   static double cached = 0.0;
   static double sampled_at = 0.0;

   double now = CACurrentMediaTime();

   if (sampled_at == 0.0 || now - sampled_at >= 1.0) {
      cached = process_footprint_mb();
      sampled_at = now;
   }

   return cached;
}

static const char *cached_thermal_state_name(void) {
   static const char *cached = "Nominal";
   static double sampled_at = 0.0;

   double now = CACurrentMediaTime();

   if (sampled_at == 0.0 || now - sampled_at >= 1.0) {
      cached = thermal_state_name();
      sampled_at = now;
   }

   return cached;
}

// Mean and worst are a single cheap pass and feed the FPS colour that shows
// whether or not the section is expanded.
static void interval_stats(double *mean_ms, double *worst_ms) {
   *mean_ms = 0.0;
   *worst_ms = 0.0;

   int count = g_interval_filled;

   if (count <= 0) {
      return;
   }

   double total = 0.0;

   for (int index = 0; index < count; index++) {
      float interval = g_interval_history[index];

      total += interval;

      if (interval > *worst_ms) {
         *worst_ms = interval;
      }
   }

   *mean_ms = total / (double)count;
}

// Translated from ReShade's draw_gui_statistics, which lays values out in
// columns at a third and two thirds of the window width.
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
static void stats_columns(const char *label, const char *middle, const char *right,
                          const ImVec4 *right_color) {
   float window_width = ImGui::GetWindowWidth();

   ImGui::TextUnformatted(label);

   if (middle != NULL) {
      ImGui::SameLine(window_width * 0.33333333f);
      ImGui::TextUnformatted(middle);
   }

   if (right != NULL) {
      float right_column = window_width * 0.66666666f;
      bool middle_overflows = ImGui::GetItemRectMax().x + 10.0f > ImGui::GetWindowPos().x + right_column;

      // A long value pushes the last column to its own line, as ReShade does
      // with long technique names.
      if (middle_overflows) {
         ImGui::SetCursorPosX(right_column);
      } else {
         ImGui::SameLine(right_column);
      }

      if (right_color != NULL) {
         ImGui::TextColored(*right_color, "%s", right);
      } else {
         ImGui::TextUnformatted(right);
      }
   }
}

static double session_uptime_ms(void) {
   static double started = 0.0;

   if (started <= 0.0) {
      started = ps_overlay_now_ms();
   }

   return ps_overlay_now_ms() - started;
}

static void stats_general(double mean_ms, const PSHookingFrameStats *frame_stats) {
   if (!ImGui::CollapsingHeader("General", ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   float plot_minimum = (float)(mean_ms * 0.5);
   float plot_maximum = (float)(mean_ms * 1.5);

   ImGui::SetNextItemWidth(ImGui::GetContentRegionAvail().x);
   ImGui::PlotLines("##framerate", g_interval_history, g_interval_filled, g_interval_cursor, NULL,
                    plot_minimum, plot_maximum, ImVec2(0.0f, 50.0f));

   time_t now = time(NULL);
   struct tm local;
   localtime_r(&now, &local);

   char text[4][2][64];

   snprintf(text[0][0], sizeof(text[0][0]), "%.4d-%.2d-%.2d %d", local.tm_year + 1900, local.tm_mon + 1,
            local.tm_mday, local.tm_hour * 3600 + local.tm_min * 60 + local.tm_sec);
   snprintf(text[0][1], sizeof(text[0][1]), "%.0f ms", session_uptime_ms());

   bool has_scene = frame_stats->scene_width > 0;
   unsigned long resolution_width = has_scene ? frame_stats->scene_width : g_drawable_width;
   unsigned long resolution_height = has_scene ? frame_stats->scene_height : g_drawable_height;

   snprintf(text[1][0], sizeof(text[1][0]), "%lux%lu", resolution_width, resolution_height);
   snprintf(text[1][1], sizeof(text[1][1]), "Format %s", pixel_format_name(g_pixel_format));

   snprintf(text[2][0], sizeof(text[2][0]), "%.2f fps", mean_ms > 0.0 ? 1000.0 / mean_ms : 0.0);
   snprintf(text[2][1], sizeof(text[2][1]), "%8.3f ms", mean_ms);

   snprintf(text[3][0], sizeof(text[3][0]), "%8.3f ms GPU", ps_render_grade_gpu_ms());

   char refresh[32];
   snprintf(refresh, sizeof(refresh), "%d Hz", ps_overlay_refresh_hz());

   char memory[32];
   snprintf(memory, sizeof(memory), "%.0f MB", g_device_allocated_mb);

   char frame_label[48];
   snprintf(frame_label, sizeof(frame_label), "Frame %llu:", g_present_frames + 1);

   char process_id[32];
   snprintf(process_id, sizeof(process_id), "PID %d", getpid());

   stats_columns("API:", "Metal", refresh, NULL);
   stats_columns("Hardware:", g_device_name, memory, NULL);
   stats_columns("Application:", [NSProcessInfo processInfo].processName.UTF8String, process_id, NULL);
   stats_columns("Time:", text[0][0], text[0][1], NULL);
   stats_columns("Resolution:", text[1][0], text[1][1], NULL);
   stats_columns(frame_label, text[2][0], text[2][1], NULL);
   stats_columns("Post-Processing:", NULL, text[3][0], NULL);
}

// The built-in effects have no timers, so where ReShade shows CPU and GPU
// times this shows each enabled one's internal resolution and workload.
static void stats_technique_row(const char *name, int scale_slot, float taps, const char *taps_unit,
                                const PSHookingFrameStats *frame_stats) {
   char resolution[48] = "";
   char workload[48] = "";

   if (scale_slot >= 0) {
      float scale = slot_value(scale_slot);
      unsigned long width = (unsigned long)((float)frame_stats->scene_width * scale);
      unsigned long height = (unsigned long)((float)frame_stats->scene_height * scale);

      snprintf(resolution, sizeof(resolution), "%lux%lu", width, height);
   }

   if (taps > 0.0f) {
      snprintf(workload, sizeof(workload), "%.0f %s", taps, taps_unit);
   }

   stats_columns(name, resolution, workload, NULL);
}

// ReShade FX techniques in render order, as ReShade lists them: enabled ones
// only, and nothing while effects load or are switched off. As in ReShade,
// techniques are timed only while this list shows; the CPU time is the
// encoding, and a time appears once the first readings arrive.
static void stats_fx_techniques(void) {
   ps_fx_request_technique_times();

   size_t remaining = 0;
   size_t total = 0;
   bool is_loading = ps_fx_loading_progress(&remaining, &total);

   if (is_loading || !ps_fx_effects_enabled()) {
      return;
   }

   for (const PSFXTechniqueView &technique : ps_fx_techniques()) {
      if (!technique.enabled) {
         continue;
      }

      char cpu[32] = "";
      char gpu[32] = "";

      if (technique.cpu_ms > 0.0) {
         snprintf(cpu, sizeof(cpu), "%8.3f ms CPU", technique.cpu_ms);
      }

      if (technique.gpu_ms > 0.0) {
         snprintf(gpu, sizeof(gpu), "%8.3f ms GPU", technique.gpu_ms);
      }

      stats_columns(technique.name.c_str(), cpu, gpu, NULL);
   }
}

static void stats_techniques(const PSHookingFrameStats *frame_stats) {
   if (!ImGui::CollapsingHeader("Techniques", ImGuiTreeNodeFlags_DefaultOpen)) {
      return;
   }

   stats_fx_techniques();

   bool engine_on = ps_engine_is_enabled() != 0;

   if (!engine_on) {
      return;
   }

   int count = ps_effect_panel_count();

   for (int index = 0; index < count; index += 1) {
      const PSEffectPanel *panel = ps_effect_panel(index);

      if (!slot_flag(panel->enable_slot)) {
         continue;
      }

      int slot = panel->enable_slot;

      if (slot == PS_SLOT_AO_ENABLED) {
         stats_technique_row(panel->label, PS_SLOT_AO_RENDER_SCALE, slot_value(PS_SLOT_AO_SAMPLES),
                             "taps", frame_stats);
      } else if (slot == PS_SLOT_SSR_ENABLED) {
         float steps = slot_value(PS_SLOT_SSR_STEPS) + slot_value(PS_SLOT_SSR_REFINE_STEPS);

         stats_technique_row(panel->label, PS_SLOT_SSR_RENDER_SCALE, steps, "steps", frame_stats);
      } else if (slot == PS_SLOT_DOF_ENABLED) {
         float taps = slot_value(PS_SLOT_DOF_RINGS) * slot_value(PS_SLOT_DOF_SAMPLES);

         stats_technique_row(panel->label, PS_SLOT_DOF_RENDER_SCALE, taps, "taps", frame_stats);
      } else if (slot == PS_SLOT_GI_ENABLED) {
         float taps = slot_value(PS_SLOT_GI_SAMPLES) * slot_value(PS_SLOT_GI_RINGS);

         stats_technique_row(panel->label, PS_SLOT_GI_RENDER_SCALE, taps, "taps", frame_stats);
      } else {
         stats_technique_row(panel->label, -1, 0.0f, "", frame_stats);
      }
   }
}

// ReShade's "Render Targets & Textures", without the previews: each texture
// an effect on screen uses, and their total memory.
static void stats_fx_textures(void) {
   size_t remaining = 0;
   size_t total = 0;
   bool is_loading = ps_fx_loading_progress(&remaining, &total);

   if (!ImGui::CollapsingHeader("Render Targets & Textures", ImGuiTreeNodeFlags_DefaultOpen) || is_loading) {
      return;
   }

   const double mebibyte = 1024.0 * 1024.0;
   uint64_t total_bytes = 0;

   for (const PSFXTextureView &texture : ps_fx_textures()) {
      total_bytes += texture.bytes;

      ImGui::Text("%s%s", texture.name.c_str(), texture.effect_count > 1 ? " (pooled)" : "");
      ImGui::Text("%s | %u mipmap(s) | %s | %.3f MiB", texture.size.c_str(), texture.mipmaps,
                  texture.format.c_str(), (double)texture.bytes / mebibyte);
      ImGui::TextDisabled("Used by %zu effect(s)", texture.effect_count);
      ImGui::Spacing();
   }

   ImGui::Text("Total memory usage: %.3f MiB", (double)total_bytes / mebibyte);
}

static void stats_scene(const PSHookingFrameStats *frame_stats) {
   if (!ImGui::CollapsingHeader("Scene Pass")) {
      return;
   }

   const PSOverlayPalette &palette = ps_theme_palette();
   bool has_scene = frame_stats->scene_width > 0;

   char target[48];
   char samples[32];
   char encoders[32];
   char grades[48];

   snprintf(target, sizeof(target), "%lux%lu", frame_stats->scene_width, frame_stats->scene_height);
   snprintf(samples, sizeof(samples), "%lux MSAA", frame_stats->scene_samples);
   snprintf(encoders, sizeof(encoders), "%llu per frame", frame_stats->render_encoders);
   snprintf(grades, sizeof(grades), "%llu (%llu total)", frame_stats->grade_passes, frame_stats->grade_total);

   stats_columns("Scene:", has_scene ? "Detected" : "Not detected", NULL, NULL);

   if (!has_scene) {
      ImGui::SameLine(ImGui::GetWindowWidth() * 0.66666666f);
      ImGui::TextColored(palette.warning, "only exists in a game");
   }

   stats_columns("Target:", target, samples, NULL);
   stats_columns("Depth:", frame_stats->scene_has_depth ? "Attached" : "None", NULL, NULL);
   stats_columns("Render encoders:", encoders, NULL, NULL);
   stats_columns("Grades:", grades, NULL, NULL);
}

static void stats_overlay_cost(void) {
   if (!ImGui::CollapsingHeader("Overlay")) {
      return;
   }

   double overlay_gpu = g_gpu_samples > 0 ? g_cost_gpu / (double)g_gpu_samples : 0.0;

   // The accumulators are cleared every 300 frames, so divide by the frames that
   // have actually landed in the window since the last clear.
   unsigned long long cost_frames = g_overlay_frames % 300;
   double cost_sum = g_cost_drain + g_cost_frame + g_cost_encode + g_cost_wait;
   double overlay_cpu = cost_frames > 0 ? cost_sum / (double)cost_frames : 0.0;

   char cpu[32];
   char gpu[32];
   char drawable[48];
   char backing[32];

   snprintf(cpu, sizeof(cpu), "%8.3f ms CPU", overlay_cpu);
   snprintf(gpu, sizeof(gpu), "%8.3f ms GPU", overlay_gpu);
   snprintf(drawable, sizeof(drawable), "%lux%lu", g_drawable_width, g_drawable_height);
   snprintf(backing, sizeof(backing), "%.1fx", g_overlay_scale);

   stats_columns("Cost:", cpu, gpu, NULL);
   stats_columns("Drawable:", drawable, backing, NULL);
}

static void stats_system(void) {
   if (!ImGui::CollapsingHeader("System")) {
      return;
   }

   const PSOverlayPalette &palette = ps_theme_palette();

   char allocated[32];
   char working_set[32];
   char footprint[32];

   snprintf(allocated, sizeof(allocated), "%.0f MB", g_device_allocated_mb);
   snprintf(working_set, sizeof(working_set), "%.0f MB limit", g_device_working_set_mb);
   snprintf(footprint, sizeof(footprint), "%.2f GB", cached_footprint_mb() / 1024.0);

   const char *thermal = cached_thermal_state_name();
   bool thermal_nominal = strcmp(thermal, "Nominal") == 0;

   stats_columns("Metal memory:", allocated, working_set, NULL);
   stats_columns("Footprint:", footprint, NULL, NULL);
   stats_columns("Thermal state:", thermal, NULL, NULL);

   if (!thermal_nominal) {
      ImGui::SameLine(ImGui::GetWindowWidth() * 0.66666666f);
      ImGui::TextColored(palette.warning, "throttling likely");
   }
}

static void ps_overlay_page_statistics(void) {
   double mean_ms = 0.0;
   double worst_ms = 0.0;

   interval_stats(&mean_ms, &worst_ms);

   PSHookingFrameStats frame_stats;
   ps_hooking_frame_stats(&frame_stats);

   stats_general(mean_ms, &frame_stats);
   stats_techniques(&frame_stats);
   stats_fx_textures();
   stats_scene(&frame_stats);
   stats_overlay_cost();
   stats_system();
}


static const char *const kPageLabels[] = {"Home", "Legacy", "Settings", "Statistics", "Log", "About"};
static const char *const kPageProbeNames[] = {"home", "legacy", "settings", "statistics", "log", "about"};

static int g_page_active = PS_PAGE_HOME;
static int g_page_request = -1;
static bool g_font_scaling = false;
static bool g_width_save_pending = false;

// Set by launch probes for one run without touching the saved choice:
// -1 follows it, 0 is the advanced view, 1 the simple view.
static int g_view_override = -1;

static bool ps_overlay_simple_view(void) {
   if (g_view_override >= 0) {
      return g_view_override == 1;
   }

   return ps_overlay_prefs()->simple_view;
}

// The simple view keeps Home, Settings and About; Legacy, Statistics and Log
// belong to the advanced view.
static bool ps_overlay_page_is_advanced(int page) {
   return page == PS_PAGE_LEGACY || page == PS_PAGE_STATISTICS || page == PS_PAGE_LOG;
}

static bool ps_overlay_page_shown(int page) {
   return !ps_overlay_page_is_advanced(page) || !ps_overlay_simple_view();
}

static void ps_overlay_set_simple_view(bool simple_view) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();

   g_view_override = -1;
   prefs->simple_view = simple_view;
   ps_overlay_prefs_save();

   if (!ps_overlay_page_shown(g_page_active)) {
      g_page_request = PS_PAGE_HOME;
   }
}

// The first-run walkthrough. PS_OVERLAY_WALKTHROUGH=off keeps it from opening by itself and
// PS_OVERLAY_WALKTHROUGH=<n> opens it on step n, counted from 1, for a run that is not remembered.
// Headless runs (PS_OVERLAY_VISIBLE=1) leave it closed unless one of those asks for it.
// The folder every game shares, where the walkthrough's seen mark lives.
static std::string ps_overlay_support_folder(void) {
   NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/PrismShade"];

   return std::string(folder.UTF8String);
}

static bool g_walkthrough_off = false;
static bool g_walkthrough_offered = false;
static bool g_walkthrough_forced = false;
static size_t g_walkthrough_probe_step = 0;

static void ps_overlay_read_walkthrough_probe(void) {
   const char *walkthrough_env = getenv("PS_OVERLAY_WALKTHROUGH");
   const char *visible_env = getenv("PS_OVERLAY_VISIBLE");

   bool headless = visible_env != NULL && visible_env[0] == '1';
   bool switched_off = walkthrough_env != NULL && strcmp(walkthrough_env, "off") == 0;
   int requested_step = walkthrough_env != NULL ? atoi(walkthrough_env) : 0;

   if (requested_step > 0) {
      g_walkthrough_forced = true;
      g_walkthrough_probe_step = static_cast<size_t>(requested_step - 1);
   } else if (switched_off || headless) {
      g_walkthrough_off = true;
   }
}

// Opens the walkthrough the first time the overlay shows, or when Settings asks for a replay. A
// replay needs the simple view, since the steps point into it.
static void ps_overlay_start_walkthrough_if_due(PSOverlayPrefs *prefs) {
   if (ps_walkthrough_active()) {
      return;
   }

   bool replay = ps_walkthrough_take_replay_request();

   if (replay) {
      g_view_override = -1;

      if (!prefs->simple_view) {
         prefs->simple_view = true;
         ps_overlay_prefs_save();
      }

      g_page_request = PS_PAGE_HOME;
      ps_walkthrough_start(0);

      return;
   }

   if (g_walkthrough_forced && !g_walkthrough_offered) {
      g_walkthrough_offered = true;
      ps_walkthrough_start(g_walkthrough_probe_step);

      return;
   }

   // A person who used PrismShade before this mark existed has an interface.ini that reads as seen;
   // the mark follows it, so their next game does not open the walkthrough either.
   std::string support = ps_overlay_support_folder();
   bool seen_elsewhere = ps_walkthrough_mark_exists(support);

   if (prefs->walkthrough_seen && !seen_elsewhere) {
      ps_walkthrough_mark_write(support);
   }

   bool seen_before = prefs->walkthrough_seen || seen_elsewhere;
   bool offer = ps_walkthrough_should_offer(seen_before, g_walkthrough_offered, g_walkthrough_off);

   if (offer) {
      g_walkthrough_offered = true;
      g_page_request = PS_PAGE_HOME;
      ps_walkthrough_start(0);
   }
}

static void ps_overlay_draw_walkthrough(PSOverlayPrefs *prefs, ImVec2 panel_position, ImVec2 panel_size,
                                        bool simple_view) {
   char key_name[64];
   ps_input_key_name(prefs->overlay_key.code, prefs->overlay_key.modifiers, key_name, sizeof(key_name));

   PSWalkthroughFrame frame;

   frame.panel_position = panel_position;
   frame.panel_size = panel_size;
   frame.prefs = prefs;
   frame.overlay_key_name = key_name;
   frame.simple_view = simple_view;

   PSWalkthroughEnd ended = ps_walkthrough_draw(frame);

   if (ended == PSWalkthroughEnd::none) {
      return;
   }

   char line[64];
   snprintf(line, sizeof(line), "walkthrough %s", ended == PSWalkthroughEnd::finished ? "finished" : "skipped");
   ps_diag_write("/tmp/prismshade_ui.txt", line);

   if (!g_walkthrough_forced) {
      prefs->walkthrough_seen = true;
      ps_overlay_prefs_save();
      ps_walkthrough_mark_write(ps_overlay_support_folder());
   }
}

void ps_overlay_request_page(int page) {
   bool is_valid = page >= 0 && page < PS_PAGE_COUNT;

   if (is_valid) {
      g_page_request = page;
   }
}

// Left/Right step through the pages. Skipped while an item is active so arrow
// keys still belong to a slider being dragged or a text field being edited.
static void ps_overlay_page_keys(void) {
   bool item_busy = ImGui::IsAnyItemActive();

   if (item_busy || ps_walkthrough_active()) {
      return;
   }

   int step = 0;

   if (ImGui::IsKeyPressed(ImGuiKey_RightArrow, true)) {
      step = 1;
   } else if (ImGui::IsKeyPressed(ImGuiKey_LeftArrow, true)) {
      step = -1;
   }

   if (step == 0) {
      return;
   }

   // Home is shown in both views, so the search always ends.
   int next = g_page_active;

   do {
      next = (next + step + PS_PAGE_COUNT) % PS_PAGE_COUNT;
   } while (!ps_overlay_page_shown(next));

   g_page_request = next;
}

// PS_OVERLAY_ID_SWEEP=1 moves the mouse over the overlay one cell per frame and
// logs each widget ID Dear ImGui finds on more than one item. Dear ImGui only
// counts the items sharing the ID hovered on the previous frame, so a clash
// stays hidden until that exact widget is hovered. PS_OVERLAY_ID_SWEEP=<x>,<y>
// holds the mouse at that point instead, so a preview shows the red outline
// Dear ImGui draws around the clashing items.
static bool g_id_sweep = false;
static bool g_id_sweep_holds = false;
static ImVec2 g_id_sweep_hold;
static unsigned int g_id_sweep_frame = 0;
static ImVec2 g_id_sweep_recent[3];

static void ps_overlay_read_id_sweep_probe(void) {
   const char *sweep_env = getenv("PS_OVERLAY_ID_SWEEP");

   if (sweep_env == NULL || sweep_env[0] == '\0') {
      return;
   }

   float x = 0.0f;
   float y = 0.0f;

   g_id_sweep = true;
   g_id_sweep_holds = sscanf(sweep_env, "%f,%f", &x, &y) == 2;
   g_id_sweep_hold = ImVec2(x, y);
}

static void ps_overlay_sweep_mouse(void) {
   if (!g_id_sweep) {
      return;
   }

   ImGuiIO &io = ImGui::GetIO();
   const float cell = 12.0f;
   unsigned int columns = (unsigned int)fmaxf(1.0f, floorf(io.DisplaySize.x / cell));
   unsigned int rows = (unsigned int)fmaxf(1.0f, floorf(io.DisplaySize.y / cell));
   unsigned int index = g_id_sweep_frame % (columns * rows);
   ImVec2 position(((float)(index % columns) + 0.5f) * cell, ((float)(index / columns) + 0.5f) * cell);

   if (g_id_sweep_holds) {
      position = g_id_sweep_hold;
   }

   g_id_sweep_recent[g_id_sweep_frame % 3] = position;
   g_id_sweep_frame += 1;
   io.AddMousePosEvent(position.x, position.y);
}

// PS_OVERLAY_CLICK=<x>,<y>,<frame> moves the mouse to that point, in points from the
// top left, and presses and releases the left button on that frame the overlay
// draws, so a preview can press a control. The mouse arrives first because ImGui
// hovers a tab a frame after the mouse reaches it.
static bool g_click_probe = false;
static ImVec2 g_click_position;
static int g_click_frame = 0;
static int g_click_frames_drawn = 0;

static void ps_overlay_read_click_probe(void) {
   const char *click_env = getenv("PS_OVERLAY_CLICK");
   float x = 0.0f;
   float y = 0.0f;
   int frame = 0;

   g_click_probe = click_env != NULL && sscanf(click_env, "%f,%f,%d", &x, &y, &frame) == 3;
   g_click_position = ImVec2(x, y);
   g_click_frame = frame;
}

static void ps_overlay_click_probe(void) {
   if (!g_click_probe) {
      return;
   }

   bool is_first_frame = g_click_frames_drawn == 0;
   bool is_click_frame = g_click_frames_drawn == g_click_frame;
   g_click_frames_drawn += 1;
   ImGuiIO &io = ImGui::GetIO();

   if (is_first_frame) {
      io.AddMousePosEvent(g_click_position.x, g_click_position.y);
   }

   if (!is_click_frame) {
      return;
   }

   io.AddMouseButtonEvent(ImGuiMouseButton_Left, true);
   io.AddMouseButtonEvent(ImGuiMouseButton_Left, false);

   char line[96];
   snprintf(line, sizeof(line), "click probe at %.0f,%.0f", (double)g_click_position.x, (double)g_click_position.y);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

// Runs after NewFrame, which flags a clash two frames after the mouse hovered
// it: one frame records the hovered ID, the next counts the items using it.
static void ps_overlay_report_id_conflict(void) {
   static ImGuiID reported[32];
   static int reported_count = 0;

   ImGuiID conflict = ImGui::GetCurrentContext()->DebugDrawIdConflicts;
   bool is_new = g_id_sweep && conflict != 0 && reported_count < 32;

   for (int index = 0; is_new && index < reported_count; index += 1) {
      is_new = reported[index] != conflict;
   }

   if (!is_new) {
      return;
   }

   reported[reported_count] = conflict;
   reported_count += 1;

   ImVec2 hovered = g_id_sweep_recent[g_id_sweep_frame % 3];
   char line[128];
   snprintf(line, sizeof(line), "id conflict page=%s id=0x%08X mouse=%.0f,%.0f", kPageProbeNames[g_page_active],
            conflict, hovered.x, hovered.y);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

// Headless probes, same shape as PS_OVERLAY_VISIBLE. PS_OVERLAY_TAB keeps its
// original numbering: 0 is Home and N selects effect panel N on Home.
// PS_OVERLAY_PAGE selects a page by name ("presets" is kept as an alias for
// Settings, where the preset manager now lives), and PS_CONFIG_INSPECT needs
// the preset manager open so its inspector can appear. Probes aimed at
// ReShade's Home or at pages only the advanced view has open that view for
// the run; PS_OVERLAY_VIEW=simple|advanced picks one explicitly.
static void ps_overlay_read_launch_probes(void) {
   static bool probes_read = false;

   if (probes_read) {
      return;
   }

   probes_read = true;

   const char *tab_env = getenv("PS_OVERLAY_TAB");

   if (tab_env != NULL) {
      int requested = atoi(tab_env);

      if (requested > 0) {
         ps_home_page_select_effect(requested - 1);
         ps_simple_page_open_effect(requested - 1);
      }

      g_page_request = PS_PAGE_HOME;
      g_view_override = 0;
   }

   // PS_OVERLAY_CAMERA=<fov>,<near>,<aspect> shows a measured camera on the Depth page. A host
   // that renders frames replaces it with what the bridge measures.
   const char *camera_env = getenv("PS_OVERLAY_CAMERA");
   float camera_fov = 0.0f;
   float camera_near = 0.0f;
   float camera_aspect = 0.0f;

   if (camera_env != NULL && sscanf(camera_env, "%f,%f,%f", &camera_fov, &camera_near, &camera_aspect) == 3) {
      ps_fx_set_measured_camera(camera_fov, camera_near, camera_aspect);
   }

   const char *all_variables_env = getenv("PS_FX_SHOW_ALL_VARIABLES");

   if (all_variables_env != NULL && all_variables_env[0] == '1') {
      g_view_override = 0;
   }

   // PS_LEGACY_PANEL selects built-in effect panel N, counted from 1, on the
   // Legacy page, and shows its settings even while it is off.
   const char *legacy_env = getenv("PS_LEGACY_PANEL");

   if (legacy_env != NULL && atoi(legacy_env) > 0) {
      ps_legacy_page_select_effect(atoi(legacy_env) - 1);
      g_page_request = PS_PAGE_LEGACY;
      g_view_override = 0;
   }

   const char *inspect_env = getenv("PS_CONFIG_INSPECT");

   if (inspect_env != NULL && inspect_env[0] != '\0') {
      g_page_request = PS_PAGE_SETTINGS;
      ps_settings_page_open_presets();
   }

   // Hosts that never render, such as the overlay preview, load and compile
   // the effects anyway so the effect list and variables can be seen.
   const char *list_env = getenv("PS_FX_LIST_WITHOUT_FRAMES");

   if (list_env != NULL && list_env[0] == '1') {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
         ps_fx_list_without_frames(1920, 1080);
      });
   }

   ps_overlay_read_id_sweep_probe();
   ps_overlay_read_click_probe();
   ps_overlay_read_walkthrough_probe();

   // PS_OVERLAY_THEME applies the named theme for this run without saving it,
   // so a preview shows any theme.
   const char *theme_env = getenv("PS_OVERLAY_THEME");

   for (int index = 0; theme_env != NULL && index < ps_themes_count(); index += 1) {
      std::string error;
      bool matches = ps_themes_entry(index)->name == theme_env;

      if (matches && ps_themes_apply(index, ps_overlay_prefs(), &error)) {
         ps_overlay_prefs_changed();

         char line[192];
         snprintf(line, sizeof(line), "theme applied name=%s", theme_env);
         ps_diag_write("/tmp/prismshade_ui.txt", line);
      }
   }

   const char *page_env = getenv("PS_OVERLAY_PAGE");

   if (page_env != NULL && strcmp(page_env, "presets") == 0) {
      g_page_request = PS_PAGE_SETTINGS;
      ps_settings_page_open_presets();
   }

   if (page_env != NULL && strcmp(page_env, "depth") == 0) {
      g_page_request = PS_PAGE_SETTINGS;
      g_view_override = 0;
      ps_settings_page_open_depth();
   }

   for (int page = 0; page_env != NULL && page < PS_PAGE_COUNT; page += 1) {
      bool is_named = strcmp(page_env, kPageProbeNames[page]) == 0;

      if (is_named) {
         g_page_request = page;
      }

      if (is_named && ps_overlay_page_is_advanced(page)) {
         g_view_override = 0;
      }
   }

   const char *view_env = getenv("PS_OVERLAY_VIEW");

   if (view_env != NULL && strcmp(view_env, "simple") == 0) {
      g_view_override = 1;
   } else if (view_env != NULL && strcmp(view_env, "advanced") == 0) {
      g_view_override = 0;
   }
}

static void ps_overlay_record_page_drawn(int page) {
   static unsigned int drawn_pages = 0;
   unsigned int page_bit = 1u << (unsigned int)page;

   if ((drawn_pages & page_bit) != 0) {
      return;
   }

   drawn_pages |= page_bit;

   char line[64];
   snprintf(line, sizeof(line), "page drawn page=%s", kPageProbeNames[page]);
   ps_diag_write("/tmp/prismshade_ui.txt", line);
}

// Ctrl+scroll changes the font size, as in ReShade. Each notch moves to the next
// size the font draws crisply at: one point for regular fonts, one native
// multiple for pixel fonts. The size applies between frames and is written to
// disk once Ctrl is released.
static void ps_overlay_scale_with_wheel(void) {
   ImGuiIO &io = ImGui::GetIO();
   PSOverlayPrefs *prefs = ps_overlay_prefs();

   bool over_overlay = ImGui::IsWindowHovered(ImGuiHoveredFlags_AnyWindow);
   bool wants_resize = io.KeyCtrl && io.MouseWheel != 0.0f && over_overlay;

   const PSFontEntry *font = ps_fonts_find(prefs->font_name);
   float backing_scale = g_overlay_scale > 0.0f ? g_overlay_scale : 1.0f;

   if (wants_resize) {
      int direction = io.MouseWheel > 0.0f ? 1 : -1;
      float stepped = ps_fonts_step_size(font, prefs->font_size, backing_scale, direction);

      prefs->font_size = ps_overlay_prefs_clamp_font_size(stepped);
      ps_overlay_prefs_changed();
      io.MouseWheel = 0.0f;
      g_font_scaling = true;
   }

   if (!g_font_scaling) {
      return;
   }

   if (!io.KeyCtrl) {
      g_font_scaling = false;
      ps_overlay_prefs_save();
      return;
   }

   ImGuiStyle &style = ImGui::GetStyle();
   ImGuiViewport *viewport = ImGui::GetMainViewport();

   ImGui::SetNextWindowPos(viewport->GetCenter(), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(style.WindowPadding.x * 2.0f,
                                                           style.WindowPadding.y * 2.0f));

   ImGuiWindowFlags flags = ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoFocusOnAppearing |
                            ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove |
                            ImGuiWindowFlags_NoInputs | ImGuiWindowFlags_AlwaysAutoResize |
                            ImGuiWindowFlags_NoSavedSettings;

   ImGui::Begin("FontScaling", NULL, flags);
   float drawn = ps_fonts_drawn_size(font, prefs->font_size, backing_scale);

   ImGui::Text("Scaling font size (%d) with 'Ctrl' + mouse wheel", (int)roundf(drawn));
   ImGui::End();
   ImGui::PopStyleVar();
}

static void ps_overlay_draw_page(int page) {
   ps_overlay_record_page_drawn(page);

   if (page == PS_PAGE_HOME && ps_overlay_simple_view()) {
      ps_simple_page_draw();
   } else if (page == PS_PAGE_HOME) {
      ps_home_page_draw();
   } else if (page == PS_PAGE_LEGACY) {
      ps_legacy_page_draw();
   } else if (page == PS_PAGE_SETTINGS) {
      ps_settings_page_draw();
   } else if (page == PS_PAGE_STATISTICS) {
      ps_overlay_page_statistics();
   } else if (page == PS_PAGE_LOG) {
      ps_log_page_draw();
   } else {
      ps_about_page_draw();
   }
}

// ReShade docks its windows in a node on the left 35% of the screen. Without
// the docking branch of Dear ImGui, the node is drawn by hand: one window with
// the node's tab strip, its window-menu button, and the page below.
static void ps_overlay_window_menu(void) {
   float button_size = ImGui::GetFontSize();

   ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.0f, 0.0f, 0.0f, 0.0f));

   if (ImGui::ArrowButtonEx("##window_menu", ImGuiDir_Down, ImVec2(button_size, button_size),
                            ImGuiButtonFlags_NoNavFocus)) {
      ImGui::OpenPopup("##window_menu_popup");
   }

   ImGui::PopStyleColor();

   if (!ImGui::BeginPopup("##window_menu_popup")) {
      return;
   }

   for (int page = 0; page < PS_PAGE_COUNT; page += 1) {
      if (ps_overlay_page_shown(page) && ImGui::Selectable(kPageLabels[page], page == g_page_active)) {
         g_page_request = page;
      }
   }

   ImGui::Separator();

   if (ImGui::Selectable("Open base folder")) {
      ps_finder_open_directory(ps_finder_base_directory());
   }

   if (ImGui::Selectable("Open presets folder")) {
      ps_finder_open_directory(ps_config_directory());
   }

   if (ImGui::Selectable("Open LUT folder")) {
      ps_finder_open_directory(ps_lut_directory());
   }

   if (ImGui::Selectable("Open log folder")) {
      ps_finder_open_directory(ps_finder_log_directory());
   }

   ImGui::EndPopup();
}

static void ps_overlay_tab_strip(void) {
   ImGuiStyle &style = ImGui::GetStyle();
   ImGuiWindow *window = ImGui::GetCurrentWindow();

   float strip_height = ImGui::GetFontSize() + style.FramePadding.y * 2.0f;
   bool focused = ImGui::IsWindowFocused(ImGuiFocusedFlags_RootAndChildWindows);

   ImVec2 strip_min = window->Pos;
   ImVec2 strip_max = ImVec2(window->Pos.x + window->Size.x, window->Pos.y + strip_height);

   window->DrawList->AddRectFilled(strip_min, strip_max,
                                   ImGui::GetColorU32(focused ? ImGuiCol_TitleBgActive : ImGuiCol_TitleBg));

   ImGui::SetCursorPos(ImVec2(style.FramePadding.x, (strip_height - ImGui::GetFontSize()) * 0.5f));
   ps_overlay_window_menu();

   ImGui::SameLine(0.0f, style.ItemInnerSpacing.x);
   ImGui::SetCursorPosY(0.0f);

   int requested = g_page_request;
   g_page_request = -1;

   // A page the simple view doesn't have falls back to Home.
   if (requested >= 0 && !ps_overlay_page_shown(requested)) {
      requested = PS_PAGE_HOME;
   } else if (requested < 0 && !ps_overlay_page_shown(g_page_active)) {
      requested = PS_PAGE_HOME;
   }

   if (!ImGui::BeginTabBar("##pages", ImGuiTabBarFlags_NoTooltip)) {
      return;
   }

   for (int page = 0; page < PS_PAGE_COUNT; page += 1) {
      ImGuiTabItemFlags flags = page == requested ? ImGuiTabItemFlags_SetSelected : ImGuiTabItemFlags_None;

      if (ps_overlay_page_shown(page) && ImGui::BeginTabItem(kPageLabels[page], NULL, flags)) {
         g_page_active = page;
         ImGui::EndTabItem();
      }
   }

   ps_recording_tab_button();

   bool simple_view = ps_overlay_simple_view();

   if (ImGui::TabItemButton(simple_view ? "Advanced view" : "Simple view", ImGuiTabItemFlags_Trailing)) {
      ps_overlay_set_simple_view(!simple_view);
   }

   ImGui::SetItemTooltip(simple_view ? "Show ReShade's full interface: every effect, the render order, preprocessor "
                                       "definitions, and the Legacy, Statistics and Log pages."
                                     : "Show only the preset, its effects and their settings.");

   ImGui::EndTabBar();
}

// The simple view is a sidebar shell: a rail with the logo, the pages, Record and the engine's
// status, and the page beside it under its own title. The advanced view keeps ReShade's tab
// strip.
static PSShellStatus ps_overlay_shell_status(void) {
   PSFXRuntimeSummary summary = ps_fx_summary();
   PSShellEngine engine;

   engine.started = summary.started;
   engine.effects_enabled = summary.effects_enabled;
   engine.faulted = !summary.fault_notice.empty();
   engine.recording = ps_recorder_phase() != PSRecorderPhase::idle;
   engine.effect_count = summary.effect_count;
   engine.enabled_count = summary.enabled_count;
   engine.compiling_count = summary.compiling_count;
   engine.failed_count = summary.failed_count;
   engine.bypass_reason = summary.bypass_reason;

   return ps_shell_engine_status(engine);
}

static void ps_overlay_shell_rail(float rail_width, bool compact) {
   ImGuiStyle &style = ImGui::GetStyle();
   float font = ImGui::GetFontSize();
   PSShellSurface surface = ps_shell_current_surface();

   ImVec2 origin = ImGui::GetWindowPos();
   ImVec2 size = ImGui::GetWindowSize();
   ImDrawList *draw = ImGui::GetWindowDrawList();

   draw->AddRectFilled(origin, ImVec2(origin.x + rail_width, origin.y + size.y), ImGui::GetColorU32(surface.sidebar));

   if (!ps_material_active()) {
      draw->AddLine(ImVec2(origin.x + rail_width - 0.5f, origin.y), ImVec2(origin.x + rail_width - 0.5f, origin.y + size.y),
                    ImGui::GetColorU32(surface.border));
   }

   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(font * 0.6f, font * 0.8f));
   bool open = ImGui::BeginChild("##rail", ImVec2(rail_width, 0.0f), ImGuiChildFlags_AlwaysUseWindowPadding,
                                 ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
   ImGui::PopStyleVar();

   if (open) {
      ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing, ImVec2(style.ItemSpacing.x, font * 0.25f));

      ps_shell_brand(compact);
      ImGui::Dummy(ImVec2(0.0f, font * 0.8f));

      struct NavEntry {
         int page;
         const char *id;
         const char *label;
         PSShellIcon icon;
      };

      static const NavEntry kNav[] = {
         {PS_PAGE_HOME, "##nav_home", "Home", PSShellIcon::home},
         {PS_PAGE_LEGACY, "##nav_legacy", "Legacy", PSShellIcon::legacy},
         {PS_PAGE_SETTINGS, "##nav_settings", "Settings", PSShellIcon::settings},
         {PS_PAGE_STATISTICS, "##nav_statistics", "Statistics", PSShellIcon::statistics},
         {PS_PAGE_LOG, "##nav_log", "Log", PSShellIcon::log},
         {PS_PAGE_ABOUT, "##nav_about", "About", PSShellIcon::about},
      };

      ImVec2 nav_start = ps_walkthrough_mark_start();

      for (const NavEntry &entry : kNav) {
         if (!ps_overlay_page_shown(entry.page)) {
            continue;
         }

         bool selected = g_page_active == entry.page;

         if (ps_shell_nav_button(entry.id, entry.label, entry.icon, selected, compact)) {
            g_page_request = entry.page;
         }

         if (compact) {
            ImGui::SetItemTooltip("%s", entry.label);
         }
      }

      ps_recording_nav_button(compact);
      ps_walkthrough_mark("rail_nav", nav_start);

      float chip_height = ps_shell_status_chip_height(compact);
      float foot_height = chip_height + ImGui::GetFrameHeight() + style.ItemSpacing.y * 2.0f;
      float gap = ImGui::GetContentRegionAvail().y - foot_height;

      if (gap > 0.0f) {
         ImGui::Dummy(ImVec2(0.0f, gap));
      }

      ps_shell_status_chip(ps_overlay_shell_status(), compact);
      ps_walkthrough_mark_item("status");

      bool in_simple_view = ps_overlay_simple_view();
      const char *switch_label = in_simple_view ? (compact ? "Adv." : "Advanced view") : (compact ? "Simple" : "Simple view");

      if (ps_md_button(switch_label, ImVec2(-FLT_MIN, 0.0f))) {
         ps_overlay_set_simple_view(!in_simple_view);
      }

      ps_walkthrough_mark_item("advanced");

      ImGui::SetItemTooltip(in_simple_view ? "Show ReShade's full interface: every effect, the render order, preprocessor "
                                             "definitions, and the Legacy, Statistics and Log pages."
                                           : "Show only the preset, its effects and their settings.");

      ImGui::PopStyleVar();
   }

   ImGui::EndChild();
}

static void ps_overlay_shell_header(int page) {
   if (page == PS_PAGE_HOME) {
      ps_shell_header("Home", "Your effect chain: switch effects on and change their settings.");
   } else if (page == PS_PAGE_LEGACY) {
      ps_shell_header("Legacy", "PrismShade's built-in Metal effects.");
   } else if (page == PS_PAGE_SETTINGS) {
      ps_shell_header("Settings", "How the overlay looks and behaves, and how recordings are made.");
   } else if (page == PS_PAGE_STATISTICS) {
      ps_shell_header("Statistics", "Frame times, effect costs and the state of the machine.");
   } else if (page == PS_PAGE_LOG) {
      ps_shell_header("Log", "What the runtime reported this session.");
   } else {
      ps_shell_header("About", "Version, credits and licences.");
   }
}

static void ps_overlay_shell_content(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();
   float font = ImGui::GetFontSize();

   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(font * 1.0f, font * 0.9f));
   bool open = ImGui::BeginChild("##content", ImVec2(0.0f, 0.0f), ImGuiChildFlags_AlwaysUseWindowPadding,
                                 ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
   ImGui::PopStyleVar();

   if (open) {
      ps_overlay_shell_header(g_page_active);

      bool page_scrolls_itself = g_page_active == PS_PAGE_HOME || g_page_active == PS_PAGE_LEGACY;
      ImGuiWindowFlags page_flags = page_scrolls_itself
         ? ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse
         : ImGuiWindowFlags_None;

      float attribution = ps_attribution_height(ImGui::GetContentRegionAvail().x);

      if (ImGui::BeginChild("##page", ImVec2(0.0f, -attribution), ImGuiChildFlags_None, page_flags)) {
         if (g_page_active == PS_PAGE_SETTINGS) {
            PSShellLookChange look = ps_shell_look_card(prefs);

            if (look.apply) {
               ps_overlay_prefs_changed();
            }

            if (look.save) {
               ps_overlay_prefs_save();
            }

            ImGui::Spacing();
            ImGui::PushItemWidth(ImGui::GetContentRegionAvail().x * 0.55f);
         }

         ps_overlay_draw_page(g_page_active);

         if (g_page_active == PS_PAGE_SETTINGS) {
            ImGui::PopItemWidth();
         }
      }

      ImGui::EndChild();
      ps_attribution_draw();
   }

   ImGui::EndChild();
}

static void ps_overlay_draw_shell(void) {
   int requested = g_page_request;
   g_page_request = -1;

   PSWalkthroughPage wanted_page;

   if (ps_walkthrough_wanted_page(&wanted_page)) {
      bool wants_settings = wanted_page == PSWalkthroughPage::settings;
      bool wants_about = wanted_page == PSWalkthroughPage::about;

      requested = wants_settings ? PS_PAGE_SETTINGS : (wants_about ? PS_PAGE_ABOUT : PS_PAGE_HOME);
   }

   if (requested >= 0) {
      g_page_active = ps_overlay_page_shown(requested) ? requested : PS_PAGE_HOME;
   } else if (!ps_overlay_page_shown(g_page_active)) {
      g_page_active = PS_PAGE_HOME;
   }

   float window_width = ImGui::GetWindowWidth();
   bool compact = window_width < ps_shell_compact_below();
   float rail_width = ps_shell_rail_width(window_width);

   ps_overlay_shell_rail(rail_width, compact);
   ImGui::SameLine(0.0f, 0.0f);
   ps_overlay_shell_content();
}

static void ps_overlay_draw_window(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();
   ImGuiViewport *viewport = ImGui::GetMainViewport();

   ps_overlay_start_walkthrough_if_due(prefs);

   // The Material style draws both views in the rail shell; the others keep ReShade's tab strip for the
   // advanced view.
   bool shell = ps_overlay_simple_view() || ps_material_active();
   std::optional<PSShellStyleScope> shell_style;

   if (shell) {
      shell_style.emplace(*prefs);
   }

   // The shell's rail takes room, so its window starts wider than ReShade's dock.
   float default_width = viewport->WorkSize.x * 0.35f;

   if (shell) {
      default_width = fmaxf(default_width, ImGui::GetFontSize() * 38.0f);
   }

   float width = prefs->overlay_width > 0.0f ? prefs->overlay_width : default_width;
   float minimum_width = 200.0f;

   // The window stays pinned to its side at full height; only its inner edge
   // moves, as with ReShade's dock splitter.
   bool docked_right = prefs->dock_side == PS_DOCK_RIGHT;
   ImVec2 anchor = ImVec2(docked_right ? viewport->WorkPos.x + viewport->WorkSize.x : viewport->WorkPos.x,
                          viewport->WorkPos.y);

   ImGui::SetNextWindowPos(anchor, ImGuiCond_Always, ImVec2(docked_right ? 1.0f : 0.0f, 0.0f));
   ImGui::SetNextWindowSize(ImVec2(width, viewport->WorkSize.y), ImGuiCond_Appearing);
   ImGui::SetNextWindowSizeConstraints(ImVec2(minimum_width, viewport->WorkSize.y),
                                       ImVec2(viewport->WorkSize.x, viewport->WorkSize.y));

   ImGuiWindowFlags window_flags = ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoMove |
                                   ImGuiWindowFlags_NoCollapse | ImGuiWindowFlags_NoScrollbar |
                                   ImGuiWindowFlags_NoScrollWithMouse |
                                   ImGuiWindowFlags_NoSavedSettings |
                                   ImGuiWindowFlags_NoFocusOnAppearing;

   ImVec4 hidden = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);

   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(0.0f, 0.0f));
   ImGui::PushStyleColor(ImGuiCol_ResizeGrip, hidden);
   ImGui::PushStyleColor(ImGuiCol_ResizeGripHovered, hidden);
   ImGui::PushStyleColor(ImGuiCol_ResizeGripActive, hidden);

   ImGui::Begin("PrismShade###overlay", NULL, window_flags);

   ImGui::PopStyleColor(3);
   ImGui::PopStyleVar();

   ImGuiWindow *window = ImGui::GetCurrentWindow();
   ImVec2 window_max = ImVec2(window->Pos.x + window->Size.x, window->Pos.y + window->Size.y);

   ps_background_draw(window->DrawList, window->Pos, window_max, prefs->background_fit, prefs->background_opacity);

   ps_overlay_scale_with_wheel();
   ps_overlay_page_keys();

   if (shell) {
      ps_overlay_draw_shell();
   } else {
      ps_overlay_tab_strip();

      ImGuiWindowFlags page_flags = ImGuiWindowFlags_None;

      bool page_scrolls_itself = g_page_active == PS_PAGE_HOME || g_page_active == PS_PAGE_LEGACY;

      if (page_scrolls_itself) {
         page_flags |= ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse;
      }

      float attribution = ps_attribution_height(ImGui::GetContentRegionAvail().x);

      if (ImGui::BeginChild("##page", ImVec2(0.0f, -attribution), ImGuiChildFlags_AlwaysUseWindowPadding,
                            page_flags)) {
         ps_overlay_draw_page(g_page_active);
      }

      ImGui::EndChild();
      ps_attribution_draw();
   }

   float drawn_width = ImGui::GetWindowWidth();
   bool width_moved = fabsf(drawn_width - width) > 0.5f;

   if (width_moved) {
      prefs->overlay_width = drawn_width;
      g_width_save_pending = true;
   }

   if (g_width_save_pending && !ImGui::IsMouseDown(ImGuiMouseButton_Left)) {
      g_width_save_pending = false;
      ps_overlay_prefs_save();
   }

   ImVec2 panel_position = ImGui::GetWindowPos();
   ImVec2 panel_size = ImGui::GetWindowSize();

   ImGui::End();

   ps_overlay_draw_walkthrough(prefs, panel_position, panel_size, shell);
}

static bool osd_item_shown(int state) {
   bool overlay_open = g_overlay_visible;

   return state == PS_OSD_ALWAYS || (state == PS_OSD_WITH_OVERLAY && overlay_open);
}

static void osd_line(const char *text, bool align_right, float content_width) {
   if (align_right) {
      float text_width = ImGui::CalcTextSize(text).x;

      ImGui::SetCursorPosX(content_width - text_width + ImGui::GetStyle().ItemSpacing.x);
   }

   ImGui::TextUnformatted(text);
}

// Translated from ReShade's OSD window: plain text in a corner with no
// background, taking no input.
// Copyright (C) 2014 Patrick Mours. SPDX-License-Identifier: BSD-3-Clause.
static void ps_overlay_draw_osd(void) {
   PSOverlayPrefs *prefs = ps_overlay_prefs();

   bool show_clock = osd_item_shown(prefs->show_clock);
   bool show_fps = osd_item_shown(prefs->show_fps);
   bool show_frametime = osd_item_shown(prefs->show_frametime);
   bool show_preset_name = osd_item_shown(prefs->show_preset_name);

   bool shows_anything = show_clock || show_fps || show_frametime || show_preset_name;

   if (!shows_anything) {
      return;
   }

   ImGuiViewport *viewport = ImGui::GetMainViewport();
   bool is_right = prefs->osd_position % 2 == 1;
   bool is_bottom = prefs->osd_position > 1;
   bool was_dragged = prefs->osd_card_x >= 0.0f && prefs->osd_card_y >= 0.0f;

   // A card of its own that can be dragged anywhere while the menu is open, which is when the
   // mouse is the overlay's; it stays where it was left, saved with the overlay's settings.
   bool can_drag = g_overlay_visible;

   if (was_dragged) {
      ImVec2 position = ImVec2(viewport->WorkPos.x + prefs->osd_card_x * viewport->WorkSize.x,
                               viewport->WorkPos.y + prefs->osd_card_y * viewport->WorkSize.y);

      ImGui::SetNextWindowPos(position, can_drag ? ImGuiCond_Appearing : ImGuiCond_Always);
      is_right = false;
   } else {
      ImVec2 position = ImVec2(is_right ? viewport->WorkPos.x + viewport->WorkSize.x - 8.0f
                                        : viewport->WorkPos.x + 8.0f,
                               is_bottom ? viewport->WorkPos.y + viewport->WorkSize.y - 8.0f
                                         : viewport->WorkPos.y + 8.0f);
      ImVec2 pivot = ImVec2(is_right ? 1.0f : 0.0f, is_bottom ? 1.0f : 0.0f);

      ImGui::SetNextWindowPos(position, can_drag ? ImGuiCond_Appearing : ImGuiCond_Always, pivot);
   }

   const float *color = prefs->osd_text_color;
   ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(color[0], color[1], color[2], color[3]));
   ImGui::PushStyleColor(ImGuiCol_WindowBg, ImVec4(0.06f, 0.07f, 0.10f, 0.72f));
   ImGui::PushStyleColor(ImGuiCol_Border, ImVec4(1.0f, 1.0f, 1.0f, 0.10f));
   ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 10.0f);
   ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0f);
   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(12.0f, 8.0f));

   ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoNav |
                            ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoFocusOnAppearing |
                            ImGuiWindowFlags_AlwaysAutoResize;

   if (!can_drag) {
      flags |= ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoInputs;
   }

   ImGui::Begin("OSD", NULL, flags);

   if (can_drag && ImGui::IsWindowHovered() && ImGui::IsMouseDragging(ImGuiMouseButton_Left)) {
      ImGui::SetTooltip("Drag to move");
   }

   bool moved_by_drag = can_drag && ImGui::IsWindowFocused() && ImGui::IsMouseReleased(ImGuiMouseButton_Left);

   if (moved_by_drag) {
      ImVec2 at = ImGui::GetWindowPos();
      float x = (at.x - viewport->WorkPos.x) / fmaxf(viewport->WorkSize.x, 1.0f);
      float y = (at.y - viewport->WorkPos.y) / fmaxf(viewport->WorkSize.y, 1.0f);
      bool changed = fabsf(x - prefs->osd_card_x) > 0.001f || fabsf(y - prefs->osd_card_y) > 0.001f;

      if (changed) {
         prefs->osd_card_x = fminf(fmaxf(x, 0.0f), 0.98f);
         prefs->osd_card_y = fminf(fmaxf(y, 0.0f), 0.98f);
         ps_overlay_prefs_save();
      }
   }
   if (g_osd_font != NULL) {
      ImGui::PushFont(g_osd_font);
   }

   float content_width = ImGui::GetContentRegionAvail().x;
   char text[64];

   double mean_ms = 0.0;
   double worst_ms = 0.0;

   interval_stats(&mean_ms, &worst_ms);

   if (show_clock) {
      time_t now = time(NULL);
      struct tm local;
      localtime_r(&now, &local);

      if (prefs->clock_format == PS_CLOCK_DATE_TIME) {
         snprintf(text, sizeof(text), "%04d-%02d-%02d %02d:%02d:%02d", local.tm_year + 1900, local.tm_mon + 1,
                  local.tm_mday, local.tm_hour, local.tm_min, local.tm_sec);
      } else if (prefs->clock_format == PS_CLOCK_HOURS_MINUTES_SECONDS) {
         snprintf(text, sizeof(text), "%02d:%02d:%02d", local.tm_hour, local.tm_min, local.tm_sec);
      } else {
         snprintf(text, sizeof(text), "%02d:%02d", local.tm_hour, local.tm_min);
      }

      osd_line(text, is_right, content_width);
   }

   if (show_fps) {
      double game_fps = mean_ms > 0.0 ? 1000.0 / mean_ms : 0.0;
      double shown_fps = ps_framegen_shown_per_second();

      // While frame generation adds frames, the screen shows more than the game draws.
      if (shown_fps > game_fps + 0.5) {
         snprintf(text, sizeof(text), "%.0f FPS (game %.0f)", shown_fps, game_fps);
      } else {
         snprintf(text, sizeof(text), "%.0f FPS", game_fps);
      }
      osd_line(text, is_right, content_width);
   }

   if (show_frametime) {
      snprintf(text, sizeof(text), "%5.2f ms frame time", mean_ms);
      osd_line(text, is_right, content_width);
      snprintf(text, sizeof(text), "%5.2f ms slowest", worst_ms);
      osd_line(text, is_right, content_width);
   }

   std::string frame_generation = (show_fps || show_frametime) ? ps_frame_gen_present_status() : std::string();

   if (!frame_generation.empty()) {
      osd_line(("Frame generation: " + frame_generation).c_str(), is_right, content_width);
   }

   if (show_preset_name) {
      osd_line(ps_home_page_preset_name(), is_right, content_width);
   }

   // Forces a minimum window width, as ReShade does, so right-aligned lines
   // do not jitter as their text changes.
   ImGui::Dummy(ImVec2(200.0f, 0.0f));

   if (g_osd_font != NULL) {
      ImGui::PopFont();
   }

   ImGui::End();
   ImGui::PopStyleVar(3);
   ImGui::PopStyleColor(3);
}

static size_t g_loading_remaining = 0;
static size_t g_loading_total = 0;

// ReShade's loading banner: while effects compile, a line and a progress bar
// at the top of the screen, whether or not the overlay is open. Centred, so
// it stays clear of the docked overlay and the OSD corners.
static void ps_overlay_draw_loading(void) {
   if (g_loading_remaining == 0 || g_loading_total == 0) {
      return;
   }

   ImGuiViewport *viewport = ImGui::GetMainViewport();
   float font_size = ImGui::GetFontSize();
   float width = 22.0f * font_size;

   ImGui::SetNextWindowPos(ImVec2(viewport->WorkPos.x + viewport->WorkSize.x * 0.5f, viewport->WorkPos.y + 8.0f),
                           ImGuiCond_Always, ImVec2(0.5f, 0.0f));
   ImGui::SetNextWindowSize(ImVec2(width, 0.0f), ImGuiCond_Always);
   ImGui::SetNextWindowBgAlpha(0.85f);

   ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoNav |
                            ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoInputs |
                            ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoFocusOnAppearing |
                            ImGuiWindowFlags_AlwaysAutoResize;

   ImGui::Begin("##loading", NULL, flags);

   size_t done = g_loading_total - g_loading_remaining;
   char count[64];
   snprintf(count, sizeof(count), "%zu of %zu", done, g_loading_total);

   ImGui::TextUnformatted("Compiling effects");
   ImGui::SameLine(ImGui::GetContentRegionMax().x - ImGui::CalcTextSize(count).x);
   ImGui::TextDisabled("%s", count);

   float fraction = static_cast<float>(done) / static_cast<float>(g_loading_total);
   ImGui::PushStyleColor(ImGuiCol_PlotHistogram, ps_theme_palette().accent);
   ImGui::ProgressBar(fraction, ImVec2(-FLT_MIN, 0.35f * font_size), "");
   ImGui::PopStyleColor();

   ImGui::End();
}

static void ps_overlay_draw(void) {
   ps_overlay_read_launch_probes();

   if (g_overlay_visible) {
      ps_overlay_draw_window();
   }

   ps_overlay_draw_osd();
   ps_overlay_draw_loading();
   ps_recording_draw_indicator(g_overlay_visible);
}

// Roblox's true frame cadence, sampled at every present regardless of whether
// the overlay draws. Stats reset whenever visibility flips, so the two states
// are never averaged together.
static void ps_overlay_track_present(void) {
   double now = ps_overlay_now_ms();

   bool visibility_flipped = g_present_was_visible != g_overlay_visible;
   bool has_previous = g_present_last > 0.0;

   if (visibility_flipped) {
      g_present_total = 0.0;
      g_present_worst = 0.0;
      g_present_count = 0;
      g_interval_cursor = 0;
      g_interval_filled = 0;
      g_present_was_visible = g_overlay_visible;
      g_present_last = now;

      return;
   }

   if (has_previous) {
      double interval = now - g_present_last;

      g_present_total += interval;
      g_present_count += 1;
      g_present_frames += 1;

      if (interval > g_present_worst) {
         g_present_worst = interval;
      }

      g_interval_history[g_interval_cursor] = (float)interval;
      g_interval_cursor = (g_interval_cursor + 1) % PS_HISTORY;

      if (g_interval_filled < PS_HISTORY) {
         g_interval_filled += 1;
      }

      double vsync_target = 1000.0 / (double)ps_overlay_refresh_hz();
      bool overran_vsync = interval > vsync_target * 1.5;

      if (overran_vsync) {
         g_present_missed += 1;
      }
   }

   g_present_last = now;

   bool should_report = g_present_count > 0 && g_present_count % 300 == 0;

   if (!should_report) {
      return;
   }

   double mean = g_present_total / (double)g_present_count;

   char line[192];
   snprintf(line, sizeof(line), "FRAME ui=%s mean=%.3fms fps=%.1f worst=%.3fms n=%llu",
            g_overlay_visible ? "on " : "off", mean, 1000.0 / mean,
            g_present_worst, g_present_count);
   ps_diag_write("/tmp/prismshade_fps.txt", line);

   g_present_total = 0.0;
   g_present_worst = 0.0;
   g_present_count = 0;
}

// Every present, including those without the overlay, hands ReShade effects
// the keyboard and mouse: technique toggle keys and the key and mouse sources.
static void publish_fx_input(void) {
   PSInputFXState state;
   ps_input_take_fx_state(&state);

   PSFXFrameInputs inputs;
   memcpy(inputs.key_down, state.key_down, sizeof(inputs.key_down));
   memcpy(inputs.key_pressed, state.key_pressed, sizeof(inputs.key_pressed));
   memcpy(inputs.mouse_down, state.mouse_down, sizeof(inputs.mouse_down));
   memcpy(inputs.mouse_pressed, state.mouse_pressed, sizeof(inputs.mouse_pressed));
   inputs.mouse_x = state.mouse_x;
   inputs.mouse_y = state.mouse_y;
   inputs.mouse_delta_x = state.mouse_delta_x;
   inputs.mouse_delta_y = state.mouse_delta_y;
   inputs.mouse_wheel_delta = state.mouse_wheel_delta;

   ps_fx_set_input(inputs);
}

int ps_overlay_encode(void *drawable_ref) {
   ps_overlay_track_present();
   ps_fx_start_if_requested();
   publish_fx_input();

   bool loading = ps_fx_loading_progress(&g_loading_remaining, &g_loading_total);

   PSOverlayPrefs *prefs = ps_overlay_prefs();

   // Key bindings and preset keys work whether or not the overlay is drawn.
   if (!g_applied_once || prefs->revision != g_applied_revision) {
      ps_overlay_publish_bindings(prefs);
      g_applied_once = true;
   }

   ps_overlay_apply_key_requests(prefs);

   int preset_step = ps_input_take_preset_step();

   if (preset_step != 0) {
      ps_home_page_step_preset(preset_step);
   }

   // Hidden with no always-on OSD item is the common case, so it returns
   // before any ImGui work.
   bool osd_always = ps_overlay_prefs_osd_always();
   bool recording_shown = ps_recording_track();
   bool should_draw = g_overlay_visible || osd_always || loading || recording_shown;

   g_overlay_drew_last = false;

   if (!should_draw || drawable_ref == NULL) {
      return 0;
   }

   id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)drawable_ref;
   id<MTLTexture> texture = drawable.texture;

   if (texture == nil) {
      return 0;
   }

   CAMetalLayer *layer = drawable.layer;
   if (layer != nil) {
      g_overlay_scale = (float)layer.contentsScale;
   }

   ps_overlay_init(texture.device, g_overlay_scale);

   bool scale_moved = g_overlay_scale > 0.0f && fabsf(g_overlay_scale - g_atlas_scale) > 0.01f;
   bool prefs_changed = prefs->revision != g_applied_revision;

   if (scale_moved || prefs_changed) {
      g_applied_revision = prefs->revision;
      ps_overlay_build_fonts_and_style(texture.device, g_overlay_scale, true);
   }

   id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)ps_hooking_render_queue();

   if (queue == nil) {
      static bool logged_missing_queue = false;

      if (!logged_missing_queue) {
         ps_diag_write("/tmp/prismshade_ui.txt", "overlay skipped before Roblox queue capture");
         logged_missing_queue = true;
      }

      return 0;
   }

   if (g_overlay_visible) {
      ps_background_request((__bridge void *)texture.device, prefs->background_image);
   }

   g_drawable_width = (unsigned long)texture.width;
   g_drawable_height = (unsigned long)texture.height;
   g_pixel_format = (unsigned long)texture.pixelFormat;
   g_device_allocated_mb = (double)texture.device.currentAllocatedSize / (1024.0 * 1024.0);
   g_device_working_set_mb = (double)texture.device.recommendedMaxWorkingSetSize / (1024.0 * 1024.0);

   if (g_device_name[0] == '\0') {
      snprintf(g_device_name, sizeof(g_device_name), "%s", texture.device.name.UTF8String);
   }

   MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
   descriptor.colorAttachments[0].texture = texture;
   descriptor.colorAttachments[0].loadAction = MTLLoadActionLoad;
   descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

   ImGuiIO &io = ImGui::GetIO();
   float scale = g_overlay_scale > 0.0f ? g_overlay_scale : 1.0f;

   io.DisplaySize = ImVec2((float)texture.width / scale, (float)texture.height / scale);
   io.DisplayFramebufferScale = ImVec2(scale, scale);

   double now = CACurrentMediaTime();
   bool has_previous_frame = g_overlay_last_time > 0.0;
   double elapsed = has_previous_frame ? now - g_overlay_last_time : 1.0 / 60.0;
   g_overlay_last_time = now;

   // The clock keeps running while the overlay is hidden, so the first frame
   // after an F8 re-show would otherwise report a multi-second delta that stalls
   // every ImGui timer and animation for a frame.
   if (elapsed > 0.1 || elapsed <= 0.0) {
      elapsed = 1.0 / 60.0;
   }

   io.DeltaTime = (float)elapsed;

   double mark_drain = ps_overlay_now_ms();

   ps_input_drain();
   ps_overlay_sweep_mouse();
   ps_overlay_click_probe();

   double mark_frame = ps_overlay_now_ms();

   ImGui_ImplMetal_NewFrame(descriptor);
   ImGui::NewFrame();
   ps_overlay_report_id_conflict();

   ps_overlay_draw();

   ImGui::Render();

   // Both pages are asked every frame so each clears its own request.
   bool settings_capture = ps_settings_page_take_key_capture();
   bool home_capture = ps_home_page_take_key_capture();
   bool capturing_key = g_overlay_visible && (settings_capture || home_capture);

   ps_input_set_key_capture(capturing_key ? 1 : 0);

   bool captures_mouse = g_overlay_visible && io.WantCaptureMouse;
   bool captures_keyboard = g_overlay_visible && io.WantCaptureKeyboard;
   bool captures_text = g_overlay_visible && io.WantTextInput;

   ps_input_publish_capture(captures_mouse ? 1 : 0, captures_keyboard ? 1 : 0, captures_text ? 1 : 0);

   double mark_encode = ps_overlay_now_ms();

   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
   ps_hooking_mark_overlay_command_buffer((__bridge void *)command_buffer);

   id<MTLRenderCommandEncoder> encoder =
      [command_buffer renderCommandEncoderWithDescriptor:descriptor];

   ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), command_buffer, encoder);

   [encoder endEncoding];

   [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      double gpu_ms = (finished.GPUEndTime - finished.GPUStartTime) * 1000.0;

      g_cost_gpu += gpu_ms;
      g_gpu_samples += 1;
   }];

   double mark_wait = ps_overlay_now_ms();

   [command_buffer commit];

   double mark_end = ps_overlay_now_ms();

   g_cost_drain += mark_frame - mark_drain;
   g_cost_frame += mark_encode - mark_frame;
   g_cost_encode += mark_wait - mark_encode;
   g_cost_wait += mark_end - mark_wait;

   g_overlay_frames += 1;
   g_overlay_drew_last = true;
   g_overlay_drew_width = texture.width;
   g_overlay_drew_height = texture.height;
   g_overlay_drew_format = texture.pixelFormat;

   bool is_milestone = g_overlay_frames % 300 == 0;

   if (is_milestone) {
      double samples = 300.0;

      char line[192];
      snprintf(line, sizeof(line),
               "OVERLAY #%llu cpu drain=%.3f frame=%.3f encode=%.3f wait=%.3f total=%.3f | gpu=%.3f ms",
               g_overlay_frames,
               g_cost_drain / samples, g_cost_frame / samples,
               g_cost_encode / samples, g_cost_wait / samples,
               (g_cost_drain + g_cost_frame + g_cost_encode + g_cost_wait) / samples,
               g_gpu_samples > 0 ? g_cost_gpu / (double)g_gpu_samples : 0.0);

      g_cost_gpu = 0.0;
      g_gpu_samples = 0;
      ps_diag_write("/tmp/prismshade_ui.txt", line);

      g_cost_drain = 0.0;
      g_cost_frame = 0.0;
      g_cost_encode = 0.0;
      g_cost_wait = 0.0;
   }

   return 1;
}

int ps_overlay_encode_again(void *texture_ref) {
   id<MTLTexture> texture = (__bridge id<MTLTexture>)texture_ref;
   id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)ps_hooking_render_queue();
   ImDrawData *draw_data = ImGui::GetCurrentContext() != nullptr ? ImGui::GetDrawData() : nullptr;
   bool same_target = texture != nil && texture.width == g_overlay_drew_width
      && texture.height == g_overlay_drew_height && texture.pixelFormat == g_overlay_drew_format;

   if (!g_overlay_drew_last || !same_target || queue == nil || draw_data == nullptr) {
      return 0;
   }

   MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
   descriptor.colorAttachments[0].texture = texture;
   descriptor.colorAttachments[0].loadAction = MTLLoadActionLoad;
   descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

   id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
   ps_hooking_mark_overlay_command_buffer((__bridge void *)command_buffer);

   id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:descriptor];

   ImGui_ImplMetal_RenderDrawData(draw_data, command_buffer, encoder);
   [encoder endEncoding];
   [command_buffer commit];

   return 1;
}

void ps_overlay_set_visible(int visible) {
   g_overlay_visible = visible != 0;
   ps_fx_set_overlay_open(visible != 0);

   if (!visible) {
      ps_input_publish_capture(0, 0, 0);
      ps_input_set_key_capture(0);
      ps_input_release_held();
   }
}

int ps_overlay_is_visible(void) {
   return g_overlay_visible ? 1 : 0;
}
