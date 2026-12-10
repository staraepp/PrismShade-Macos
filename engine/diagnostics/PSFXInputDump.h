#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Verification aid, inert unless PS_FX_INPUT_DUMP=1 is set at launch. While it is on, creating
// /tmp/prismshade_fx_dump_request makes the next present that runs effects write the exact image
// and depth those effects read into /tmp/prismshade_fxinput as <name>.color.rgba8,
// <name>.depth.f32 and <name>.json. The request file may hold a name (letters, digits, dash and
// underscore); without one the present index names the dump. The folder is read by
// the reference renderer, so the same real Roblox frame can go through PrismShade again. The result is logged in /tmp/prismshade_fxinput.txt.

// Whether a dump is switched on, not already being written, and requested. Cheap when the switch
// is off, so the caller asks it before gathering anything for the dump.
bool ps_fx_input_dump_pending(void);

// Saves the color and depth of this present when a dump is pending. Does nothing otherwise.
void ps_fx_input_dump_encode(void *queue_ref, void *color_ref, void *depth_ref, uint64_t present_index,
                             float depth_near, float depth_far);

#ifdef __cplusplus
}
#endif
