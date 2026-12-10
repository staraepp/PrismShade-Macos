#pragma once

#include <stdbool.h>

// What a game's depth clears say about its depth encoding. A game that clears depth to 0.0
// draws with reversed-Z; one that clears to 1.0 draws with the standard encoding. The tally
// only counts what was seen, and the verdict stays unknown until enough clears agree.

typedef enum {
   PS_DEPTH_CONVENTION_UNKNOWN = 0,
   PS_DEPTH_CONVENTION_STANDARD,
   PS_DEPTH_CONVENTION_REVERSED,
} PSDepthConvention;

typedef struct {
   unsigned long long cleared_to_zero;
   unsigned long long cleared_to_one;
   unsigned long long cleared_to_other;
} PSDepthClearTally;

enum {
   PS_DEPTH_CONVENTION_MINIMUM_CLEARS = 30,
};

// Which tally field a clear value belongs to: 0 for the near-zero clear, 1 for the near-one
// clear, 2 for any other value.
int ps_depth_clear_bucket(double clear_depth);

void ps_depth_clear_tally_note(PSDepthClearTally *tally, double clear_depth);

// A verdict needs PS_DEPTH_CONVENTION_MINIMUM_CLEARS clears and nine in ten of them on one side.
PSDepthConvention ps_depth_convention_decide(const PSDepthClearTally *tally);

const char *ps_depth_convention_name(PSDepthConvention convention);
