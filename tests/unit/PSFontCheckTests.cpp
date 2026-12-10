#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <initializer_list>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

#include "PSFontCheck.h"

// The patched rasterizer itself, for the cases PSFontCheck leaves to it.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#include "imstb_truetype.h"
#pragma clang diagnostic pop

// The overlay's check of font files before ImGui's rasterizer reads them. Each
// refusal starts from a small font the check reads and breaks one structure.
// The rasterizer tests cover the stb_truetype changes in
// third_party/imgui/PATCHES.md; under the asan profile a read past an
// allocation stops the run.

namespace {

int g_failures = 0;

void expect(bool condition, const std::string &message) {
   if (condition) {
      return;
   }

   std::fprintf(stderr, "FAIL: %s\n", message.c_str());
   g_failures++;
}

using Bytes = std::vector<uint8_t>;

void put16(Bytes &bytes, uint32_t value) {
   bytes.push_back(uint8_t(value >> 8));
   bytes.push_back(uint8_t(value));
}

void put32(Bytes &bytes, uint32_t value) {
   put16(bytes, value >> 16);
   put16(bytes, value);
}

void set16(Bytes &bytes, size_t offset, uint32_t value) {
   bytes[offset] = uint8_t(value >> 8);
   bytes[offset + 1] = uint8_t(value);
}

void set32(Bytes &bytes, size_t offset, uint32_t value) {
   set16(bytes, offset, value >> 16);
   set16(bytes, offset + 2, value);
}

uint32_t get32(const Bytes &bytes, size_t offset) {
   return uint32_t(bytes[offset]) << 24 | uint32_t(bytes[offset + 1]) << 16 | uint32_t(bytes[offset + 2]) << 8 |
          uint32_t(bytes[offset + 3]);
}

void append(Bytes &bytes, const Bytes &more) {
   bytes.insert(bytes.end(), more.begin(), more.end());
}

Bytes glyph_header(int16_t contours, int16_t x_min, int16_t y_min, int16_t x_max, int16_t y_max) {
   Bytes glyph;

   for (int16_t value : {contours, x_min, y_min, x_max, y_max}) {
      put16(glyph, uint16_t(value));
   }

   return glyph;
}

// One contour of four on-curve points with 16-bit coordinates.
Bytes square_glyph() {
   Bytes glyph = glyph_header(1, 0, 0, 500, 700);

   put16(glyph, 3);
   put16(glyph, 0);

   for (int point = 0; point < 4; point++) {
      glyph.push_back(0x01);
   }

   for (int x : {0, 500, 0, -500}) {
      put16(glyph, uint16_t(x));
   }

   for (int y : {0, 0, 700, 0}) {
      put16(glyph, uint16_t(y));
   }

   return glyph;
}

Bytes compound_glyph(std::initializer_list<uint16_t> parts, uint16_t placement = 0x0002) {
   Bytes glyph = glyph_header(-1, 0, 0, 500, 700);
   size_t remaining = parts.size();

   for (uint16_t part : parts) {
      remaining--;
      put16(glyph, placement | (remaining > 0 ? 0x0020 : 0));
      put16(glyph, part);
      glyph.push_back(0);
      glyph.push_back(0);
   }

   return glyph;
}

Bytes compound_glyph_repeating(uint16_t part, size_t count) {
   Bytes glyph = glyph_header(-1, 0, 0, 500, 700);

   for (size_t index = 0; index < count; index++) {
      bool is_last = index + 1 == count;

      put16(glyph, 0x0002 | (is_last ? 0 : 0x0020));
      put16(glyph, part);
      glyph.push_back(0);
      glyph.push_back(0);
   }

   return glyph;
}

// Format 4 with two segments: 'A' and 'B' to glyphs 1 and 2, and the closing
// 0xFFFF segment. The search header is the one the specification derives.
Bytes segment_map(uint16_t first_glyph = 1) {
   Bytes map;

   put16(map, 4);
   put16(map, 32);
   put16(map, 0);
   put16(map, 4);
   put16(map, 4);
   put16(map, 1);
   put16(map, 0);
   put16(map, 0x0042);
   put16(map, 0xFFFF);
   put16(map, 0);
   put16(map, 0x0041);
   put16(map, 0xFFFF);
   put16(map, uint16_t(first_glyph - 0x41));
   put16(map, 1);
   put16(map, 0);
   put16(map, 0);

   return map;
}

constexpr size_t kSegmentRangeShift = 12;
constexpr size_t kSecondRangeOffset = 30;

// Format 12 with one group of characters.
Bytes group_map(uint32_t first_character, uint32_t last_character, uint32_t first_glyph) {
   Bytes map;

   put16(map, 12);
   put16(map, 0);
   put32(map, 28);
   put32(map, 0);
   put32(map, 1);
   put32(map, first_character);
   put32(map, last_character);
   put32(map, first_glyph);

   return map;
}

struct TestFont {
   uint16_t units_per_em = 1000;
   int16_t ascent = 800;
   int16_t descent = -200;
   int metric_count = -1;  // as many as glyphs
   uint16_t location_format = 0;
   uint16_t map_platform = 3;
   uint16_t map_encoding = 1;
   std::vector<Bytes> glyphs = {Bytes(), square_glyph(), compound_glyph({1})};
   Bytes character_map = segment_map();
   // CFF outlines replace the glyf and loca tables when set.
   Bytes cff;
   Bytes kerning;

