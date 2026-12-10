#pragma once

#import <Metal/Metal.h>

#include <filesystem>

// What prismshade-render's commands share: the renderer's own support folder
// and ReShade.ini, its log, textures, and whether the effects have all drawn.

inline constexpr const char *kPSRenderLogPath = "/tmp/prismshade_render.txt";

// ~/Library/Application Support/PrismShade/Render.
std::filesystem::path ps_render_support_directory();

// Copies the preset into `support` as Work.ini, writes the renderer's ReShade.ini
// there and starts the ReShade FX runtime in it, logging to `log`. Reports what
// failed on stderr. A command that runs beside others, as the preview does, keeps
// a folder and log of its own.
bool ps_render_start_runtime(const std::filesystem::path &preset,
                             const std::filesystem::path &support = ps_render_support_directory(),
                             const char *log = kPSRenderLogPath);

id<MTLTexture> ps_render_make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width,
                                      NSUInteger height, MTLStorageMode storage);

// Every technique the preset turns on has finished building or failed, and
// the last frame drew each one that built. A technique that is ready can
// still sit out a frame while its name reaches the startup guard file.
bool ps_render_effects_complete(bool encoded);

// Lists each effect the preset turns on with its state.
void ps_render_print_effects();

// Warning lines for effects the preset turns on that did not build.
void ps_render_print_failed_effect_warnings();

int ps_render_frame_command(int argc, char **argv);
int ps_render_export_command(int argc, char **argv);
int ps_render_poster_command(int argc, char **argv);
int ps_render_probe_command(int argc, char **argv);
int ps_render_serve_command(int argc, char **argv);
