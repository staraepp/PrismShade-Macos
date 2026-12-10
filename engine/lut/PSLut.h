#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Colour lookup tables: a managed library of .cube files and ReShade-style PNG
// strips, loaded off the render thread into 3D textures the composite samples
// with hardware trilinear filtering. Nothing here knows what the grade does
// with the table; the engine only ever asks for a texture.

#define PS_LUT_NAME_MAX 96
#define PS_LUT_PATH_MAX 1024
#define PS_LUT_MAX 256
#define PS_LUT_SLOTS 2
#define PS_LUT_PREVIEW_W 160
#define PS_LUT_PREVIEW_H 24

typedef enum {
   PS_LUT_FORMAT_NONE = 0,
   PS_LUT_FORMAT_CUBE_3D = 1,
   PS_LUT_FORMAT_CUBE_1D = 2,
   PS_LUT_FORMAT_PNG_STRIP = 3,
   PS_LUT_FORMAT_PNG_GRID = 4,
} PSLutFormat;

typedef enum {
   PS_LUT_IDLE = 0,
   PS_LUT_LOADING = 1,
   PS_LUT_READY = 2,
   PS_LUT_ERROR = 3,
} PSLutState;

typedef struct {
   char name[PS_LUT_NAME_MAX];
   char path[PS_LUT_PATH_MAX];
   long long modified;
   long long bytes;
} PSLutEntry;

const char *ps_lut_directory(void);
const char *ps_lut_format_name(int format);
// The last failure's message, copied whole: other threads write it while a panel reads it.
void ps_lut_copy_last_error(char *out, size_t capacity);

int ps_lut_scan(void);
int ps_lut_list(PSLutEntry *out, int capacity);
int ps_lut_import(const char *source_path);

int ps_lut_select(int slot, const char *name);
int ps_lut_copy_selected(int slot, char *out, size_t capacity);
int ps_lut_state(int slot);
int ps_lut_size(int slot);
int ps_lut_format(int slot);
double ps_lut_load_ms(int slot);
long long ps_lut_bytes(void);

// Config text-key hooks: the store keys a look on the LUT's name, so a saved
// config survives the library being reordered or a file being added.
void ps_lut_select_a(const char *name);
void ps_lut_select_b(const char *name);

// Returns an id<MTLTexture> as void *, creating it on first use after a load.
// Nil until the slot is ready; the caller substitutes the identity table. The
// reference is handed over retained, so a slot cleared or reloaded meanwhile
// can't free it: take it with __bridge_transfer.
void *ps_lut_texture(int slot, void *device);
void *ps_lut_identity_texture(void *device);

// A 160x24 RGBA8 strip of the table's response, for the library browser, copied
// into out (PS_LUT_PREVIEW_W * PS_LUT_PREVIEW_H * 4 bytes). Returns 0 and queues
// a background build the first time it is asked, 1 once the strip is in out.
int ps_lut_copy_preview(const char *name, unsigned char *out, size_t capacity);

void ps_lut_tick(int hot_reload_enabled);
void ps_lut_startup(void);

#ifdef __cplusplus
}
#endif