   // The font's tables start at `base`, where a collection's header ends.
   Bytes build(size_t base = 0) const {
      uint16_t glyph_count = uint16_t(glyphs.size());
      uint16_t metrics = metric_count < 0 ? glyph_count : uint16_t(metric_count);
      std::vector<std::pair<std::string, Bytes>> tables;

      Bytes head(54, 0);
      set32(head, 0, 0x00010000);
      set32(head, 12, 0x5F0F3CF5);
      set16(head, 18, units_per_em);
      set16(head, 50, location_format);

      Bytes hhea(36, 0);
      set32(hhea, 0, 0x00010000);
      set16(hhea, 4, uint16_t(ascent));
      set16(hhea, 6, uint16_t(descent));
      set16(hhea, 34, metrics);

      Bytes maxp;
      put32(maxp, 0x00005000);
      put16(maxp, glyph_count);

      Bytes hmtx;

      for (size_t glyph = 0; glyph < glyph_count; glyph++) {
         if (glyph < metrics) {
            put16(hmtx, 500);
         }

         put16(hmtx, 0);
      }

      Bytes cmap;
      put16(cmap, 0);
      put16(cmap, 1);
      put16(cmap, map_platform);
      put16(cmap, map_encoding);
      put32(cmap, 12);
      append(cmap, character_map);

      tables.push_back({"cmap", cmap});
      tables.push_back({"head", head});
      tables.push_back({"hhea", hhea});
      tables.push_back({"hmtx", hmtx});
      tables.push_back({"maxp", maxp});

      if (!kerning.empty()) {
         tables.push_back({"kern", kerning});
      }

      if (cff.empty()) {
         Bytes glyf;
         Bytes loca;

         for (const Bytes &glyph : glyphs) {
            location_format == 0 ? put16(loca, uint32_t(glyf.size() / 2)) : put32(loca, uint32_t(glyf.size()));
            append(glyf, glyph);

            if (glyf.size() % 2 != 0) {
               glyf.push_back(0);
            }
         }

         location_format == 0 ? put16(loca, uint32_t(glyf.size() / 2)) : put32(loca, uint32_t(glyf.size()));

         tables.push_back({"glyf", glyf});
         tables.push_back({"loca", loca});
      } else {
         tables.push_back({"CFF ", cff});
      }

      Bytes font;
      put32(font, cff.empty() ? 0x00010000 : 0x4F54544F);
      put16(font, uint16_t(tables.size()));
      put16(font, 0);
      put16(font, 0);
      put16(font, 0);

      size_t offset = base + 12 + 16 * tables.size();

      for (const auto &table : tables) {
         font.insert(font.end(), table.first.begin(), table.first.end());
         put32(font, 0);
         put32(font, uint32_t(offset));
         put32(font, uint32_t(table.second.size()));
         offset += (table.second.size() + 3) / 4 * 4;
      }

      for (const auto &table : tables) {
         append(font, table.second);

         while (font.size() % 4 != 0) {
            font.push_back(0);
         }
      }

      return font;
   }
};

size_t directory_entry(const Bytes &font, const char *tag, size_t base = 0) {
   size_t table_count = size_t(font[base + 4]) << 8 | font[base + 5];

   for (size_t index = 0; index < table_count; index++) {
      size_t entry = base + 12 + 16 * index;

      if (memcmp(font.data() + entry, tag, 4) == 0) {
         return entry;
      }
   }

   std::fprintf(stderr, "test font has no %s table\n", tag);
   return 0;
}

size_t table_offset(const Bytes &font, const char *tag) {
   return get32(font, directory_entry(font, tag) + 8);
}

size_t table_length(const Bytes &font, const char *tag) {
   return get32(font, directory_entry(font, tag) + 12);
}

PSFontCheck check(const Bytes &font) {
   return ps_font_check(font.data(), font.size());
}

bool readable(const Bytes &font) {
   return check(font).readable;
}

bool refused_because(const Bytes &font, const std::string &problem) {
   PSFontCheck result = check(font);

   if (result.readable) {
      return false;
   }

   if (problem != result.problem) {
      std::fprintf(stderr, "   refused instead because %s\n", result.problem);
      return false;
   }

   return true;
}

Bytes read_file(const std::string &path) {
   std::ifstream file(path, std::ios::binary);

   return Bytes((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
}

void test_reads_a_well_formed_truetype_font() {
   TestFont font;
   PSFontCheck result = check(font.build());

   expect(result.readable, "the test font is readable");
   expect(result.problem[0] == '\0', "a readable font has no problem");

   font.location_format = 1;
   expect(readable(font.build()), "the test font with 32-bit glyph locations is readable");
}

void test_refuses_the_audits_sixteen_byte_font() {
   // A TrueType signature and ten tables, but no room for their directory.
   Bytes font = {0x00, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00};

   expect(refused_because(font, "the table directory ends past the end of the file"),
          "a directory larger than the file is refused before stb_truetype searches it");
}

void test_refuses_files_that_are_not_fonts() {
   Bytes text = {'h', 'e', 'l', 'l', 'o', ' ', 'w', 'o', 'r', 'l', 'd', '!', '!'};

   expect(refused_because(text, "the font has an unknown format"), "a stray file is refused");
   expect(refused_because(Bytes(8, 0), "the file is too short to be a font"), "an eight-byte file is refused");
   expect(!ps_font_check(nullptr, 0).readable, "no data is refused");
}

void test_refuses_a_table_that_ends_past_the_file() {
   Bytes font = TestFont().build();
   set32(font, directory_entry(font, "glyf") + 12, 0x00FFFFFF);

   expect(refused_because(font, "the glyf table ends past the end of the file"), "a glyf table past the file");
}

void test_refuses_a_font_missing_a_table_the_rasterizer_needs() {
   Bytes font = TestFont().build();
   memcpy(font.data() + directory_entry(font, "hmtx"), "xxxx", 4);

   expect(refused_because(font, "the font has no hmtx table"), "a font without horizontal metrics");
}

void test_refuses_a_kerning_table_past_the_file() {
   TestFont font;
   font.kerning = Bytes(8, 0);
   Bytes bytes = font.build();

   expect(readable(bytes), "a font with a kerning table is readable");

   // stb_truetype looks the table up when it sets the font up.
   set32(bytes, directory_entry(bytes, "kern") + 8, 0x80000000);
   expect(refused_because(bytes, "a kerning table ends past the end of the file"), "a kern table past the file");
}

void test_refuses_glyph_locations_past_the_glyph_table() {
   Bytes font = TestFont().build();
   size_t last_location = table_offset(font, "loca") + table_length(font, "loca") - 2;
   set16(font, last_location, uint32_t(table_length(font, "glyf") / 2 + 2));

   expect(refused_because(font, "a glyph ends past the glyph table"), "the last glyph ends past glyf");
}

void test_refuses_glyph_locations_that_go_backwards() {
   Bytes font = TestFont().build();
   size_t locations = table_offset(font, "loca");
   set16(font, locations + 2, 30);

   expect(refused_because(font, "the glyph locations go backwards"), "a glyph that ends before it starts");
}

void test_refuses_too_few_glyph_locations() {
   Bytes font = TestFont().build();
   set32(font, directory_entry(font, "loca") + 12, 4);

   expect(refused_because(font, "the glyph locations are shorter than the glyphs need"),
          "a location table without an end for every glyph");
}

void test_refuses_a_glyph_whose_points_are_cut_off() {
   TestFont font;
   font.glyphs[1].resize(font.glyphs[1].size() - 2);

   expect(refused_because(font.build(), "a glyph's points are cut off"), "the last y coordinate is missing");
}

void test_refuses_a_glyph_whose_instructions_run_past_it() {
   TestFont font;
   set16(font.glyphs[1], 12, 1000);

   expect(refused_because(font.build(), "a glyph's points are cut off"), "instructions longer than the glyph");
}

void test_refuses_a_glyph_shorter_than_its_header() {
   TestFont font;
   font.glyphs[1] = Bytes(6, 0);
   font.glyphs[1][1] = 1;

   expect(refused_because(font.build(), "a glyph is shorter than its header"), "a six-byte glyph");
}

void test_refuses_a_contour_list_past_the_glyph() {
   TestFont font;
   font.glyphs[1] = glyph_header(400, 0, 0, 10, 10);

   expect(refused_because(font.build(), "a glyph's contours are cut off"), "four hundred contours in ten bytes");
}

void test_refuses_a_compound_glyph_that_contains_itself() {
   TestFont font;
   font.glyphs = {Bytes(), square_glyph(), compound_glyph({1, 2})};

   expect(refused_because(font.build(), "a compound glyph contains itself"), "a glyph drawing itself");

   font.glyphs = {Bytes(), compound_glyph({2}), compound_glyph({1})};
   expect(refused_because(font.build(), "a compound glyph contains itself"), "two glyphs drawing each other");
}

void test_limits_how_deeply_compound_glyphs_nest() {
   TestFont font;
   font.glyphs = {Bytes(), square_glyph()};

   for (uint16_t level = 1; level <= 16; level++) {
      font.glyphs.push_back(compound_glyph({uint16_t(level)}));
   }

   expect(readable(font.build()), "sixteen levels of compound glyphs are readable");

   font.glyphs.push_back(compound_glyph({17}));
   expect(refused_because(font.build(), "compound glyphs nest more than 16 deep"), "seventeen levels are refused");
}

void test_refuses_compound_glyphs_that_multiply_past_the_point_limit() {
   TestFont font;
   font.glyphs = {Bytes(), square_glyph(), compound_glyph_repeating(1, 64), compound_glyph_repeating(2, 64),
                  compound_glyph_repeating(3, 64)};

   expect(refused_because(font.build(), "a compound glyph has more points than the rasterizer allows"),
          "a glyph of 64 x 64 x 64 squares");
}

void test_refuses_a_part_placed_by_matching_points() {
   TestFont font;
   font.glyphs[2] = compound_glyph({1}, 0x0000);

   expect(refused_because(font.build(), "a compound glyph places a part by matching points"),
          "stb_truetype cannot place parts by points");
}

void test_reads_a_compound_part_the_font_does_not_have() {
   TestFont font;
   font.glyphs[2] = compound_glyph({1, 40});

   expect(readable(font.build()), "stb_truetype draws nothing for a part beyond the glyphs");
}

void test_refuses_a_character_mapped_to_a_missing_glyph() {
   TestFont font;
   font.character_map = segment_map(2);

   expect(refused_because(font.build(), "the character map names a glyph the font does not have"),
          "'B' mapped to glyph 3 of 3");
}

void test_refuses_a_search_header_that_reaches_past_the_segments() {
   TestFont font;
   set16(font.character_map, kSegmentRangeShift, 8);

   expect(refused_because(font.build(), "the character map's search header reaches past its segments"),
          "a range shift beyond the segment ends");

   font.character_map = segment_map();
   set16(font.character_map, 8, 64);
   set16(font.character_map, 10, 6);
   expect(refused_because(font.build(), "the character map's search header reaches past its segments"),
          "a search range larger than the segments");
}

void test_refuses_a_segment_glyph_list_past_the_map() {
   TestFont font;
   set16(font.character_map, kSecondRangeOffset, 4000);

   expect(refused_because(font.build(), "the character map's glyphs end past its table"),
          "the 0xFFFF segment reads its glyph past the table");
}

void test_reads_and_checks_group_maps() {
   TestFont font;
   font.character_map = group_map(0x41, 0x42, 1);

   expect(readable(font.build()), "a format 12 map to glyphs 1 and 2");

   font.character_map = group_map(0x41, 0x5A, 1);
   expect(refused_because(font.build(), "the character map names a glyph the font does not have"),
          "26 characters mapped onto 3 glyphs");

   font.character_map = group_map(0x41, 0x42, 1);
   set32(font.character_map, 12, 0x10000000);
   expect(refused_because(font.build(), "the character map's groups end past its table"),
          "a group count beyond the table");

   font.character_map = group_map(0x41, 0x80000000, 1);
   expect(refused_because(font.build(), "the character map has characters beyond Unicode"),
          "a group reaching past U+10FFFF");
}

void test_refuses_a_font_without_basic_latin_characters() {
   TestFont font;
   font.character_map = group_map(0x100, 0x101, 1);

   expect(refused_because(font.build(), "the font has no characters from U+0020 to U+007E"),
          "ImGui's lookup table needs at least one of the characters the overlay bakes");
}

void test_refuses_character_maps_the_rasterizer_cannot_read() {
   TestFont font;
   font.map_encoding = 0;

   expect(refused_because(font.build(), "the font has no Unicode character map"), "a symbol font");

   font.map_encoding = 1;
   set16(font.character_map, 0, 2);
   expect(refused_because(font.build(), "the character map has format 2, which the rasterizer cannot read"),
          "stb_truetype asserts on format 2");
}

void test_refuses_metrics_that_break_scaling() {
   TestFont font;
   font.metric_count = 0;
   expect(refused_because(font.build(), "the font has no horizontal metrics"), "no horizontal metrics");

   font = TestFont();
   Bytes short_metrics = font.build();
   set32(short_metrics, directory_entry(short_metrics, "hmtx") + 12, 4);
   expect(refused_because(short_metrics, "the horizontal metrics are shorter than the glyphs need"),
          "metrics for one glyph of three");

   font = TestFont();
   font.ascent = 0;
   font.descent = 0;
   expect(refused_because(font.build(), "the font's ascent is not above its descent"),
          "a zero line height divides by zero");

   font = TestFont();
   font.units_per_em = 0;
   expect(refused_because(font.build(), "the font's units per em are outside 16 to 16384"), "zero units per em");
}

Bytes collection_holding(const TestFont &font, uint32_t font_count) {
   Bytes collection = {'t', 't', 'c', 'f'};
   put32(collection, 0x00010000);
   put32(collection, font_count);
   put32(collection, 16);
   append(collection, font.build(16));

   return collection;
}

void test_reads_a_font_inside_a_collection() {
   expect(readable(collection_holding(TestFont(), 1)), "a collection of one test font");
}

void test_refuses_collections_without_a_readable_font() {
   expect(refused_because(collection_holding(TestFont(), 0), "the font collection holds no fonts"),
          "a collection of no fonts");

   Bytes past_the_file = collection_holding(TestFont(), 1);
   set32(past_the_file, 12, uint32_t(past_the_file.size() + 40));
   expect(refused_because(past_the_file, "the font's header ends past the end of the file"),
          "a collection whose font starts past the file");
}

// A CFF table with one name, a top dictionary that only locates the
// charstrings, and the given global subroutines and charstrings.
Bytes cff_index(const std::vector<Bytes> &items) {
   Bytes index;
   put16(index, uint32_t(items.size()));

   if (items.empty()) {
      return index;
   }

   index.push_back(4);

   uint32_t offset = 1;
   put32(index, offset);

   for (const Bytes &item : items) {
      offset += uint32_t(item.size());
      put32(index, offset);
   }

   for (const Bytes &item : items) {
      append(index, item);
   }

   return index;
}

Bytes cff_number(int value) {
   return {28, uint8_t(value >> 8), uint8_t(value)};
}

Bytes charstring(std::initializer_list<Bytes> parts) {
   Bytes bytes;

   for (const Bytes &part : parts) {
      append(bytes, part);
   }

   return bytes;
}

const Bytes kRmoveto = {21};
const Bytes kRlineto = {5};
const Bytes kCallGlobal = {29};
const Bytes kReturn = {11};
const Bytes kEndchar = {14};

Bytes cff_table(const std::vector<Bytes> &charstrings, const std::vector<Bytes> &global_subroutines) {
   Bytes header = {1, 0, 4, 4};
   Bytes names = cff_index({{'A'}});
   Bytes strings = cff_index({});
   Bytes subroutines = cff_index(global_subroutines);
   size_t top_size = cff_index({Bytes(4)}).size();
   size_t charstrings_offset = header.size() + names.size() + top_size + strings.size() + subroutines.size();

   Bytes top = cff_number(int(charstrings_offset));
   top.push_back(17);

   Bytes table = header;
   append(table, names);
   append(table, cff_index({top}));
   append(table, strings);
   append(table, subroutines);
   append(table, cff_index(charstrings));

   return table;
}

Bytes square_charstring() {
   return charstring({cff_number(0), cff_number(0), kRmoveto, cff_number(500), cff_number(0), kRlineto, cff_number(0),
                      cff_number(700), kRlineto, cff_number(-500), cff_number(0), kRlineto, kEndchar});
}

// Glyph 2 calls ten levels of subroutines sixteen times each, 16^9 calls;
// glyph 3 draws a line 6,000,000 units long.
TestFont cff_font() {
   std::vector<Bytes> subroutines;

   for (int level = 0; level < 9; level++) {
      Bytes subroutine;

      for (int call = 0; call < 16; call++) {
         append(subroutine, cff_number(level + 1 - 107));
         append(subroutine, kCallGlobal);
      }

      append(subroutine, kReturn);
      subroutines.push_back(subroutine);
   }

   subroutines.push_back(charstring({cff_number(1), cff_number(1), kRlineto, kReturn}));

   Bytes far_line = charstring({cff_number(0), cff_number(0), kRmoveto});

   for (int segment = 0; segment < 200; segment++) {
      append(far_line, charstring({cff_number(30000), cff_number(0), kRlineto}));
   }

   append(far_line, kEndchar);

   TestFont font;
   font.glyphs.resize(4);
   font.cff = cff_table({kEndchar, square_charstring(),
                         charstring({cff_number(-107), kCallGlobal, kEndchar}), far_line},
                        subroutines);

   return font;
}

struct Rasterizer {
   Bytes font;
   stbtt_fontinfo info = {};
   bool ready = false;

   explicit Rasterizer(Bytes bytes) : font(std::move(bytes)) {
      ready = stbtt_InitFont(&info, font.data(), stbtt_GetFontOffsetForIndex(font.data(), 0)) != 0;
   }
};

void test_reads_cff_fonts_and_refuses_ones_stb_cannot_set_up() {
   expect(readable(cff_font().build()), "the CFF test font is readable");

   TestFont font = cff_font();
   font.cff = Bytes(16, 0);
   font.cff[0] = 1;
   font.cff[2] = 4;
   expect(refused_because(font.build(), "the rasterizer cannot set the font up"),
          "a CFF table without charstrings");

   Bytes past_the_file = cff_font().build();
   set32(past_the_file, directory_entry(past_the_file, "CFF ") + 12, 0x00FFFFFF);
   expect(refused_because(past_the_file, "the CFF table ends past the end of the file"), "a CFF table past the file");
}

void test_cff_reads_stay_inside_the_table() {
   Bytes font = cff_font().build();
   size_t entry = directory_entry(font, "CFF ");

   // The charstrings now lie outside the length the directory records.
   set32(font, entry + 12, 40);

   Rasterizer rasterizer(font);
   int x0 = 0;
   int y0 = 0;
   int x1 = 0;
   int y1 = 0;

   // For CFF fonts the box is all the call reports; an outline that cannot
   // be run has an empty one.
   expect(rasterizer.ready, "the font still sets up");
   stbtt_GetGlyphBox(&rasterizer.info, 1, &x0, &y0, &x1, &y1);
   expect(x1 == 0 && y1 == 0, "charstrings past the CFF table's length are not read");
}

void test_cff_glyphs_stop_after_the_step_limit() {
   Rasterizer rasterizer(cff_font().build());
   int x0 = 0;
   int y0 = 0;
   int x1 = 0;
   int y1 = 0;

   expect(rasterizer.ready, "the CFF test font sets up");
   stbtt_GetGlyphBox(&rasterizer.info, 1, &x0, &y0, &x1, &y1);
   expect(x1 == 500 && y1 == 700, "the square's box comes from its outline");

   // Without the limit this call does not return in any reasonable time, and
   // then has a box of 16^9 short lines.
   stbtt_GetGlyphBox(&rasterizer.info, 2, &x0, &y0, &x1, &y1);
   expect(x1 == 0 && y1 == 0, "the subroutine bomb stops with no outline");
}

void test_cff_coordinates_stay_in_the_vertex_range() {
   Rasterizer rasterizer(cff_font().build());
   int x0 = 0;
   int y0 = 0;
   int x1 = 0;
   int y1 = 0;

   stbtt_GetGlyphBox(&rasterizer.info, 3, &x0, &y0, &x1, &y1);
   expect(x1 == 32767, "a line 6,000,000 units long ends at the edge of the vertex range");
}

void test_draws_a_contour_that_starts_off_the_curve_on_the_last_point() {
   TestFont font;
   Bytes glyph = glyph_header(1, 100, 100, 100, 100);
   put16(glyph, 0);
   put16(glyph, 0);
   glyph.push_back(0x00);
   put16(glyph, 100);
   put16(glyph, 100);
   font.glyphs[1] = glyph;

   Bytes bytes = font.build();
   expect(readable(bytes), "a one-point contour off the curve is readable");

   Rasterizer rasterizer(bytes);
   stbtt_vertex *vertices = nullptr;
   int count = stbtt_GetGlyphShape(&rasterizer.info, 1, &vertices);

   expect(count == 2 && vertices[0].type == STBTT_vmove && vertices[0].x == 100,
          "the contour starts at its only point");
   stbtt_FreeShape(&rasterizer.info, vertices);
}

void test_compound_parts_stay_in_the_vertex_range() {
   TestFont font;
   Bytes glyph = glyph_header(-1, 0, 0, 500, 700);

   // The square moved 32,700 units right, by 16-bit offsets.
   put16(glyph, 0x0003);
   put16(glyph, 1);
   put16(glyph, 32700);
   put16(glyph, 0);
   font.glyphs[2] = glyph;

   Rasterizer rasterizer(font.build());
   stbtt_vertex *vertices = nullptr;
   int count = stbtt_GetGlyphShape(&rasterizer.info, 2, &vertices);
   int furthest = -32768;

   for (int index = 0; index < count; index++) {
      furthest = std::max(furthest, int(vertices[index].x));
   }

   expect(count > 0 && furthest == 32767, "a part moved past the vertex range ends at its edge");
   stbtt_FreeShape(&rasterizer.info, vertices);
}

void test_gives_an_inside_out_glyph_box_no_pixels() {
   TestFont font;
   set16(font.glyphs[1], 2, 500);
   set16(font.glyphs[1], 4, 700);
   set16(font.glyphs[1], 6, 0);
   set16(font.glyphs[1], 8, 0);

   Bytes bytes = font.build();
   expect(readable(bytes), "a glyph whose box is inside out is readable");

   Rasterizer rasterizer(bytes);
   int x0 = -1;
   int y0 = -1;
   int x1 = -1;
   int y1 = -1;

   stbtt_GetGlyphBitmapBox(&rasterizer.info, 1, 0.05f, 0.05f, &x0, &y0, &x1, &y1);
   expect(x0 == 0 && y0 == 0 && x1 == 0 && y1 == 0, "it gets an empty bitmap, as a space does");
}

void test_reads_the_bundled_fonts() {
   const char *bundled[] = {
      "/third_party/pixeloperator/PixelOperator.ttf",
      "/third_party/pixeloperator/PixelOperatorMono.ttf",
      "/third_party/roboto/Roboto-Regular.ttf",
      "/third_party/roboto/Roboto-Medium.ttf",
      "/third_party/materialicons/MaterialIconsOutlined-Regular.otf",
   };

   for (const char *path : bundled) {
      Bytes font = read_file(std::string(PS_SOURCE_DIRECTORY) + path);
      PSFontCheck result = check(font);

      expect(!font.empty() && result.readable, std::string(path) + " is readable: " + result.problem);
   }
}

// The overlay's default font is read from the system, through the same check.
void test_reads_the_system_interface_font() {
   Bytes font = read_file("/System/Library/Fonts/SFNS.ttf");

   if (font.empty()) {
      std::printf("SKIP: /System/Library/Fonts/SFNS.ttf is not on this Mac\n");
      return;
   }

   PSFontCheck result = check(font);
   expect(result.readable, std::string("SFNS.ttf is readable: ") + result.problem);
}

}  // namespace

int main() {
   test_reads_a_well_formed_truetype_font();
   test_refuses_the_audits_sixteen_byte_font();
   test_refuses_files_that_are_not_fonts();
   test_refuses_a_table_that_ends_past_the_file();
   test_refuses_a_font_missing_a_table_the_rasterizer_needs();
   test_refuses_a_kerning_table_past_the_file();
   test_refuses_glyph_locations_past_the_glyph_table();
   test_refuses_glyph_locations_that_go_backwards();
   test_refuses_too_few_glyph_locations();
   test_refuses_a_glyph_whose_points_are_cut_off();
   test_refuses_a_glyph_whose_instructions_run_past_it();
   test_refuses_a_glyph_shorter_than_its_header();
   test_refuses_a_contour_list_past_the_glyph();
   test_refuses_a_compound_glyph_that_contains_itself();
   test_limits_how_deeply_compound_glyphs_nest();
   test_refuses_compound_glyphs_that_multiply_past_the_point_limit();
   test_refuses_a_part_placed_by_matching_points();
   test_reads_a_compound_part_the_font_does_not_have();
   test_refuses_a_character_mapped_to_a_missing_glyph();
   test_refuses_a_search_header_that_reaches_past_the_segments();
   test_refuses_a_segment_glyph_list_past_the_map();
   test_reads_and_checks_group_maps();
   test_refuses_a_font_without_basic_latin_characters();
   test_refuses_character_maps_the_rasterizer_cannot_read();
   test_refuses_metrics_that_break_scaling();
   test_reads_a_font_inside_a_collection();
   test_refuses_collections_without_a_readable_font();
   test_reads_cff_fonts_and_refuses_ones_stb_cannot_set_up();
   test_cff_reads_stay_inside_the_table();
   test_cff_glyphs_stop_after_the_step_limit();
   test_cff_coordinates_stay_in_the_vertex_range();
   test_draws_a_contour_that_starts_off_the_curve_on_the_last_point();
   test_compound_parts_stay_in_the_vertex_range();
   test_gives_an_inside_out_glyph_box_no_pixels();
   test_reads_the_bundled_fonts();
   test_reads_the_system_interface_font();

   if (g_failures > 0) {
      std::fprintf(stderr, "%d font check failure(s)\n", g_failures);
      return 1;
   }

   std::printf("font check tests passed\n");
   return 0;
}
