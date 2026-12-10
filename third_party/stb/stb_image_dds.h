/* DDS file support
   License: Public Domain (for more information, please refer to https://unlicense.org/), http://lonesock.net/soil.html
   Modified fork that adds basic DDS_HEADER_DXT10 and volume support
 */

#ifndef HEADER_STB_IMAGE_DDS_AUGMENTATION
#define HEADER_STB_IMAGE_DDS_AUGMENTATION

#ifdef __cplusplus
extern "C" {
#endif

#ifndef STBI_NO_STDIO
extern int stbi_dds_test_file(FILE *f);
#endif

extern int stbi_dds_test_memory(stbi_uc const *buffer, int len);

#ifndef STBI_NO_STDIO
extern stbi_uc *stbi_dds_load(const char *filename, int *x, int *y, int *z, int *comp, int req_comp);
extern stbi_uc *stbi_dds_load_from_file(FILE *f, int *x, int *y, int *z, int *comp, int req_comp);
#endif

extern stbi_uc *stbi_dds_load_from_memory(stbi_uc const *buffer, int len, int *x, int *y, int *z, int *comp, int req_comp);

#ifdef __cplusplus
}
#endif

#ifdef STB_IMAGE_DDS_IMPLEMENTATION

typedef struct DDS_HEADER
{
	unsigned int	 dwSize;
	unsigned int	 dwFlags;
	unsigned int	 dwHeight;
	unsigned int	 dwWidth;
	unsigned int	 dwPitchOrLinearSize;
	unsigned int	 dwDepth;
	unsigned int	 dwMipMapCount;
	unsigned int	 dwReserved1[11];

	struct DDS_PIXELFORMAT
	{
		unsigned int dwSize;
		unsigned int dwFlags;
		unsigned int dwFourCC;
		unsigned int dwRGBBitCount;
		unsigned int dwRBitMask;
		unsigned int dwGBitMask;
		unsigned int dwBBitMask;
		unsigned int dwAlphaBitMask;
	} sPixelFormat;

	struct // DDCAPS2
	{
		unsigned int dwCaps1;
		unsigned int dwCaps2;
		unsigned int dwDDSX;
		unsigned int dwReserved;
	} sCaps;

	unsigned int     dwReserved2;
} DDS_HEADER;
typedef struct DDS_HEADER_DXT10
{
	unsigned int	dxgiFormat;
	unsigned int	resourceDimension;
	unsigned int	miscFlag;
	unsigned int	arraySize;
	unsigned int	miscFlags2;
} DDS_HEADER_DXT10;

#define DDSD_CAPS					0x00000001
#define DDSD_HEIGHT					0x00000002
#define DDSD_WIDTH					0x00000004
#define DDSD_PITCH					0x00000008
#define DDSD_PIXELFORMAT			0x00001000
#define DDSD_MIPMAPCOUNT			0x00020000
#define DDSD_LINEARSIZE				0x00080000
#define DDSD_DEPTH					0x00800000

#define DDPF_ALPHAPIXELS			0x00000001
#define	DDPF_ALPHA					0x00000002
#define DDPF_FOURCC					0x00000004
#define DDPF_INDEXED                0x00000020 
#define DDPF_RGB					0x00000040
#define DDPF_YUV					0x00000200
#define DDPF_LUMINANCE				0x00020000

#define DDSCAPS_COMPLEX				0x00000008
#define DDSCAPS_TEXTURE				0x00001000
#define DDSCAPS_MIPMAP				0x00400000

#define DDSCAPS2_CUBEMAP			0x00000200
#define DDSCAPS2_CUBEMAP_POSITIVEX	0x00000400
#define DDSCAPS2_CUBEMAP_NEGATIVEX	0x00000800
#define DDSCAPS2_CUBEMAP_POSITIVEY	0x00001000
#define DDSCAPS2_CUBEMAP_NEGATIVEY	0x00002000
#define DDSCAPS2_CUBEMAP_POSITIVEZ	0x00004000
#define DDSCAPS2_CUBEMAP_NEGATIVEZ	0x00008000
#define DDSCAPS2_VOLUME				0x00200000

