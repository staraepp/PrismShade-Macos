#pragma once

// Folders PrismShade reads from and writes to, and Finder shortcuts for them.
// Finder requests are handed to the main thread, so they are safe to call
// from the overlay's render-thread drawing.

const char *ps_finder_base_directory(void);
const char *ps_finder_log_directory(void);

void ps_finder_open_directory(const char *path);
void ps_finder_reveal_file(const char *path);
