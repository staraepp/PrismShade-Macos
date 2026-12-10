#include "PSInputCapture.h"

#include <atomic>

static std::atomic_bool g_wants_mouse = false;
static std::atomic_bool g_wants_keyboard = false;
static std::atomic_bool g_wants_text = false;

void ps_input_capture_publish(bool wants_mouse, bool wants_keyboard, bool wants_text) {
   g_wants_mouse.store(wants_mouse, std::memory_order_release);
   g_wants_keyboard.store(wants_keyboard, std::memory_order_release);
   g_wants_text.store(wants_text, std::memory_order_release);
}

bool ps_input_capture_wants_mouse(void) {
   return g_wants_mouse.load(std::memory_order_acquire);
}

bool ps_input_capture_wants_keyboard(void) {
   return g_wants_keyboard.load(std::memory_order_acquire);
}

bool ps_input_capture_wants_text(void) {
   return g_wants_text.load(std::memory_order_acquire);
}
