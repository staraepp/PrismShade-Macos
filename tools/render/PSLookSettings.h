#pragma once

#import <Foundation/Foundation.h>

#include <filesystem>
#include <set>
#include <string>

#include "PSSimpleEffectList.h"

// The look's effects and their settings for the launcher's clip editor, listed and read as
// the overlay's simple view lists and draws them (ADR 0013), and the changes the editor
// makes to them.

// The techniques the look uses, in render order: the ones on when it was set and any
// turned on since. Each effect's settings come once, with the first of its techniques.
NSArray *ps_look_effects(PSSimpleEffectList &list);

// {"technique": <id>, "enabled": true or false}
bool ps_look_set_technique(NSDictionary *request, std::string &problem);

// Every installed effect, loaded or not, with the techniques of the loaded ones: the
// editor's "Add an effect" picker. Techniques people can't switch (hidden, or ones that
// switch themselves on) are left out.
NSArray *ps_look_catalog();

// {"add": <effect index>}: turns on the effect's first technique that is off, as adding
// from ReShade's list does; its other techniques are added by name with "technique". An
// effect the renderer skipped loads first, and its technique is turned on by
// ps_look_finish_adds once it has; `adding` keeps the effects waited on. One that failed
// to load is refused.
bool ps_look_add_effect(NSDictionary *request, std::set<size_t> &adding, std::string &problem);

// Turns on the techniques of effects in `adding` that have loaded since, and forgets
// those and any that failed.
void ps_look_finish_adds(std::set<size_t> &adding);

// {"effect": <index>, "variable": <index>, "value": [numbers]}, or "reset": true instead of
// a value; without "variable", "reset" returns the whole effect to its defaults.
bool ps_look_change_setting(NSDictionary *setting, std::string &problem);

// Writes the look as a preset at `path`. The runtime saves the copy it works on, and the
// copy goes to `path` through a hidden partial file, so a failure never leaves half a
// preset and the runtime never takes `path` as its own.
bool ps_look_save(const std::filesystem::path &path, std::string &problem);
