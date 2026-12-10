#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "PSRuntime.h"
#include "PSBuildInfo.h"
#include "PSDiagnostics.h"
#include "PSHooking.h"
#include "PSConfig.h"
#include "PSFXRuntime.h"
#include "PSGameProfile.h"
#include "PSGeometryCapture.h"
#include "PSLut.h"
#include "PSParams.h"
#include "PSUI.h"

static int start_runtime(const char *loader_name) {
   // Roblox's crash handler inherits the insertion and would add a second, empty journal to
   // every Play.
   const char *process_name = getprogname();
   bool is_crash_handler = strstr(process_name, "CrashHandler") != NULL;

   if (!is_crash_handler) {
      ps_diag_begin_session(process_name);
   }

   char banner[256];
   snprintf(
      banner,
      sizeof(banner),
      "PrismShade %s revision=%s profile=%s loaded pid=%d loader=%s",
      PS_BUILD_VERSION,
      PS_BUILD_REVISION,
      PS_BUILD_PROFILE,
      getpid(),
      loader_name
   );
   ps_diag_write("/tmp/prismshade_scene.txt", banner);

   const PSGameProfile *profile = ps_game_profile_active();
   char profile_line[192];
   snprintf(profile_line, sizeof(profile_line), "GAME PROFILE %s process=%s depth=%s%s", profile->name, process_name,
            profile->depth_reversed ? "reversed" : "standard", profile->depth_measured ? " (measured)" : " (not measured)");
   ps_diag_write("/tmp/prismshade_scene.txt", profile_line);
   fprintf(stderr, "[PrismShade] %s\n", banner);

   int hooked = ps_hooking_install_layer_hook();

   if (!hooked) {
      return 0;
   }

   // Frame generation and Steady effects need the game's camera, which only these hooks can read,
   // and on Roblox effects follow its measured camera by default (ADR 0068).
   bool frame_generation = ps_fx_frame_generation_saved();
   bool steady_effects = ps_fx_steady_effects_saved();
   bool is_roblox = strcmp(profile->name, "roblox") == 0;

   if (frame_generation || steady_effects || is_roblox) {
      ps_geometry_capture_request();
   }

   // Before the game builds its pipelines, since one built earlier cannot be described afterwards.
   ps_geometry_capture_install_device_hooks();

   ps_params_set_defaults();
   ps_config_apply_startup();
   // After the config, so a launch probe still holds when a startup config
   // resets the slots it was written too early to know about.
   ps_params_apply_env();
   // After the config so PS_LUT_FILE beats whatever a startup config selected.
   ps_lut_startup();
   // This runs inside the library's load-time constructor, before other
   // translation units' statics are initialized, so the FX runtime only
   // records the request and starts at the first rendered frame.
   ps_fx_runtime_request_start();

   psui_bootstrap();
   return 1;
}

int ps_runtime_start(const PSRuntimeStartInfo *start_info) {
   static dispatch_once_t start_once;
   static int running = 0;

   BOOL has_loader_name = start_info != NULL && start_info->loader_name != NULL;
   const char *loader_name = has_loader_name ? start_info->loader_name : "unknown";

   dispatch_once(&start_once, ^{
      @autoreleasepool {
         running = start_runtime(loader_name);
      }
   });

   return running;
}
