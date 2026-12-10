# Local changes to the vendored Dear ImGui

Upstream: `https://github.com/ocornut/imgui`, release `1.91.5`.

## imstb_truetype.h

ImGui rasterizes fonts with stb_truetype 1.26, which reads font files without checking
lengths. The overlay accepts fonts from its fonts folder, so `ui/core/MSFontCheck.cpp`
checks every structure stb_truetype reads in a TrueType font before ImGui sees the file.
Five edits, each marked `PrismShade:`, cover what a check before parsing cannot: the
charstring interpreter that draws the PostScript outlines of CFF OpenType fonts, and two
upstream bugs that macOS's own fonts reach. Fonts that loaded correctly load and draw the
same.

1. The CFF buffer is as long as the table directory records for the `CFF ` table instead
   of 512 MB (upstream's own `@TODO`), and a font whose `CFF ` table has no length is
   refused. Every CFF read was already checked against that buffer, so none now leaves
   the table.
2. A charstring stops after 16384 operators and operands, counting subroutine calls.
   Subroutines nest ten deep and can each call others many times, so a small glyph could
   run for hours.
3. Coordinates computed from a font, a compound glyph's moved and scaled parts and a
   charstring's sums of operands, are clamped to the 16-bit range vertices are stored in
   before they are converted. Before, converting one outside the range was undefined
   behavior, and a CFF glyph's box could disagree with its outline.
4. A TrueType contour that starts off the curve on the glyph's last point starts at that
   point. Upstream read the point after it, one vertex past the allocation. Times
   (`Times.ttc`, glyph 38) and Zapf Dingbats (glyph 3) end glyphs with such a contour.
5. A glyph whose box is inside out gets an empty bitmap, as a space does. Upstream gave
   it a bitmap of negative size, which reaches the rectangle packer and the rasterizer.
   Plantagenet Cherokee marks compound glyphs with the box `32767, 32767, -32767, -32767`.

`imstb_truetype.h` SHA-256 before these changes:
`87f08919ae8e7223451d0e9d06b62829075d3e920c9e6ad436db9d7e7427ffce`
