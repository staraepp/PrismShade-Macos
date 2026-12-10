#pragma once

#include <stdbool.h>

// What the overlay wants of the input this frame. `wants_text` is a text field
// taking what is typed, which keeps the overlay's shortcut keys from firing.
void ps_input_capture_publish(bool wants_mouse, bool wants_keyboard, bool wants_text);
bool ps_input_capture_wants_mouse(void);
bool ps_input_capture_wants_keyboard(void);
bool ps_input_capture_wants_text(void);
