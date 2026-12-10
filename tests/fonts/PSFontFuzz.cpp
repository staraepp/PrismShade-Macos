#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <random>
#include <sstream>
#include <string>
#include <unistd.h>
#include <vector>

#include "PSFontCheck.h"
#include "imgui.h"

// The rasterizer ImGui uses, privately, to read every glyph and character a
// font has rather than the few the overlay bakes.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#include "imstb_truetype.h"
#pragma clang diagnostic pop

// Feeds randomly corrupted copies of real fonts to the overlay's font check
// (PSFontCheck.h), and every font it accepts to stb_truetype and to an ImGui
// atlas built the way the overlay builds one. Build it with the asan profile,
// where a memory error or undefined behavior stops the process; the input
// that caused it is left in the work folder as current.<extension>.
//
//   prismshade_font_fuzz --inputs <folder or list> [--seed N] [--iterations N] [--work <folder>]
//
// --inputs names the fonts to corrupt: a folder is searched recursively for
// .ttf, .otf and .ttc files, anything else is read as one path per line. Every
// input is first checked and read as it is, which shows the fonts the check
// refuses. Runs with the same seed and inputs corrupt the same way.

namespace fs = std::filesystem;

namespace {

// The overlay reads no font file larger than this (PSOverlayFonts.mm).
constexpr size_t kLargestFont = 16 * 1024 * 1024;

// Glyphs drawn per font, so large fonts do not dominate a run.
constexpr int kGlyphsDrawn = 2048;

struct Options {
   fs::path inputs;
   uint64_t seed = 1;
   long iterations = 1000;
   fs::path work;
};

using Bytes = std::string;

uint32_t read32(const Bytes &data, size_t offset) {
   return uint32_t(uint8_t(data[offset])) << 24 | uint32_t(uint8_t(data[offset + 1])) << 16 |
          uint32_t(uint8_t(data[offset + 2])) << 8 | uint32_t(uint8_t(data[offset + 3]));
}

void write16(Bytes &data, size_t offset, uint32_t value) {
   if (offset + 2 <= data.size()) {
      data[offset] = char(value >> 8);
      data[offset + 1] = char(value);
   }
}

void write32(Bytes &data, size_t offset, uint32_t value) {
   write16(data, offset, value >> 16);
   write16(data, offset + 2, value);
}

struct Mutator {
   std::mt19937_64 random;

   size_t below(size_t bound) {
      return bound == 0 ? 0 : size_t(random() % bound);
   }

   uint32_t interesting(size_t file_size) {
      const uint32_t values[] = {0u,     1u,     2u,          0x7Fu,       0x80u,       0xFFu,
                                 0x100u, 0x7FFFu, 0x8000u,    0xFFFFu,     0x10000u,    0x7FFFFFFFu,
                                 0x80000000u, 0xFFFFFFFFu, uint32_t(file_size), uint32_t(file_size + 1)};
      size_t count = sizeof(values) / sizeof(values[0]);

      return below(4) == 0 ? uint32_t(random()) : values[below(count)];
   }

