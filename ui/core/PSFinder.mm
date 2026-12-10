#import <Cocoa/Cocoa.h>

#include "PSFinder.h"

#include <stdio.h>

#include "PSConfig.h"
#include "PSDiagnostics.h"

// The configs directory is <support>/PrismShade/configs, so its parent is the
// base folder that also holds luts/ and interface.ini.
const char *ps_finder_base_directory(void) {
   static char cached[512] = "";

   if (cached[0] == '\0') {
      NSString *configs = [NSString stringWithUTF8String:ps_config_directory()];

      snprintf(cached, sizeof(cached), "%s", configs.stringByDeletingLastPathComponent.UTF8String);
   }

   return cached;
}

// The session logs are in its Sessions folder and the global log is beside it.
const char *ps_finder_log_directory(void) {
   static char cached[512] = "";

   if (cached[0] == '\0') {
      NSString *global = [NSString stringWithUTF8String:ps_diag_global_log_path()];

      snprintf(cached, sizeof(cached), "%s", global.stringByDeletingLastPathComponent.UTF8String);
   }

   return cached;
}

void ps_finder_open_directory(const char *path) {
   if (path == NULL || path[0] == '\0') {
      return;
   }

   NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path] isDirectory:YES];

   dispatch_async(dispatch_get_main_queue(), ^{
      [[NSWorkspace sharedWorkspace] openURL:url];
   });
}

void ps_finder_reveal_file(const char *path) {
   if (path == NULL || path[0] == '\0') {
      return;
   }

   NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path] isDirectory:NO];

   dispatch_async(dispatch_get_main_queue(), ^{
      [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
   });
}