#define MAKEFOURCC(ch0, ch1, ch2, ch3) ((stbi__uint32)(stbi_uc)(ch0) | ((stbi__uint32)(stbi_uc)(ch1) << 8) | ((stbi__uint32)(stbi_uc)(ch2) << 16) | ((stbi__uint32)(stbi_uc)(ch3) << 24 ))

static int stbi__dds_test(stbi__context *s)
{
	//	check the magic number
	if (stbi__get8(s) != 'D') return 0;
	if (stbi__get8(s) != 'D') return 0;
	if (stbi__get8(s) != 'S') return 0;
	if (stbi__get8(s) != ' ') return 0;
	return 1;
}

stbi_inline static int stbi__convert_bit_range(int c, int from_bits, int to_bits)
{
	int b = (1 << (from_bits - 1)) + c * ((1 << to_bits) - 1);
	return (b + (b >> from_bits)) >> from_bits;
}

stbi_inline static void stbi__rgb_888_from_565(unsigned int c, int *r, int *g, int *b)
{
	*r = stbi__convert_bit_range((c >> 11) & 31, 5, 8);
	*g = stbi__convert_bit_range((c >> 05) & 63, 6, 8);
	*b = stbi__convert_bit_range((c >> 00) & 31, 5, 8);
}

void stbi__dxt_decode_DXT1_block(unsigned char uncompressed[16 * 4], unsigned char compressed[8])
{
	int next_bit = 4 * 8;
	int i, r, g, b;
	int c0, c1;
	unsigned char decode_colors[4 * 4];
	//	find the 2 primary colors
	c0 = compressed[0] + (compressed[1] << 8);
	c1 = compressed[2] + (compressed[3] << 8);
	stbi__rgb_888_from_565(c0, &r, &g, &b);
	decode_colors[0] = r;
	decode_colors[1] = g;
	decode_colors[2] = b;
	decode_colors[3] = 255;
	stbi__rgb_888_from_565(c1, &r, &g, &b);
	decode_colors[4] = r;
	decode_colors[5] = g;
	decode_colors[6] = b;
	decode_colors[7] = 255;
	if (c0 > c1)
	{
		//	no alpha, 2 interpolated colors
		decode_colors[8] = (2 * decode_colors[0] + decode_colors[4]) / 3;
		decode_colors[9] = (2 * decode_colors[1] + decode_colors[5]) / 3;
		decode_colors[10] = (2 * decode_colors[2] + decode_colors[6]) / 3;
		decode_colors[11] = 255;
		decode_colors[12] = (decode_colors[0] + 2 * decode_colors[4]) / 3;
		decode_colors[13] = (decode_colors[1] + 2 * decode_colors[5]) / 3;
		decode_colors[14] = (decode_colors[2] + 2 * decode_colors[6]) / 3;
		decode_colors[15] = 255;
	}
	else
	{
		//	1 interpolated color, alpha
		decode_colors[8] = (decode_colors[0] + decode_colors[4]) / 2;
		decode_colors[9] = (decode_colors[1] + decode_colors[5]) / 2;
		decode_colors[10] = (decode_colors[2] + decode_colors[6]) / 2;
		decode_colors[11] = 255;
		decode_colors[12] = 0;
		decode_colors[13] = 0;
		decode_colors[14] = 0;
		decode_colors[15] = 0;
	}
	//	decode the block
	for (i = 0; i < 16 * 4; i += 4)
	{
		int idx = ((compressed[next_bit >> 3] >> (next_bit & 7)) & 3) * 4;
		next_bit += 2;
		uncompressed[i + 0] = decode_colors[idx + 0];
		uncompressed[i + 1] = decode_colors[idx + 1];
		uncompressed[i + 2] = decode_colors[idx + 2];
		uncompressed[i + 3] = decode_colors[idx + 3];
	}
	//	done
}
void stbi__dxt_decode_DXT23_alpha_block(unsigned char uncompressed[16 * 4], unsigned char compressed[8])
{
	int i, next_bit = 0;
	//	each alpha value gets 4 bits
	for (i = 3; i < 16 * 4; i += 4)
	{
		uncompressed[i] = stbi__convert_bit_range((compressed[next_bit >> 3] >> (next_bit & 7)) & 15, 4, 8);
		next_bit += 4;
	}
}
void stbi__dxt_decode_DXT45_alpha_block(unsigned char uncompressed[16 * 4], unsigned char compressed[8])
{
	int i, next_bit = 8 * 2;
	unsigned char decode_alpha[8];
	//	each alpha value gets 3 bits, and the 1st 2 bytes are the range
	decode_alpha[0] = compressed[0];
	decode_alpha[1] = compressed[1];
	if (decode_alpha[0] > decode_alpha[1])
	{
		//	6 step intermediate
		decode_alpha[2] = (6 * decode_alpha[0] + 1 * decode_alpha[1]) / 7;
		decode_alpha[3] = (5 * decode_alpha[0] + 2 * decode_alpha[1]) / 7;
		decode_alpha[4] = (4 * decode_alpha[0] + 3 * decode_alpha[1]) / 7;
		decode_alpha[5] = (3 * decode_alpha[0] + 4 * decode_alpha[1]) / 7;
		decode_alpha[6] = (2 * decode_alpha[0] + 5 * decode_alpha[1]) / 7;
		decode_alpha[7] = (1 * decode_alpha[0] + 6 * decode_alpha[1]) / 7;
	}
	else
	{
		//	4 step intermediate, pluss full and none
		decode_alpha[2] = (4 * decode_alpha[0] + 1 * decode_alpha[1]) / 5;
		decode_alpha[3] = (3 * decode_alpha[0] + 2 * decode_alpha[1]) / 5;
		decode_alpha[4] = (2 * decode_alpha[0] + 3 * decode_alpha[1]) / 5;
		decode_alpha[5] = (1 * decode_alpha[0] + 4 * decode_alpha[1]) / 5;
		decode_alpha[6] = 0;
		decode_alpha[7] = 255;
	}
	for (i = 3; i < 16 * 4; i += 4)
	{
		int idx = 0, bit;
		bit = (compressed[next_bit >> 3] >> (next_bit & 7)) & 1;
		idx += bit << 0;
		++next_bit;
		bit = (compressed[next_bit >> 3] >> (next_bit & 7)) & 1;
		idx += bit << 1;
		++next_bit;
		bit = (compressed[next_bit >> 3] >> (next_bit & 7)) & 1;
		idx += bit << 2;
		++next_bit;
		uncompressed[i] = decode_alpha[idx & 7];
	}
	//	done
}
void stbi__dxt_decode_DXT_color_block(unsigned char uncompressed[16 * 4], unsigned char compressed[8])
{
	int next_bit = 4 * 8;
	int i, r, g, b;
	int c0, c1;
	unsigned char decode_colors[4 * 3];
	//	find the 2 primary colors
	c0 = compressed[0] + (compressed[1] << 8);
	c1 = compressed[2] + (compressed[3] << 8);
	stbi__rgb_888_from_565(c0, &r, &g, &b);
	decode_colors[0] = r;
	decode_colors[1] = g;
	decode_colors[2] = b;
	stbi__rgb_888_from_565(c1, &r, &g, &b);
	decode_colors[3] = r;
	decode_colors[4] = g;
	decode_colors[5] = b;
	//	Like DXT1, but no choicees:
	//	no alpha, 2 interpolated colors
	decode_colors[6] = (2 * decode_colors[0] + decode_colors[3]) / 3;
	decode_colors[7] = (2 * decode_colors[1] + decode_colors[4]) / 3;
	decode_colors[8] = (2 * decode_colors[2] + decode_colors[5]) / 3;
	decode_colors[9] = (decode_colors[0] + 2 * decode_colors[3]) / 3;
	decode_colors[10] = (decode_colors[1] + 2 * decode_colors[4]) / 3;
	decode_colors[11] = (decode_colors[2] + 2 * decode_colors[5]) / 3;
	//	decode the block
	for (i = 0; i < 16 * 4; i += 4)
	{
		int idx = ((compressed[next_bit >> 3] >> (next_bit & 7)) & 3) * 3;
		next_bit += 2;
		uncompressed[i + 0] = decode_colors[idx + 0];
		uncompressed[i + 1] = decode_colors[idx + 1];
		uncompressed[i + 2] = decode_colors[idx + 2];
	}
	//	done
}