   // Most of a font is glyph data. Its structure is in the table directory
   // and the tables' headers, so edits aim there more often than not.
   void mutate(Bytes &data, size_t edits) {
      for (size_t edit = 0; edit < edits && data.size() >= 16; edit++) {
         size_t font = data.compare(0, 4, "ttcf") == 0 ? read32(data, 12) : 0;
         bool has_directory = font + 12 <= data.size();
         size_t table_count = has_directory ? (size_t(uint8_t(data[font + 4])) << 8 | uint8_t(data[font + 5])) : 0;
         size_t entry = font + 12 + 16 * below(table_count);
         bool has_entry = table_count > 0 && entry + 16 <= data.size();

         switch (below(8)) {
            case 0:
               if (has_entry) {
                  write32(data, entry + 8 + 4 * below(2), interesting(data.size()));
               }
               break;
            case 1:
            case 2:
            case 3: {
               if (!has_entry) {
                  break;
               }

               size_t offset = read32(data, entry + 8);
               size_t length = read32(data, entry + 12);

               if (offset >= data.size() || length == 0) {
                  break;
               }

               size_t span = std::min(length, below(2) == 0 ? size_t(64) : length);
               size_t at = offset + below(span);

               below(2) == 0 ? write16(data, at, interesting(data.size())) : write32(data, at, interesting(data.size()));
               break;
            }
            case 4:
               data.resize(below(data.size()));
               break;
            case 5: {
               size_t at = below(data.size());
               data[at] = char(uint8_t(data[at]) ^ (1u << below(8)));
               break;
            }
            case 6: {
               size_t from = below(data.size());
               size_t to = below(data.size());
               size_t length = std::min({size_t(1 + below(64)), data.size() - from, data.size() - to});
               memmove(&data[to], &data[from], length);
               break;
            }
            default:
               write16(data, below(std::min(data.size(), size_t(512))), interesting(data.size()));
               break;
         }
      }
   }
};

Bytes read_file(const fs::path &path) {
   std::ifstream stream(path, std::ios::binary);
   std::stringstream buffer;
   buffer << stream.rdbuf();

   return buffer.str();
}

void write_file(const fs::path &path, const Bytes &data) {
   std::ofstream stream(path, std::ios::binary | std::ios::trunc);
   stream << data;
}

bool is_font_file(const fs::path &path) {
   std::string extension = path.extension().string();

   for (char &character : extension) {
      character = char(std::tolower(static_cast<unsigned char>(character)));
   }

   return extension == ".ttf" || extension == ".otf" || extension == ".ttc";
}

std::vector<fs::path> gather(const fs::path &source) {
   std::vector<fs::path> paths;
   std::error_code error;

   if (fs::is_directory(source, error)) {
      for (fs::recursive_directory_iterator it(source, fs::directory_options::skip_permission_denied, error), end;
           it != end; it.increment(error)) {
         bool wanted = it->is_regular_file(error) && is_font_file(it->path()) && it->file_size(error) <= kLargestFont;

         if (wanted) {
            paths.push_back(it->path());
         }
      }
   } else {
      std::ifstream list(source);
      std::string line;

      while (std::getline(list, line)) {
         if (!line.empty() && fs::file_size(line, error) <= kLargestFont) {
            paths.push_back(line);
         }
      }
   }

   std::sort(paths.begin(), paths.end());

   return paths;
}

// Every character and a window of glyphs through the calls ImGui makes, and a
// few glyphs into bitmaps.
void read_every_part(const Bytes &data, Mutator &mutator) {
   const unsigned char *bytes = reinterpret_cast<const unsigned char *>(data.data());
   stbtt_fontinfo info;

   if (!stbtt_InitFont(&info, bytes, stbtt_GetFontOffsetForIndex(bytes, 0))) {
      std::fprintf(stderr, "stb_truetype could not set up a font the check accepted\n");
      std::abort();
   }

   for (int codepoint = 0; codepoint <= 0x10FFFF; codepoint++) {
      int glyph = stbtt_FindGlyphIndex(&info, codepoint);

      if (glyph != 0) {
         int advance = 0;
         int bearing = 0;
         stbtt_GetGlyphHMetrics(&info, glyph, &advance, &bearing);
      }
   }

   int first = int(mutator.below(size_t(std::max(1, info.numGlyphs - kGlyphsDrawn))));
   int last = std::min(info.numGlyphs, first + kGlyphsDrawn);
   float scale = stbtt_ScaleForPixelHeight(&info, float(8 + mutator.below(40)));

   for (int glyph = first; glyph < last; glyph++) {
      stbtt_vertex *vertices = nullptr;
      int x0 = 0;
      int y0 = 0;
      int x1 = 0;
      int y1 = 0;

      stbtt_GetGlyphBox(&info, glyph, &x0, &y0, &x1, &y1);
      stbtt_GetGlyphShape(&info, glyph, &vertices);
      stbtt_FreeShape(&info, vertices);

      if (glyph % 64 == 0) {
         int width = 0;
         int height = 0;
         unsigned char *bitmap = stbtt_GetGlyphBitmap(&info, scale * 2.0f, scale, glyph, &width, &height, nullptr, nullptr);
         stbtt_FreeBitmap(bitmap, nullptr);
      }
   }
}

// The overlay's main font: anti-aliased, oversampled twice horizontally, with
// Latin characters, built into an atlas as the Metal backend asks for it.
void build_atlas(const Bytes &data, Mutator &mutator) {
   static const ImWchar kWideRanges[] = {0x0020, 0x024F, 0x0370, 0x03FF, 0x0400, 0x04FF, 0x2000, 0x206F, 0};

   ImFontAtlas atlas;
   ImFontConfig config;

   atlas.Flags |= ImFontAtlasFlags_NoBakedLines | ImFontAtlasFlags_NoMouseCursors;
   config.FontDataOwnedByAtlas = false;
   config.OversampleH = mutator.below(2) == 0 ? 1 : 2;
   config.OversampleV = 1;
   config.PixelSnapH = true;

   const ImWchar *ranges = mutator.below(4) == 0 ? kWideRanges : nullptr;
   float size = float(10 + mutator.below(40));

   atlas.AddFontFromMemoryTTF(const_cast<char *>(data.data()), int(data.size()), size, &config, ranges);

   if (!atlas.Build()) {
      std::fprintf(stderr, "ImGui could not build an atlas from a font the check accepted\n");
      std::abort();
   }

   unsigned char *pixels = nullptr;
   int width = 0;
   int height = 0;
   atlas.GetTexDataAsRGBA32(&pixels, &width, &height);
}

bool parse_options(int argc, char **argv, Options &options) {
   for (int index = 1; index < argc; index++) {
      std::string argument = argv[index];
      bool has_value = index + 1 < argc;

      if (!has_value) {
         return false;
      }

      std::string value = argv[++index];

      if (argument == "--inputs") {
         options.inputs = value;
      } else if (argument == "--seed") {
         options.seed = std::strtoull(value.c_str(), nullptr, 10);
      } else if (argument == "--iterations") {
         options.iterations = std::strtol(value.c_str(), nullptr, 10);
      } else if (argument == "--work") {
         options.work = value;
      } else {
         return false;
      }
   }

   return !options.inputs.empty();
}

}  // namespace

