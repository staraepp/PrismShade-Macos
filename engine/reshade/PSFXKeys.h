#pragma once

#include <cstdint>

// The Windows virtual-key code of a macOS virtual key code, or 0 when the key
// has none. ReShade stores technique toggle keys and "key" uniform sources as
// Windows codes, so presets written on Windows bind the same physical keys.
// Modifier keys map to their left or right code (VK_LSHIFT and so on).
uint32_t ps_fx_virtual_key_from_mac(uint16_t mac_key_code);
