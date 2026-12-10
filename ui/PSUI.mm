#import <Cocoa/Cocoa.h>

#include <stdlib.h>

#include "PSDiagnostics.h"
#include "PSIcon.h"
#include "PSInput.h"
#include "PSOverlay.h"

extern "C" void psui_bootstrap(void) {
   static dispatch_once_t bootstrap_once;

   dispatch_once(&bootstrap_once, ^{
      dispatch_async(dispatch_get_main_queue(), ^{
         ps_input_install();

         // Debug probe: PS_OVERLAY_VISIBLE=1 brings the overlay up at launch so
         // its encode path can be verified without a live F8 press.
         const char *start_visible = getenv("PS_OVERLAY_VISIBLE");
         if (start_visible != NULL && start_visible[0] == '1') {
            ps_overlay_set_visible(1);
         }

         ps_diag_write("/tmp/prismshade_ui.txt", "ui bootstrap");
         ps_icon_apply_rainbow();
      });
   });
}
