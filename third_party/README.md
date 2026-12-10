# Third-party dependencies

## Dear ImGui

- Upstream: `https://github.com/ocornut/imgui`
- Version: `1.91.5`
- Local location: `third_party/imgui/`
- License: MIT, preserved as `third_party/imgui/LICENSE.txt`
- Local patches: `imstb_truetype.h` bounds the CFF reads and charstring work of OpenType
  fonts and fixes two out-of-bounds paths macOS fonts reach, recorded in
  `third_party/imgui/PATCHES.md` and marked `PrismShade:` in the source
- `imgui.h` SHA-256: `67df3822efa2423590d4b626374844dd5d2a23eed63b5dd735c684c617035cb8`
- License SHA-256: `0ebf8feb061536bdebd7c6a365b64808ae3479048b1c44113e19037680c5f2be`

Update by downloading the exact upstream release, replacing only the vendored ImGui files,
reapplying the changes in `PATCHES.md` where upstream has not made them, recording the new
version and hashes here, then running `tools/msdev verify`. First-party
formatting and warning-fix passes must not rewrite vendored source.

## ReShade (translated overlay code)

- Upstream: `https://github.com/crosire/reshade`
- Revision studied: `7bf9de8b33bc`
- License: BSD-3-Clause, preserved as `third_party/reshade/LICENSE.md`
- License SHA-256: `237ded5b8344f820113efab1e65e91e1f159d9202c5b4856606a0590d3ffdab0`
- Use: the overlay vendors no ReShade source; it is a translation of `source/runtime_gui.cpp`
  and `source/imgui_widgets.cpp`: `ui/core/MSOverlayTheme.cpp`, `ui/widgets/MSReShadeWidgets.cpp`,
  and the pages under `ui/pages/` carry the upstream copyright notice. The About page embeds
  the license text.

## ReShade FX front end

- Upstream: `https://github.com/crosire/reshade`, `source/effect_*`
- Revision: `7bf9de8b33bc` (the revision the overlay translation studied)
- Local location: `third_party/reshadefx/`
- License: BSD-3-Clause, preserved as `third_party/reshadefx/LICENSE.md`
- Local patches: include path separators and a file name fallback in the preprocessor, and
  hardening against malformed effects found by fuzzing (switch at end of file, nesting
  limits, integer overflow in `#if` and literals, non-constant global initializers,
  Performance Mode scalar uniform arrays, empty semantics, constant casts and shifts), all
  recorded in
  `third_party/reshadefx/PATCHES.md` and marked `PrismShade:` in the source
- Upstream `effect_parser_stmt.cpp` SHA-256, before the local patches:
  `5ebfa9ed1784ad6bd3f8eaeac88e0d6308d0777ba3ad3841e720a8f7fb86cfb3`
- License SHA-256: `237ded5b8344f820113efab1e65e91e1f159d9202c5b4856606a0590d3ffdab0`
- Use: preprocessing, parsing and SPIR-V generation for ReShade FX effects.

## SPIR-V Headers

- Upstream: `https://github.com/KhronosGroup/SPIRV-Headers`
- Revision: `7845730cab6e`, the revision ReShade pins in `deps/spirv`
- Files: `spirv.hpp`, `GLSL.std.450.h` from `include/spirv/unified1`
- License: MIT-style Khronos license, preserved as `third_party/spirv-headers/LICENSE`
- Local patches: none
- `spirv.hpp` SHA-256: `43f4dcb231a8d61da50043f46e3aa04fa8b7c0ea53bb8b66c5ce70ac4ada51fe`
- License SHA-256: `9b243f6f0bf44e295ff411a0f7b7642d1d0dff7cdc42507e9f7206f439e51b5a`
- Use: only the ReShade FX code generator includes these.

## SPIRV-Cross

- Upstream: `https://github.com/KhronosGroup/SPIRV-Cross`
- Version: tag `vulkan-sdk-1.4.357.0` (`6c09849fe88c`)
- Files: the core, GLSL and MSL back ends and the headers they include
- License: Apache-2.0, preserved as `third_party/spirv-cross/LICENSE`
- Local patches: none. Output fix-ups for Metal live in `engine/reshade/MSFXCompiler.cpp`.
- `spirv_msl.cpp` SHA-256: `8cf9173411aa8cb39a655518f1d7d1d1d853afee0ba80b789f2ed49a143a56ca`
- License SHA-256: `cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30`
- Use: translating each effect entry point from SPIR-V to Metal Shading Language.

## stb image decoders

- Upstream: `https://github.com/nothings/stb` at `28d546d5eb77`, the revision ReShade
  pins in `deps/stb`; `stb_image_dds.h` from ReShade's `deps/stb_image`
- Files: `stb_image.h`, `stb_image_resize2.h`, `stb_image_dds.h`, and
  `stb_image_impl.cpp`, the single implementation unit
- License: MIT or public domain, preserved as `third_party/stb/LICENSE`;
  `stb_image_dds.h` is public domain as stated in its header
