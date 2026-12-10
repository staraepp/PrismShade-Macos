#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// In-frame Dear ImGui overlay. Encoded onto the drawable from the
// -[CAMetalDrawable present] hook, after Roblox has composited, so the panel
// sits above the game and its own UI. The pass carries a single colour
// attachment with no depth, so it can never re-match the scene signature.
// Returns 1 when it committed a command buffer for this present, which the
// present must then wait for, and 0 when it drew nothing.
int ps_overlay_encode(void *drawable_ref);

// Draws what the last ps_overlay_encode drew onto another texture of the same size and format,
// such as frame generation's images of the same frame, so the overlay shows on every image that
// reaches the screen. Returns 1 when it committed a command buffer, and 0 when the last encode
// drew nothing.
int ps_overlay_encode_again(void *texture_ref);

void ps_overlay_set_visible(int visible);
int ps_overlay_is_visible(void);

#ifdef __cplusplus
}
#endif
