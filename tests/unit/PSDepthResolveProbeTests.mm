#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>

#include "PSDepthResolveProbe.h"

// The depth-resolve probe on the machine's own GPU. Roblox's pass is Depth32Float with 4
// samples, so that is the case that must pass here; the negative controls prove a pass is not
// a coincidence of the readback.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message.c_str());
      g_failures++;
   }
}

void test_acceptance_rule() {
   expect(ps_depth_resolve_probe_accepts(0.8f, 0.2f), "Max returning the written depth and Min the cleared one is accepted");
   expect(!ps_depth_resolve_probe_accepts(0.2f, 0.2f), "a resolve that returned the cleared depth for Max is refused");
   expect(!ps_depth_resolve_probe_accepts(0.8f, 0.8f), "a readback that cannot tell Max from Min is refused");
   expect(!ps_depth_resolve_probe_accepts(0.2f, 0.8f), "Max and Min swapped is refused");
   expect(!ps_depth_resolve_probe_accepts(0.0f, 0.0f), "an all-zero readback is refused");
   expect(!ps_depth_resolve_probe_accepts(NAN, NAN), "a NaN readback is refused");
   expect(ps_depth_resolve_probe_accepts(0.805f, 0.195f), "a small float error is accepted");
}

void test_the_game_depth_format_passes(id<MTLDevice> device) {
   PSDepthResolveProbe probe = ps_depth_resolve_probe_run(device, MTLPixelFormatDepth32Float, 4);

   expect(probe.ran, std::string("Depth32Float with 4 samples ran: ") + probe.reason);
   expect(std::fabs(probe.max_resolved - PS_DEPTH_RESOLVE_PROBE_WRITTEN) < 0.01f, "the Max resolve returned the written depth");
   expect(std::fabs(probe.min_resolved - PS_DEPTH_RESOLVE_PROBE_CLEARED) < 0.01f, "the Min resolve returned the cleared depth");
   expect(ps_depth_resolve_max_verified(device, MTLPixelFormatDepth32Float, 4), "the memoized answer for the game's format is yes");
   expect(ps_depth_resolve_max_verified(device, MTLPixelFormatDepth32Float, 4), "the remembered answer is the same");
}

void test_the_stencil_format_passes(id<MTLDevice> device) {
   PSDepthResolveProbe probe = ps_depth_resolve_probe_run(device, MTLPixelFormatDepth32Float_Stencil8, 4);

   expect(probe.ran, std::string("Depth32Float_Stencil8 with 4 samples ran: ") + probe.reason);
   expect(ps_depth_resolve_probe_accepts(probe.max_resolved, probe.min_resolved), "the packed depth and stencil format resolves with Max");
}

// Intel and AMD GPUs offer 24-bit depth and Roblox may pick it there; an Apple GPU
// cannot even create the texture, and the probe must say so rather than try.
void test_24_bit_depth_follows_the_gpu(id<MTLDevice> device) {
   bool apple_gpu = [device supportsFamily:MTLGPUFamilyApple1];
   PSDepthResolveProbe probe = ps_depth_resolve_probe_run(device, MTLPixelFormatDepth24Unorm_Stencil8, 4);

   if (apple_gpu) {
      expect(!probe.ran && std::string(probe.reason).find("24-bit") != std::string::npos,
             "an Apple GPU reports it has no 24-bit depth instead of probing");
      expect(!ps_depth_resolve_max_verified(device, MTLPixelFormatDepth24Unorm_Stencil8, 4),
             "24-bit depth is never verified on an Apple GPU");
   } else {
      expect(probe.ran, std::string("Depth24Unorm_Stencil8 with 4 samples ran: ") + probe.reason);
      expect(ps_depth_resolve_probe_accepts(probe.max_resolved, probe.min_resolved),
             "24-bit depth resolves with Max on this GPU");
   }
}

