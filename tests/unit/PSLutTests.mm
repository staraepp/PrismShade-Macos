#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <atomic>
#include <filesystem>
#include <fstream>
#include <string>
#include <sys/stat.h>
#include <thread>

#include "PSEngine.h"
#include "PSLut.h"
#include "PSParamIndex.h"
#include "PSParams.h"

// LUT selection as the composite sees it: the slot's size, the size parameter
// that switches the slot on, and the texture. Writes LUTs under
// CFFIXED_USER_HOME, which ctest points at a folder in the build tree.

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (!condition) {
      std::fprintf(stderr, "FAIL: %s\n", message.c_str());
      g_failures++;
   }
}

bool isolate_home() {
   const char *home = std::getenv("CFFIXED_USER_HOME");

   if (home == nullptr || home[0] == '\0') {
      std::fprintf(stderr, "FAIL: CFFIXED_USER_HOME is not set; run through ctest\n");

      return false;
   }

   std::string directory = ps_lut_directory();

   if (directory.rfind(home, 0) != 0) {
      std::fprintf(stderr, "FAIL: LUT directory %s is outside %s\n", directory.c_str(), home);

      return false;
   }

   std::error_code error;
   fs::remove_all(directory, error);
   fs::create_directories(directory, error);

   return true;
}

bool wait_for_state(int slot, int state) {
   auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);

   while (std::chrono::steady_clock::now() < deadline) {
      if (ps_lut_state(slot) == state) {
         return true;
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(5));
   }

   return false;
}

// A table whose file is missing turns the slot off rather than leaving the
// table selected before it in place under the missing name.
void test_missing_lut_clears_the_slot(id<MTLDevice> device) {
   std::ofstream(fs::path(ps_lut_directory()) / "Warm.cube") << "LUT_1D_SIZE 2\n0.1 0.0 0.0\n1.0 0.9 0.8\n";

   expect(ps_lut_select(0, "Warm") == 1, "a LUT in the library is selected");
   expect(wait_for_state(0, PS_LUT_READY), "the LUT loads");
   expect(ps_lut_size(0) > 0, "a loaded LUT has a size");
   expect(ps_engine_get_param(PS_SLOT_LUT_SIZE_A) > 0.0f, "a loaded LUT switches its slot on");
   id<MTLTexture> texture = (__bridge_transfer id<MTLTexture>)ps_lut_texture(0, (__bridge void *)device);

   expect(texture != nil, "a loaded LUT has a texture");

   expect(ps_lut_select(0, "Missing") == 0, "a missing LUT is refused");

   char selected[64] = {};
   ps_lut_copy_selected(0, selected, sizeof(selected));

   expect(ps_lut_state(0) == PS_LUT_ERROR, "a missing LUT reports an error");
   expect(std::strcmp(selected, "Missing") == 0, "the slot names the LUT that is missing");
   expect(ps_lut_size(0) == 0, "a missing LUT leaves no table in the slot");
   expect(ps_engine_get_param(PS_SLOT_LUT_SIZE_A) == 0.0f, "a missing LUT switches its slot off");
   id<MTLTexture> missing = (__bridge_transfer id<MTLTexture>)ps_lut_texture(0, (__bridge void *)device);

   expect(missing == nil, "a missing LUT leaves no texture to sample");
   expect(texture.width > 0, "a texture taken earlier outlives the slot being cleared");
}

void write_lut(const fs::path &path, const std::string &text, time_t seconds, long nanoseconds) {
   std::ofstream(path, std::ios::trunc) << text;

   struct timespec times[2] = {{seconds, nanoseconds}, {seconds, nanoseconds}};
   utimensat(AT_FDCWD, path.c_str(), times, 0);
}

// A grading app's save caught half-written fails to load; the finished file,
// saved within the same second, still loads at the next tick.
void test_hot_reload_retries_a_save_finished_in_the_same_second() {
   fs::path file = fs::path(ps_lut_directory()) / "Graded.cube";
   time_t second = time(nullptr) - 100;
   std::string complete = "LUT_1D_SIZE 2\n0.0 0.0 0.0\n1.0 1.0 1.0\n";

   write_lut(file, complete, second, 100000000);
   expect(ps_lut_select(1, "Graded") == 1 && wait_for_state(1, PS_LUT_READY), "the graded LUT loads");

   write_lut(file, "LUT_1D_SIZE 2\n0.0 0.0 0.0\n", second + 1, 100000000);
   ps_lut_tick(1);
   expect(wait_for_state(1, PS_LUT_ERROR), "a half-written save fails to load");

   write_lut(file, complete + "\n", second + 1, 600000000);
   ps_lut_tick(1);
   expect(wait_for_state(1, PS_LUT_READY), "the finished save loads, though written in the same second");
   expect(ps_lut_size(1) > 0, "the finished save fills the slot");
}

