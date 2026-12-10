# Local changes to the vendored stb decoders

`stb_image.h` and `stb_image_resize2.h` are unchanged from `https://github.com/nothings/stb`
at `28d546d5eb77`. `stb_image_dds.h` comes from ReShade's `deps/stb_image` at revision
`7bf9de8b33bc`; the edits below are marked `PrismShade:` in the source.

`stb_image_dds.h` SHA-256 before these changes:
`6740af5e5d6e6bda48ad25b7f5fd990e5cd2f2c0442f9ba060700171f76a2ea0`

## stb_image_dds.h

1. Uncompressed texels are read in the layout their format declares and expanded to RGBA
   (`stbi__dds_texel_layout_of`, `stbi__dds_expand_texels`). A DX10 header's DXGI format
   decides the texel size and channels: RGBA8 reads four bytes in order, RG8 reads red and
   green, R8 reads red, and channels the format lacks read zero, with alpha one, as
   Direct3D samples them. A legacy header's bit masks decide the channels, each field
   scaled to eight bits, and a channel without a mask reads zero, with alpha one.
   Upstream took the texel size from the legacy bit count, which DX10 headers leave at
   zero, so DX10 RG8 and R8 files read three bytes per texel, and swapped the first and
   third bytes of every texel, so DX10 RGBA8 and red-first legacy files read blue as red.
   Layouts upstream read correctly read the same: blue-first 24-bit and 32-bit files, a
   header without masks (read as upstream read it, by bit count), and legacy files with
   luminance or only a red mask, which read grey as upstream read one-channel files.
   Texels wider than 32 bits, and masks with a gap in them, are refused; upstream passed
   such texels to `stbi__convert_format` with more than four channels.
2. Every read is checked (`stbi__dds_read_block` for compressed blocks). A file that ends
   before its header, its DX10 header, a compressed block or a face's texels is refused
   with "the file ends before its header does" or "the file ends before its texels do",
   and what was decoded is freed. Upstream ignored short reads: a header without texels
   loaded with whatever the allocation held, a cut DXT file decoded its last block from
   the one before, and a cut cubemap repeated the previous face. Mipmap levels after the
   first are skipped, never decoded, and `stbi__dds_skip` stops at the end of a memory
   buffer instead of moving past it; a file cut off within the last face's levels still
   loads, as upstream loaded it.
