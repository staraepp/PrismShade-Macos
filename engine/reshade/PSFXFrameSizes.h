#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

// Built effects are kept for a few frame sizes, each with the frame count it
// was last rendered at. Once there are more than `capacity`, this picks the
// size to drop: the least recently used one other than `in_use`, the size the
// current frame renders at. Returns SIZE_MAX while nothing needs to go.
size_t ps_fx_frame_size_to_drop(const std::vector<uint64_t> &last_used, size_t in_use,
                                size_t capacity);
