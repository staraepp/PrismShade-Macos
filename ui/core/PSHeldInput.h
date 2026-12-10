#pragma once

// The ImGui keys and mouse buttons the overlay has queued down and not up again.
// While the overlay is hidden, or the game is in the background, the releases go
// elsewhere, so the overlay queues these itself; otherwise ImGui keeps repeating
// the key or dragging the slider when the overlay comes back. Plain arrays, since
// PSInput.mm includes <stdatomic.h>, which the standard containers' headers refuse.

inline constexpr int kPSHeldKeys = 1024;  // above ImGuiKey_NamedKey_END
inline constexpr int kPSHeldButtons = 5;  // ImGuiMouseButton_COUNT

struct PSHeldRelease {
   int keys[kPSHeldKeys];
   int key_count = 0;
   int buttons[kPSHeldButtons];
   int button_count = 0;
};

class PSHeldInput {
public:
   void key(int key, bool down);
   void button(int button, bool down);

   // The keys and buttons still held, which then count as released.
   void take(PSHeldRelease &release);

private:
   bool keys_[kPSHeldKeys] = {};
   bool buttons_[kPSHeldButtons] = {};
};
