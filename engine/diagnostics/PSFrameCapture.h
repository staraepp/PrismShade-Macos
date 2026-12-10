#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Verification aid, inert unless PS_FRAME_CAPTURE=1 is set at launch. While it
// is on, creating /tmp/prismshade_capture_request makes the next presented
// frame, after Roblox's composite and before the overlay, land in
// /tmp/prismshade_frame.png. It reads PrismShade's own drawable, so it needs no
// screen-recording permission.
void ps_frame_capture_encode(void *drawable_ref, void *queue_ref);

#ifdef __cplusplus
}
#endif
