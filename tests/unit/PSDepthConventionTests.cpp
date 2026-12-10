#include <cstdio>
#include <cstring>
#include <string>

#include "PSDepthConvention.h"

// What a stream of depth clears says about the depth encoding. Everything runs on the CPU.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

PSDepthClearTally tally_of(unsigned zeros, unsigned ones, unsigned others) {
   PSDepthClearTally tally = {};

   for (unsigned count = 0; count < zeros; count++) {
      ps_depth_clear_tally_note(&tally, 0.0);
   }

   for (unsigned count = 0; count < ones; count++) {
      ps_depth_clear_tally_note(&tally, 1.0);
   }

   for (unsigned count = 0; count < others; count++) {
      ps_depth_clear_tally_note(&tally, 0.5);
   }

   return tally;
}

}  // namespace

int main() {
   expect(ps_depth_clear_bucket(0.0) == 0, "zero is the near-zero clear");
   expect(ps_depth_clear_bucket(1.0) == 1, "one is the near-one clear");
   expect(ps_depth_clear_bucket(0.9999999) == 1, "a clear within the tolerance of one is the near-one clear");
   expect(ps_depth_clear_bucket(0.5) == 2, "half is neither");
   expect(ps_depth_clear_bucket(-0.5) == 2, "a negative clear is neither");

   PSDepthClearTally reversed = tally_of(40, 0, 0);
   PSDepthClearTally standard = tally_of(0, 40, 0);
   PSDepthClearTally mixed = tally_of(20, 20, 0);
   PSDepthClearTally noisy = tally_of(30, 0, 10);
   PSDepthClearTally mostly = tally_of(0, 36, 4);
   PSDepthClearTally few = tally_of(10, 0, 0);

   expect(ps_depth_convention_decide(&reversed) == PS_DEPTH_CONVENTION_REVERSED, "clears to zero mean reversed");
   expect(ps_depth_convention_decide(&standard) == PS_DEPTH_CONVENTION_STANDARD, "clears to one mean standard");
   expect(ps_depth_convention_decide(&mixed) == PS_DEPTH_CONVENTION_UNKNOWN, "an even split stays unknown");
   expect(ps_depth_convention_decide(&noisy) == PS_DEPTH_CONVENTION_UNKNOWN, "three quarters is not enough");
   expect(ps_depth_convention_decide(&mostly) == PS_DEPTH_CONVENTION_STANDARD, "nine in ten is enough");
   expect(ps_depth_convention_decide(&few) == PS_DEPTH_CONVENTION_UNKNOWN, "too few clears stay unknown");
   expect(ps_depth_convention_decide(nullptr) == PS_DEPTH_CONVENTION_UNKNOWN, "no tally stays unknown");

   expect(std::strcmp(ps_depth_convention_name(PS_DEPTH_CONVENTION_REVERSED), "reversed") == 0, "names the reversed verdict");
   expect(std::strcmp(ps_depth_convention_name(PS_DEPTH_CONVENTION_UNKNOWN), "unknown") == 0, "names the unknown verdict");

   if (g_failures == 0) {
      std::puts("depth convention tests passed");
   }

   return g_failures == 0 ? 0 : 1;
}