constexpr size_t kPreviewBytes = PS_LUT_PREVIEW_W * PS_LUT_PREVIEW_H * 4;

bool wait_for_preview(const char *name, unsigned char *out) {
   auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);

   while (std::chrono::steady_clock::now() < deadline) {
      if (ps_lut_copy_preview(name, out, kPreviewBytes) != 0) {
         return true;
      }

      std::this_thread::sleep_for(std::chrono::milliseconds(5));
   }

   return false;
}

// A rescan drops the preview cache and the next table asked for takes the first entry, so a
// preview the library browser has copied has to stay the table it was built from, and asking
// again for the first table has to give the first table's strip.
void test_a_preview_copy_survives_a_rescan() {
   fs::path directory = ps_lut_directory();

   std::ofstream(directory / "PreviewA.cube") << "LUT_1D_SIZE 2\n0.0 0.0 0.0\n1.0 1.0 1.0\n";
   std::ofstream(directory / "PreviewB.cube") << "LUT_1D_SIZE 2\n1.0 0.0 0.0\n1.0 1.0 0.0\n";
   ps_lut_scan();

   unsigned char first[kPreviewBytes];
   unsigned char kept[kPreviewBytes];
   unsigned char second[kPreviewBytes];

   expect(wait_for_preview("PreviewA", first), "the first preview is built");
   std::memcpy(kept, first, kPreviewBytes);
   ps_lut_scan();
   expect(wait_for_preview("PreviewB", second), "the second preview is built");
   expect(std::memcmp(first, kept, kPreviewBytes) == 0, "a preview copied before a rescan still shows its table");
   expect(std::memcmp(first, second, kPreviewBytes) != 0, "two different tables give different previews");
   expect(ps_lut_copy_preview("PreviewA", first, kPreviewBytes - 1) == 0, "a buffer too small for a strip gets none");
}

// The last error is written by whichever thread fails a load and read by the panel, so a
// read has to be one whole message, never the end of one on the start of another.
void test_the_last_error_is_never_a_mix_of_two_messages() {
   const std::string first_name(80, 'x');
   const std::string second_name(80, 'y');
   const std::string kSelectPrefix = "LOAD failed missing slot=A name=";
   std::atomic<bool> done{false};
   std::atomic<int> mixed{0};
   std::atomic<int> reads{0};

   std::thread writer([&] {
      for (int count = 0; count < 4000; count++) {
         ps_lut_select(0, (count % 2 == 0 ? first_name : second_name).c_str());
      }

      done = true;
   });

   while (!done) {
      char message[256];

      ps_lut_copy_last_error(message, sizeof(message));
      reads++;

      std::string text = message;
      size_t name_at = text.find(kSelectPrefix);
      bool is_select_error = name_at == 0;
      std::string name = is_select_error ? text.substr(kSelectPrefix.size()) : std::string();

      // An earlier test's error can still be showing, and its path holds any letter.
      if (is_select_error && name != first_name && name != second_name) {
         mixed++;
      }
   }

   writer.join();
   expect(mixed == 0, std::to_string(mixed.load()) + " of " + std::to_string(reads.load())
                         + " reads of the last error mixed two messages");
}

}  // namespace

int main() {
   @autoreleasepool {
      if (!isolate_home()) {
         return 1;
      }

      id<MTLDevice> device = MTLCreateSystemDefaultDevice();

      if (device == nil) {
         std::fprintf(stderr, "FAIL: no Metal device\n");

         return 1;
      }

      test_missing_lut_clears_the_slot(device);
      test_hot_reload_retries_a_save_finished_in_the_same_second();
      test_a_preview_copy_survives_a_rescan();
      test_the_last_error_is_never_a_mix_of_two_messages();
   }

   if (g_failures != 0) {
      std::fprintf(stderr, "%d LUT test(s) failed\n", g_failures);

      return 1;
   }

   std::printf("PrismShade LUT tests passed\n");

   return 0;
}