//	PrismShade: uncompressed texels are read in the layout their DXGI format
//	or legacy bit masks declare, and expanded to RGBA. Upstream took the texel
//	size from the legacy bit count, which DX10 headers leave at zero, and
//	always swapped the first and third bytes whatever the masks said.
typedef struct
{
	int bytes;
	int grey;
	unsigned int masks[4];
	unsigned int shifts[4];
	unsigned int tops[4];
} stbi__dds_texel_layout;

static int stbi__dds_texel_layout_of(const DDS_HEADER *header, unsigned int dxgi_format, stbi__dds_texel_layout *layout)
{
	static const unsigned int unmasked[4][4] = {
		{ 0x000000FF, 0, 0, 0 },
		{ 0x000000FF, 0, 0, 0x0000FF00 },
		{ 0x00FF0000, 0x0000FF00, 0x000000FF, 0 },
		{ 0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000 } };
	unsigned int bits = header->sPixelFormat.dwRGBBitCount;
	int i;

	layout->masks[0] = header->sPixelFormat.dwRBitMask;
	layout->masks[1] = header->sPixelFormat.dwGBitMask;
	layout->masks[2] = header->sPixelFormat.dwBBitMask;
	layout->masks[3] = header->sPixelFormat.dwAlphaBitMask;

	switch (dxgi_format)
	{
	case 28: // DXGI_FORMAT_R8G8B8A8_UNORM
		bits = 32;
		layout->masks[0] = 0x000000FF;
		layout->masks[1] = 0x0000FF00;
		layout->masks[2] = 0x00FF0000;
		layout->masks[3] = 0xFF000000;
		break;
	case 49: // DXGI_FORMAT_R8G8_UNORM
		bits = 16;
		layout->masks[0] = 0x000000FF;
		layout->masks[1] = 0x0000FF00;
		layout->masks[2] = 0;
		layout->masks[3] = 0;
		break;
	case 61: // DXGI_FORMAT_R8_UNORM
		bits = 8;
		layout->masks[0] = 0x000000FF;
		layout->masks[1] = 0;
		layout->masks[2] = 0;
		layout->masks[3] = 0;
		break;
	default:
		//	a legacy header without a bit count holds 24-bit or 32-bit texels,
		//	as upstream read it
		if (bits == 0)
			bits = (header->sPixelFormat.dwFlags & DDPF_ALPHAPIXELS) ? 32 : 24;
		break;
	}

	if ((bits % 8) != 0 || bits > 32)
		return 0;
	layout->bytes = (int)(bits / 8);

	for (i = 0; i < 4 && bits < 32; ++i)
		layout->masks[i] &= (1u << bits) - 1u;

	//	without masks, texels read as upstream read them: grey, grey and alpha,
	//	or blue, green, red and alpha
	if ((layout->masks[0] | layout->masks[1] | layout->masks[2] | layout->masks[3]) == 0)
	{
		for (i = 0; i < 4; ++i)
			layout->masks[i] = unmasked[layout->bytes - 1][i];
	}

	//	luminance, and a legacy red mask without green or blue, read grey, as
	//	upstream read one-channel files; DXGI formats read as Direct3D samples them
	layout->grey = dxgi_format == 0
		&& ((header->sPixelFormat.dwFlags & DDPF_LUMINANCE) != 0
			|| (layout->masks[0] != 0 && layout->masks[1] == 0 && layout->masks[2] == 0));

	for (i = 0; i < 4; ++i)
	{
		unsigned int mask = layout->masks[i];
		unsigned int shift = 0;

		if (mask == 0)
		{
			layout->shifts[i] = 0;
			layout->tops[i] = 0;
			continue;
		}

		while (((mask >> shift) & 1u) == 0)
			++shift;

		layout->shifts[i] = shift;
		layout->tops[i] = mask >> shift;

		//	a mask with a gap in it names no channel
		if ((layout->tops[i] & (layout->tops[i] + 1u)) != 0)
			return 0;
	}

	return 1;
}