- Local patches: `stb_image_dds.h` reads uncompressed texels in the layout their DXGI
  format or bit masks declare and refuses files that end before their texels, recorded in
  `third_party/stb/PATCHES.md` and marked `PrismShade:` in the source.
- The implementation unit builds with `-fwrapv`, because malformed JPEG coefficients
  overflow signed ints in the inverse DCT, and `engine/reshade/MSFXImage.cpp` refuses DDS
  headers claiming more than 30 mipmap levels, which `stb_image_dds.h` would skip by
  shifting 32-bit sizes by 32 or more. Both were found by fuzzing under the `asan`
  profile; neither was a memory error, and every corpus texture decodes byte-identically.
- `stb_image.h` SHA-256: `594c2fe35d49488b4382dbfaec8f98366defca819d916ac95becf3e75f4200b3`
- `stb_image_resize2.h` SHA-256: `173e654634f6ccaad98f603e686ea212eec1fe8ea6d2a5e5e8056efa10ae3880`
- `stb_image_dds.h` SHA-256, before the local patches:
  `6740af5e5d6e6bda48ad25b7f5fd990e5cd2f2c0442f9ba060700171f76a2ea0`
- License SHA-256: `bebfe904b14301657e4e5d655c811d51fd31b97c455b9cc2d8600d6bac6cff63`
- Use: loading the images and `.cube` files effects name with a `source` annotation.

Vendored sources are exempt from the first-party text-ending check in
`tools/verify_repository.py`, because they stay byte-identical to upstream apart from the
recorded patches.

## Pixel Operator

- Upstream: `https://www.dafont.com/pixel-operator.font` (by Jayvee Enaguas; source
  repository `https://notabug.org/HarvettFox96/ttf-pixeloperator` was unreachable)
- Files: `PixelOperator.ttf`, `PixelOperatorMono.ttf`
- License: CC0 1.0, preserved as `third_party/pixeloperator/LICENSE.txt`
- Local patches: none
- `PixelOperator.ttf` SHA-256: `8d805274eaf227855147153182a96a86ff395ddbc7d2d378095af8831b764a3e`
- `PixelOperatorMono.ttf` SHA-256: `e171000f12d196e7a8a1a91c1a429ef3264a0ff007d5f62fa3dc44ef8df51226`
- License SHA-256: `f4e7f373b9b996950337e8d41a4a2939c2d90b7725e9baf3d5084a22717ad328`
- Use: the pixel fonts the overlay offers. `cmake/EmbedFile.cmake` compiles the files into the
  library as byte arrays under `out/`.

## Roboto

- Upstream: `https://github.com/googlefonts/roboto`, release `v2.138` (`roboto-unhinted.zip`)
- Local location: `third_party/roboto/` (`Roboto-Regular.ttf`, `Roboto-Medium.ttf`)
- License: Apache License 2.0, preserved as `third_party/roboto/LICENSE.txt`
- `Roboto-Regular.ttf` SHA-256: `f3edb8058e523f5612bfd99d0745e661568ad85e1b6217bc62f786fabae624c6`
- `Roboto-Medium.ttf` SHA-256: `b398bb9c791ddb08f1063d9c874f98e8aadb99132043b2d272a9276cf90c465a`
- Use: the overlay's Material 3 text, compiled into the library by `cmake/EmbedFile.cmake`

## Jua (pulled, not vendored)

- Upstream: `https://github.com/google/fonts`, commit `c6f97839901e4707d3792b1c50f3f92eb66b3d2f`,
  `ofl/jua/Jua-Regular.ttf` and `ofl/jua/OFL.txt`
- Nothing is stored here: the launcher downloads both files into the fonts folder
  (`launcher/src-tauri/src/overlay_fonts.rs`) and refuses anything that does not match the hashes
- License: SIL Open Font License 1.1, saved by the launcher as `Jua-OFL.txt` beside the font
- `Jua-Regular.ttf` SHA-256: `769677aef240bfc3b9965f2b50748075bff885e6c6992fc591a3fb268279f898`
- `OFL.txt` SHA-256: `44a7c6e4c5572392ae122d3b1d8c6ba6fd640a7797e675384585d947f2773e3c`
- Use: the overlay's main font. Roboto Regular is merged behind it for the glyphs it lacks, and
  the overlay draws in Roboto while Jua has not been pulled.

## Material Icons

- Upstream: `https://github.com/google/material-design-icons`, `font/MaterialIconsOutlined-Regular.otf`
  and its `.codepoints` list
- Local location: `third_party/materialicons/`
- License: Apache License 2.0, preserved as `third_party/materialicons/LICENSE.txt`
- `MaterialIconsOutlined-Regular.otf` SHA-256: `b63fa9edd75e3c20328e04ad31dcc38ce76411f3f9ea1a1ff87f49e5ba874b05`
- Use: the overlay's icons, merged into its fonts and drawn at 24 dp by the shell. Only the code
  points listed in `ui/core/MSOverlayIcons.h` are baked into the atlas. Replaces Fork Awesome,
  which ReShade's overlay used.
