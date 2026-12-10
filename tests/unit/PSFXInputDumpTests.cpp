#include <unistd.h>

#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <sstream>
#include <string>
#include <vector>

#include "PSFXInputDumpFiles.h"

// What an effects-input dump writes, checked on the CPU: the blue-first drawable bytes come out as
// RGBA8, the depth floats come out untouched, a request can never name a path outside the folder,
// and a dump is whole once its json exists.

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

std::vector<unsigned char> read_bytes(const fs::path &path) {
   std::ifstream stream(path, std::ios::binary);

   return std::vector<unsigned char>(std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>());
}

std::string read_text(const fs::path &path) {
   std::ifstream stream(path);
   std::stringstream text;

   text << stream.rdbuf();

   return text.str();
}

bool contains(const std::string &text, const std::string &needle) {
   return text.find(needle) != std::string::npos;
}

size_t count_entries(const fs::path &directory) {
   size_t count = 0;

   for (const fs::directory_entry &entry : fs::directory_iterator(directory)) {
      (void)entry;
      count++;
   }

   return count;
}

void check_names() {
   expect(ps_fx_input_dump_clean_name("rains_1-A") == "rains_1-A", "letters, digits, dash and underscore stay");
   expect(ps_fx_input_dump_clean_name("../../etc/passwd") == "etcpasswd", "path separators and dots are dropped");
   expect(ps_fx_input_dump_clean_name("a b\n") == "ab", "spaces and newlines are dropped");
   expect(ps_fx_input_dump_clean_name("\xc3\xa9t\xc3\xa9") == "t", "non ASCII bytes are dropped");
   expect(ps_fx_input_dump_clean_name("").empty(), "an empty request stays empty");
   expect(ps_fx_input_dump_clean_name(std::string(80, 'x')).size() == 48, "a name is cut at 48 characters");
}

void check_write(const fs::path &root) {
   // Two rows of three pixels, every channel different so a swapped channel shows.
   const std::vector<uint8_t> bgra = {
      10, 20, 30, 255, 11, 21, 31, 254, 12, 22, 32, 253,
      13, 23, 33, 252, 14, 24, 34, 251, 15, 25, 35, 250,
   };
   const std::vector<float> depth = {0.0f, 0.25f, 0.5f, 0.75f, 1.0f, 0.0085f};

   PSFXInputDumpFrame frame;
   frame.width = 3;
   frame.height = 2;
   frame.bgra = bgra.data();
   frame.depth = depth.data();
   frame.depth_near = 0.1f;
   frame.depth_far = 1000.0f;
   frame.present_index = 4242;

   const fs::path folder = root / "dumps";

   expect(ps_fx_input_dump_write(folder.string(), "live1", frame), "a whole frame is written");

   std::vector<unsigned char> color = read_bytes(folder / "live1.color.rgba8");
   const std::vector<unsigned char> expected_color = {
      30, 20, 10, 255, 31, 21, 11, 254, 32, 22, 12, 253,
      33, 23, 13, 252, 34, 24, 14, 251, 35, 25, 15, 250,
   };

   expect(color == expected_color, "the color file is RGBA8, red and blue swapped from the drawable");

   std::vector<unsigned char> depth_bytes = read_bytes(folder / "live1.depth.f32");

   expect(depth_bytes.size() == depth.size() * sizeof(float), "the depth file holds one float per pixel");
   expect(depth_bytes.size() == depth.size() * sizeof(float)
             && std::memcmp(depth_bytes.data(), depth.data(), depth_bytes.size()) == 0,
          "the depth floats are written untouched");

   std::string json = read_text(folder / "live1.json");

   expect(contains(json, "\"width\": 3") && contains(json, "\"height\": 2"), "the json carries the size");
   expect(contains(json, "\"presentIndex\": 4242"), "the json carries the present index");
   expect(contains(json, "float32 reversed-Z"), "the json says the depth was written");
   expect(contains(json, "\"depthNear\": 0.100000") && contains(json, "\"depthFar\": 1000.000000"),
          "the json carries the clip planes");
   expect(count_entries(folder) == 3, "no partial file is left behind");

   frame.depth = nullptr;
   frame.present_index = 4243;

   expect(ps_fx_input_dump_write(folder.string(), "nodepth", frame), "a frame without depth is written");
   expect(fs::exists(folder / "nodepth.color.rgba8"), "its color file exists");
   expect(!fs::exists(folder / "nodepth.depth.f32"), "it has no depth file");
   expect(contains(read_text(folder / "nodepth.json"), "missing for this present"), "its json says depth is missing");

   frame.depth = depth.data();
   frame.present_index = 4244;

   expect(ps_fx_input_dump_write(folder.string(), "live1", frame), "the same name can be written again");
   expect(contains(read_text(folder / "live1.json"), "\"presentIndex\": 4244"), "the second dump replaces the first");
}

void check_rejections(const fs::path &root) {
   const std::vector<uint8_t> bgra(16, 7);
   const fs::path folder = root / "rejected";

   PSFXInputDumpFrame frame;
   frame.width = 2;
   frame.height = 2;
   frame.bgra = bgra.data();

   expect(!ps_fx_input_dump_write(folder.string(), "../escape", frame), "a name with a path in it is refused");
   expect(!ps_fx_input_dump_write(folder.string(), "", frame), "an empty name is refused");
   expect(!fs::exists(root / "escape.color.rgba8"), "nothing was written beside the folder");

   PSFXInputDumpFrame empty = frame;
   empty.width = 0;

   expect(!ps_fx_input_dump_write(folder.string(), "empty", empty), "a frame without a size is refused");

   PSFXInputDumpFrame no_pixels = frame;
   no_pixels.bgra = nullptr;

   expect(!ps_fx_input_dump_write(folder.string(), "nopixels", no_pixels), "a frame without pixels is refused");
}

}  // namespace

int main() {
   fs::path root = fs::temp_directory_path() / ("prismshade_fx_input_dump_" + std::to_string(getpid()));

   fs::remove_all(root);
   fs::create_directories(root);

   check_names();
   check_write(root);
   check_rejections(root);

   fs::remove_all(root);

   if (g_failures != 0) {
      std::fprintf(stderr, "%d check(s) failed\n", g_failures);

      return 1;
   }

   std::printf("fx input dump checks passed\n");

   return 0;
}
