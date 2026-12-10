#pragma once

#include <string>

// Techniques the runtime never runs, with the reason the overlay shows. Every technique
// named OS_ froze and restarted testers' Macs in September 2026, and the cause is not
// known, so they stay off until one is shown to run safely. Returns an empty string
// for a technique that may run.
std::string ps_fx_technique_block_reason(const std::string &technique_name);

// Whether a technique that a preset, its `enabled` annotation or a recompile
// wants on actually runs. A blocked technique never does. One whose effect is
// quarantined, because the last session ended while it was starting, stays off
// until it is turned on from the menu or its toggle key, which lifts the
// quarantine; nothing else does.
bool ps_fx_technique_runs(bool wanted, const std::string &block_reason, bool effect_quarantined);