void test_unsupported_cases_are_not_verified(id<MTLDevice> device) {
   PSDepthResolveProbe other_format = ps_depth_resolve_probe_run(device, MTLPixelFormatDepth16Unorm, 4);
   PSDepthResolveProbe single_sample = ps_depth_resolve_probe_run(device, MTLPixelFormatDepth32Float, 1);
   PSDepthResolveProbe no_device = ps_depth_resolve_probe_run(nil, MTLPixelFormatDepth32Float, 4);

   expect(!other_format.ran, "a depth format the engine does not use is not probed");
   expect(!single_sample.ran, "a single-sample target is not probed");
   expect(!no_device.ran, "no device is not probed");
   expect(!ps_depth_resolve_max_verified(device, MTLPixelFormatDepth16Unorm, 4), "an unprobed format is never verified");
   expect(!ps_depth_resolve_max_verified(device, MTLPixelFormatDepth32Float, 1), "a single-sample pass is never verified");
}

void test_the_first_sample_filter_needs_the_exact_request() {
   expect(ps_depth_resolve_filter_value_is_sample0("sample0"), "the comparison request is recognised");
   expect(!ps_depth_resolve_filter_value_is_sample0(NULL), "no request keeps Max");
   expect(!ps_depth_resolve_filter_value_is_sample0(""), "an empty request keeps Max");
   expect(!ps_depth_resolve_filter_value_is_sample0("max"), "asking for Max keeps Max");
   expect(!ps_depth_resolve_filter_value_is_sample0("Sample0"), "a different spelling keeps Max");
   expect(ps_depth_resolve_filter_value_is_sample0("sample0\n"), "the newline echo adds is allowed");
   expect(ps_depth_resolve_filter_value_is_sample0("sample0 \t\r\n"), "trailing white space is allowed");
   expect(!ps_depth_resolve_filter_value_is_sample0("sample0 x"), "trailing text keeps Max");
   expect(!ps_depth_resolve_filter_value_is_sample0("sample"), "a prefix keeps Max");
   expect(!ps_depth_resolve_filter_value_is_sample0(" sample0"), "leading white space keeps Max");
   expect(!ps_depth_resolve_filter_value_is_sample0("1"), "a flag value keeps Max");
}

void test_following_the_request_file_needs_the_exact_word() {
   expect(ps_depth_resolve_filter_value_follows_file("file"), "the follow request is recognised");
   expect(!ps_depth_resolve_filter_value_follows_file(NULL), "no value does not follow the file");
   expect(!ps_depth_resolve_filter_value_follows_file(""), "an empty value does not follow the file");
   expect(!ps_depth_resolve_filter_value_follows_file("files"), "a longer word does not follow the file");
   expect(!ps_depth_resolve_filter_value_follows_file("file\n"), "trailing white space is not part of the launch value");
   expect(!ps_depth_resolve_filter_value_follows_file("sample0"), "sample0 fixes the filter and does not follow the file");
}

void test_the_game_filter_is_max_without_a_request() {
   expect(getenv("PS_DEPTH_RESOLVE_FILTER") == NULL, "the test runs without the comparison request");
   expect(ps_depth_resolve_game_filter() == MTLMultisampleDepthResolveFilterMax,
          "the game's depth resolve uses the verified Max filter by default");
}

}

int main() {
   @autoreleasepool {
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::fprintf(stderr, "FAIL: no Metal device\n");

         return 1;
      }

      test_acceptance_rule();
      test_the_game_depth_format_passes(device);
      test_the_stencil_format_passes(device);
      test_24_bit_depth_follows_the_gpu(device);
      test_unsupported_cases_are_not_verified(device);
      test_the_first_sample_filter_needs_the_exact_request();
      test_following_the_request_file_needs_the_exact_word();
      test_the_game_filter_is_max_without_a_request();
   }

   if (g_failures != 0) {
      std::fprintf(stderr, "%d failure(s)\n", g_failures);

      return 1;
   }

   std::printf("depth resolve probe tests passed\n");

   return 0;
}
