#pragma once

#include <filesystem>
#include <optional>
#include <string>

// The launcher switches looks by game (ADR 0065): it writes "preset <absolute path>", naming an
// .ini or .txt preset, to a file named look-request beside ReShade.ini, and the runtime loads
// that preset and deletes the file. Only a preset load is taken from it, so the file cannot
// reach any other control.
constexpr const char *kPSFXLookRequestName = "look-request";

// The preset a look request asks for, or nothing when the text is anything else.
std::optional<std::filesystem::path> ps_fx_look_request_preset(const std::string &text);
