#pragma once

#include <cstddef>
#include <cstdint>

// ImGui rasterizes fonts with stb_truetype, which trusts every offset, count
// and index in a font file. This checks that stb_truetype can read the first
// font of a file without leaving it, and that its setup succeeds: the table
// directory, the character map it picks, the metrics and, for TrueType
// outlines, every glyph. CFF outlines are bounded inside stb_truetype instead,
// see third_party/imgui/PATCHES.md.

struct PSFontCheck {
   bool readable = false;
   // Why the font was refused; empty when it is readable.
   char problem[96] = {};
};

PSFontCheck ps_font_check(const uint8_t *data, size_t size);