int main(int argc, char **argv) {
   Options options;

   if (!parse_options(argc, argv, options)) {
      std::fprintf(stderr, "usage: prismshade_font_fuzz --inputs <folder or list> [--seed N] [--iterations N]\n"
                           "       [--work <folder>]\n");

      return 2;
   }

   std::vector<fs::path> inputs = gather(options.inputs);

   if (inputs.empty()) {
      std::fprintf(stderr, "no fonts found in %s\n", options.inputs.c_str());

      return 2;
   }

   if (options.work.empty()) {
      options.work = fs::temp_directory_path() / ("ps_font_fuzz_" + std::to_string(getpid()));
   }

   std::error_code error;
   fs::create_directories(options.work, error);
   std::printf("%zu inputs, seed %llu, work folder %s\n", inputs.size(), static_cast<unsigned long long>(options.seed),
               options.work.c_str());
   std::fflush(stdout);

   Mutator mutator{std::mt19937_64(options.seed)};
   std::map<std::string, int> refusals;
   long readable_inputs = 0;

   for (const fs::path &input : inputs) {
      Bytes data = read_file(input);
      PSFontCheck check = ps_font_check(reinterpret_cast<const uint8_t *>(data.data()), data.size());

      write_file(options.work / "current.txt", input.string() + "\ninput\n");

      if (!check.readable) {
         std::printf("refused %s: %s\n", input.c_str(), check.problem);
         refusals[check.problem]++;
         continue;
      }

      readable_inputs++;
      read_every_part(data, mutator);
      build_atlas(data, mutator);
   }

   std::printf("%ld of %zu inputs readable\n", readable_inputs, inputs.size());
   std::fflush(stdout);

   long accepted = 0;

   for (long iteration = 0; iteration < options.iterations; iteration++) {
      const fs::path &original = inputs[mutator.below(inputs.size())];
      Bytes data = read_file(original);
      fs::path current = options.work / ("current" + original.extension().string());

      mutator.mutate(data, 1 + mutator.below(6));
      write_file(current, data);
      write_file(options.work / "current.txt", original.string() + "\n" + std::to_string(iteration) + "\n");

      PSFontCheck check = ps_font_check(reinterpret_cast<const uint8_t *>(data.data()), data.size());

      if (!check.readable) {
         refusals[check.problem]++;
         continue;
      }

      accepted++;
      read_every_part(data, mutator);
      build_atlas(data, mutator);
   }

   std::printf("%ld iterations, %ld accepted, no fault\n", options.iterations, accepted);

   for (const auto &refusal : refusals) {
      std::printf("%8d refused: %s\n", refusal.second, refusal.first.c_str());
   }

   return 0;
}