static void stbi__dds_expand_texels(const stbi_uc *source, stbi_uc *rgba, int count, const stbi__dds_texel_layout *layout)
{
	int i, b, c;

	for (i = 0; i < count; ++i, source += layout->bytes, rgba += 4)
	{
		unsigned int texel = 0;

		for (b = 0; b < layout->bytes; ++b)
			texel |= (unsigned int)source[b] << (8 * b);

		for (c = 0; c < 4; ++c)
		{
			unsigned long long field = (texel & layout->masks[c]) >> layout->shifts[c];

			if (layout->tops[c] == 0)
				rgba[c] = (c == 3) ? 255 : 0;
			else
				rgba[c] = (stbi_uc)((field * 255u + layout->tops[c] / 2u) / layout->tops[c]);
		}

		if (layout->grey)
		{
			rgba[1] = rgba[0];
			rgba[2] = rgba[0];
		}
	}
}

//	PrismShade: reads and decodes the next block, or returns 0 when the file
//	ends before it. Upstream decoded whatever the buffer held after a short read.
static int stbi__dds_read_block(stbi__context *s, int DXT_family, stbi_uc block[16 * 4])
{
	stbi_uc compressed[8];

	if (DXT_family == 1)
	{
		//	DXT1
		if (!stbi__getn(s, compressed, 8))
			return 0;
		stbi__dxt_decode_DXT1_block(block, compressed);
		return 1;
	}

	//	DXT2/3 and DXT4/5
	if (!stbi__getn(s, compressed, 8))
		return 0;
	if (DXT_family < 4)
		stbi__dxt_decode_DXT23_alpha_block(block, compressed);
	else
		stbi__dxt_decode_DXT45_alpha_block(block, compressed);
	if (!stbi__getn(s, compressed, 8))
		return 0;
	stbi__dxt_decode_DXT_color_block(block, compressed);
	return 1;
}

