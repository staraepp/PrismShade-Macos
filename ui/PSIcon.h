#pragma once

#import <Cocoa/Cocoa.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns a copy of source with its blue body swept through a rainbow
// gradient, leaving unsaturated areas (the white notch) alone. Pixels are
// recoloured in proportion to how blue they are, so antialiased edges blend
// instead of fringing. Returns nil if source cannot be rasterised.
NSImage *ps_icon_rainbow_image(NSImage *source, NSInteger size);

// Repaints this process's Dock tile with the rainbow icon, marking the running
// instance as injected. Affects the live application only; the bundle on disk
// is never touched, so an uninjected launch still shows the stock icon.
void ps_icon_apply_rainbow(void);

#ifdef __cplusplus
}
#endif
