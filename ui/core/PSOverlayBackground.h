#pragma once

#include "imgui.h"

// Images in the backgrounds folder inside the base folder: .png, .jpg, .jpeg,
// .bmp, .tga, and .gif. Scans on first use; ps_backgrounds_rescan refreshes.
const char *ps_backgrounds_directory(void);
int ps_backgrounds_count(void);
const char *ps_backgrounds_name(int index);
void ps_backgrounds_rescan(void);

// Keeps the loaded image in step with the chosen file name, decoding it on a
// background queue so the overlay never waits for it. An empty name releases
// the image. Called on every overlay frame; returns at once when nothing
// changed.
void ps_background_request(void *device, const char *name);

// Draws the loaded image over the rectangle with the given fit mode and
// opacity, clipped to it. Does nothing while no image is loaded.
void ps_background_draw(ImDrawList *draw_list, ImVec2 minimum, ImVec2 maximum, int fit, float opacity);

// Why the chosen image could not be loaded, or an empty string.
const char *ps_background_error(void);