//	PrismShade: skips at most to the end of a memory buffer, which stbi__skip
//	moved the read past. Mipmap levels are never decoded, so a file cut off
//	within the last face's levels loads, as upstream loaded it; a face after a
//	short skip fails its own read.
static void stbi__dds_skip(stbi__context *s, int n)
{
	int left = (int)(s->img_buffer_end - s->img_buffer);

	if (!s->io.read && n > left)
		n = left;
	stbi__skip(s, n);
}

static stbi_uc *stbi__dds_load(stbi__context *s, int *x, int *y, int *z, int *comp, int req_comp)
{
	//	all variables go up front
	stbi_uc *dds_data = NULL;
	stbi_uc block[16 * 4];
	int DXT_family = 0;
	int has_alpha, has_mipmap;
	int cubemap_faces;
	int block_pitch, num_blocks;
	DDS_HEADER header;
	DDS_HEADER_DXT10 header2;
	unsigned int dxgi_format = 0;
	int i, sz, cf;

	if (!stbi__dds_test(s))
		return NULL;

	//	load the header
	//	PrismShade: every read is checked; upstream went on with what a short
	//	read left in the buffer
	if (!stbi__getn(s, (stbi_uc *)&header, sizeof(header)))
		return stbi__errpuc("the file ends before its header does", "Corrupt DDS");

	//	and do some checking
	if ( header.dwSize != sizeof(header))
		return NULL;
	if ((header.dwFlags & (DDSD_CAPS | DDSD_HEIGHT | DDSD_WIDTH | DDSD_PIXELFORMAT)) != (DDSD_CAPS | DDSD_HEIGHT | DDSD_WIDTH | DDSD_PIXELFORMAT))
		return NULL;
	if ( header.sPixelFormat.dwSize != sizeof(header.sPixelFormat))
		return NULL;
	if ((header.sPixelFormat.dwFlags & (DDPF_FOURCC | DDPF_RGB | DDPF_LUMINANCE | DDPF_YUV)) == 0)
		return NULL;
	if ((header.sCaps.dwCaps1 & DDSCAPS_TEXTURE) == 0)
		return NULL;

	if ((header.sPixelFormat.dwFlags & DDPF_FOURCC) != 0)
	{
		if (header.sPixelFormat.dwFourCC == MAKEFOURCC('D', 'X', '1', '0'))
		{
			if (!stbi__getn(s, (stbi_uc *)&header2, sizeof(header2)))
				return stbi__errpuc("the file ends before its header does", "Corrupt DDS");

			if (header2.arraySize > 1)
				return NULL;

			//	PrismShade: kept to read uncompressed texels in its layout
			dxgi_format = header2.dxgiFormat;
			switch (header2.dxgiFormat)
			{
			case 28: // DXGI_FORMAT_R8G8B8A8_UNORM
			case 49: // DXGI_FORMAT_R8G8_UNORM
			case 61: // DXGI_FORMAT_R8_UNORM
				break;
			case 71: // DXGI_FORMAT_BC1_UNORM
				DXT_family = 1;
				break;
			case 74: // DXGI_FORMAT_BC2_UNORM
				DXT_family = 3;
				break;
			case 77: // DXGI_FORMAT_BC3_UNORM
				DXT_family = 5;
				break;
			default:
				return NULL;
			}
		}
		else
		{
			//	dwFourCC is something like (('D' << 0) | ('X' << 8) | ('T' << 16) | ('1' << 24))
			DXT_family = 1 + (header.sPixelFormat.dwFourCC >> 24) - '1';
			if ((DXT_family < 1) || (DXT_family > 5))
				return NULL;
		}
	}

	//	get the image data
	*x = s->img_x = header.dwWidth;
	*y = s->img_y = header.dwHeight;
	*z = (header.dwDepth > 1) ? header.dwDepth : 1;
	*comp = s->img_n = 4;

	has_alpha = (header.sPixelFormat.dwFlags & DDPF_ALPHAPIXELS) / DDPF_ALPHAPIXELS;
	has_mipmap = (header.sCaps.dwCaps1 & DDSCAPS_MIPMAP) && (header.dwMipMapCount > 1);
	cubemap_faces = (header.sCaps.dwCaps2 & DDSCAPS2_CUBEMAP) / DDSCAPS2_CUBEMAP;

	//	cubemaps need to have square faces
	cubemap_faces &= (s->img_x == s->img_y);
	cubemap_faces *= 5;
	cubemap_faces += 1;

	if ((header.dwDepth > 1) && cubemap_faces != 1)
		return NULL;

	cubemap_faces *= (*z);
	*z = cubemap_faces;

	if (DXT_family != 0)
	{
		block_pitch = (s->img_x + 3) >> 2;
		num_blocks = block_pitch * ((s->img_y + 3) >> 2);

		//	passed all the tests, get the RAM for decoding
		sz = (s->img_x) * (s->img_y) * 4 * cubemap_faces;
		dds_data = (stbi_uc *)stbi__malloc_mad4(s->img_x, s->img_y, 4, cubemap_faces, 0);
		if (!dds_data)
			return NULL;

		//	do this once for each face
		for (cf = 0; cf < cubemap_faces; ++cf)
		{
			//	read and decode all the blocks
			for (i = 0; i < num_blocks; ++i)
			{
				int bx, by, bw = 4, bh = 4;
				int ref_x = 4 * (i % block_pitch);
				int ref_y = 4 * (i / block_pitch);

				//	get the next block's worth of compressed data, and decompress it
				if (!stbi__dds_read_block(s, DXT_family, block))
				{
					STBI_FREE(dds_data);
					return stbi__errpuc("the file ends before its texels do", "Corrupt DDS");
				}

				//	is this a partial block?
				if (ref_x + 4 > (int)s->img_x)
				{
					bw = s->img_x - ref_x;
				}
				if (ref_y + 4 > (int)s->img_y)
				{
					bh = s->img_y - ref_y;
				}

				//	now drop our decompressed data into the buffer
				for (by = 0; by < bh; ++by)
				{
					int idx = 4 * ((ref_y + by + cf * s->img_y) * s->img_x + ref_x);
					for (bx = 0; bx < bw * 4; ++bx)
					{
						dds_data[idx + bx] = block[by * 16 + bx];
					}
				}
			}

			//	done reading and decoding the main image... skip MIPmaps if present
			if (has_mipmap)
			{
				int block_size = 16;
				if (DXT_family == 1)
				{
					block_size = 8;
				}

				for (i = 1; i < (int)header.dwMipMapCount; ++i)
				{
					int mx = s->img_x >> (i + 2);
					int my = s->img_y >> (i + 2);
					if (mx < 1)
					{
						mx = 1;
					}
					if (my < 1)
					{
						my = 1;
					}
					stbi__dds_skip(s, mx * my * block_size);
				}
			}
		}
	}
	else
	{
		//	PrismShade: texels are read in their declared layout and expanded
		//	to RGBA, in place of upstream's byte count and red/blue swap
		stbi__dds_texel_layout layout;
		stbi_uc *texels;
		int face_texels;

		if (!stbi__dds_texel_layout_of(&header, dxgi_format, &layout))
			return stbi__errpuc("unsupported DDS layout", "Unsupported DDS pixel layout");

		dds_data = (stbi_uc *)stbi__malloc_mad4(s->img_x, s->img_y, 4, cubemap_faces, 0);
		texels = (stbi_uc *)stbi__malloc_mad3(s->img_x, s->img_y, layout.bytes, 0);
		if (!dds_data || !texels)
		{
			STBI_FREE(dds_data);
			STBI_FREE(texels);
			return stbi__errpuc("outofmem", "Out of memory");
		}

		face_texels = s->img_x * s->img_y;
		sz = face_texels * 4 * cubemap_faces;

		//	do this once for each face
		for (cf = 0; cf < cubemap_faces; ++cf)
		{
			//	read the main image for this face
			if (!stbi__getn(s, texels, face_texels * layout.bytes))
			{
				STBI_FREE(dds_data);
				STBI_FREE(texels);
				return stbi__errpuc("the file ends before its texels do", "Corrupt DDS");
			}
			stbi__dds_expand_texels(texels, &dds_data[cf * face_texels * 4], face_texels, &layout);

			//	done reading and decoding the main image... skip MIPmaps if present
			if (has_mipmap)
			{
				for (i = 1; i < (int)header.dwMipMapCount; ++i)
				{
					int mx = s->img_x >> i;
					int my = s->img_y >> i;
					if (mx < 1)
					{
						mx = 1;
					}
					if (my < 1)
					{
						my = 1;
					}
					stbi__dds_skip(s, mx * my * layout.bytes);
				}
			}
		}

		STBI_FREE(texels);
	}

	//	see if all the alpha values are 255 (i.e. no transparency)
	has_alpha = 0;
	if (s->img_n == 4)
	{
		for (i = 3; (i < sz) && (has_alpha == 0); i += 4)
		{
			has_alpha |= (dds_data[i] < 255);
		}
	}

	if ((req_comp <= 4) && (req_comp >= 1))
	{
		if (req_comp != s->img_n)
		{
			dds_data = stbi__convert_format(dds_data, s->img_n, req_comp, s->img_x, s->img_y * cubemap_faces);
			*comp = s->img_n;
		}
	}
	else
	{
		if ((has_alpha == 0) && (s->img_n == 4))
		{
			dds_data = stbi__convert_format(dds_data, 4, 3, s->img_x, s->img_y * cubemap_faces);
			*comp = 3;
		}
	}

	return dds_data;
}

