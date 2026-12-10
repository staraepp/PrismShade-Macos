#pragma once

#include <stdint.h>

// The scene texture is graded in place, so a scene that reaches a composite again
// without having been rendered again holds the last grade, and grading it once more
// grades a grade. The copy taken before a grade is the scene as rendered; this
// records which scene texture, and which render of it, that copy holds.
struct PSCleanScene {
   const void *scene = nullptr;
   uint64_t epoch = 0;
};

// Whether the copy holds this render of this scene. Epoch 0 means the render is not
// known, which never matches.
inline bool ps_clean_scene_holds(const PSCleanScene &clean, const void *scene, uint64_t epoch) {
   return scene != nullptr && epoch != 0 && clean.scene == scene && clean.epoch == epoch;
}

inline void ps_clean_scene_record(PSCleanScene &clean, const void *scene, uint64_t epoch) {
   clean.scene = scene;
   clean.epoch = epoch;
}

// For anything that writes the copy for another purpose, or replaces its texture.
inline void ps_clean_scene_forget(PSCleanScene &clean) {
   clean.scene = nullptr;
   clean.epoch = 0;
}