#ifndef STBI_NO_STDIO
int stbi_dds_test_file(FILE *f)
{
	stbi__context s;
	int r, n = ftell(f);
	stbi__start_file(&s, f);
	r = stbi__dds_test(&s);
	fseek(f, n, SEEK_SET);
	return r;
}
#endif

int stbi_dds_test_memory(stbi_uc const *buffer, int len)
{
	stbi__context s;
	stbi__start_mem(&s, buffer, len);
	return stbi__dds_test(&s);
}

#ifndef STBI_NO_STDIO
stbi_uc *stbi_dds_load_from_file(FILE *f, int *x, int *y, int *z, int *comp, int req_comp)
{
	stbi__context s;
	stbi__start_file(&s, f);
	return stbi__dds_load(&s, x, y, z, comp, req_comp);
}
stbi_uc *stbi_dds_load(const char *filename, int *x, int *y, int *z, int *comp, int req_comp)
{
	stbi_uc *data;
	FILE *f = stbi__fopen(filename, "rb");
	if (!f) return NULL;
	data = stbi_dds_load_from_file(f, x, y, z, comp, req_comp);
	fclose(f);
	return data;
}
#endif

stbi_uc *stbi_dds_load_from_memory(stbi_uc const *buffer, int len, int *x, int *y, int *z, int *comp, int req_comp)
{
	stbi__context s;
	stbi__start_mem(&s, buffer, len);
	return stbi__dds_load(&s, x, y, z, comp, req_comp);
}

#endif

#endif // HEADER_STB_IMAGE_DDS_AUGMENTATION
