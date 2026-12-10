#include "PSFontCheck.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <vector>

// stb_truetype's own setup decides whether a font's outlines can be read, so a
// private copy of it runs once the checks below have bounded every read it makes.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#include "imstb_truetype.h"
#pragma clang diagnostic pop

namespace {

// stb_truetype keeps offsets in int and refuses CFF buffers from 1 GiB.
constexpr size_t kLargestFile = 0x3FFFFFFF;

// Limits no real font reaches. A compound glyph is drawn by recursion, one
// level for each nesting, with all its parts' points in one allocation.
constexpr size_t kMostGlyphVertices = size_t(1) << 17;
constexpr int kDeepestCompound = 16;

constexpr uint32_t kLastCodepoint = 0x10FFFF;
constexpr size_t kCodepointsInPlane = 0x10000;

bool within(size_t offset, size_t length, size_t end) {
   return offset <= end && length <= end - offset;
}

struct Bytes {
   const uint8_t *data;
   size_t size;

   uint8_t u8(size_t offset) const {
      return data[offset];
   }

   uint16_t u16(size_t offset) const {
      return uint16_t(data[offset] << 8 | data[offset + 1]);
   }

   int16_t s16(size_t offset) const {
      return int16_t(u16(offset));
   }

   uint32_t u32(size_t offset) const {
      return uint32_t(data[offset]) << 24 | uint32_t(data[offset + 1]) << 16 | uint32_t(data[offset + 2]) << 8 |
             uint32_t(data[offset + 3]);
   }

   bool tag_is(size_t offset, const char *tag) const {
      return memcmp(data + offset, tag, 4) == 0;
   }
};

struct Table {
   size_t offset = 0;
   size_t length = 0;
   bool found = false;
};

enum class Visit {
   pending,
   visiting,
   done,
};

// What drawing a glyph costs stbtt_GetGlyphShape: the vertices it allocates,
// and for a compound glyph how many levels of parts it recurses through.
struct GlyphCost {
   size_t vertices = 0;
   int nesting = 0;
   size_t first_part = 0;
   size_t part_count = 0;
   Visit visit = Visit::done;
};

class Checker {
public:
   Checker(const uint8_t *data, size_t size) : file_{data, size} {
   }

   PSFontCheck run() {
      result_.readable = find_font() && find_tables() && check_metrics() && check_character_map() &&
                         check_outlines() && check_setup();

      return result_;
   }

private:
   bool refuse(const char *problem) {
      snprintf(result_.problem, sizeof(result_.problem), "%s", problem);

      return false;
   }

   bool refuse_missing_glyph() {
      return refuse("the character map names a glyph the font does not have");
   }

   bool find_font() {
      bool is_addressable = file_.size <= kLargestFile;
      bool has_header = file_.size >= 12;

      if (!is_addressable) {
         return refuse("the file is larger than the rasterizer can address");
      }

      if (!has_header) {
         return refuse("the file is too short to be a font");
      }

      if (file_.tag_is(0, "ttcf")) {
         uint32_t version = file_.u32(4);
         bool has_known_version = version == 0x00010000 || version == 0x00020000;
         int32_t font_count = int32_t(file_.u32(8));

         if (!has_known_version) {
            return refuse("the font collection has an unknown version");
         }

         if (font_count < 1 || file_.size < 16) {
            return refuse("the font collection holds no fonts");
         }

         font_ = file_.u32(12);
      }

      if (!within(font_, 12, file_.size)) {
         return refuse("the font's header ends past the end of the file");
      }

      bool has_truetype_outlines = file_.u32(font_) == 0x00010000 || file_.tag_is(font_, "true");
      bool has_cff_outlines = file_.tag_is(font_, "OTTO");

      if (!has_truetype_outlines && !has_cff_outlines) {
         return refuse("the font has an unknown format");
      }

      table_count_ = file_.u16(font_ + 4);

      if (!within(font_ + 12, 16 * size_t(table_count_), file_.size)) {
         return refuse("the table directory ends past the end of the file");
      }

      return true;
   }

   // The first entry with the tag, as stbtt__find_table reads the directory.
   // There a table at offset zero counts as missing.
   Table find_table(const char *tag) const {
      Table table;

      for (size_t index = 0; index < table_count_; index++) {
         size_t entry = font_ + 12 + 16 * index;

         if (file_.tag_is(entry, tag)) {
            table.offset = file_.u32(entry + 8);
            table.length = file_.u32(entry + 12);
            table.found = table.offset != 0;

            return table;
         }
      }

      return table;
   }

   bool check_table(const Table &table, const char *tag, size_t least_length) {
      char problem[sizeof(result_.problem)];

      if (!table.found) {
         snprintf(problem, sizeof(problem), "the font has no %s table", tag);
         return refuse(problem);
      }

      if (!within(table.offset, table.length, file_.size)) {
         snprintf(problem, sizeof(problem), "the %s table ends past the end of the file", tag);
         return refuse(problem);
      }

      if (table.length < least_length) {
         snprintf(problem, sizeof(problem), "the %s table is too short", tag);
         return refuse(problem);
      }

      return true;
   }

   bool find_tables() {
      cmap_ = find_table("cmap");
      head_ = find_table("head");
      hhea_ = find_table("hhea");
      hmtx_ = find_table("hmtx");
      maxp_ = find_table("maxp");
      glyf_ = find_table("glyf");
      loca_ = find_table("loca");
      cff_ = find_table("CFF ");

      bool has_tables = check_table(cmap_, "cmap", 4) && check_table(head_, "head", 54) &&
                        check_table(hhea_, "hhea", 36) && check_table(hmtx_, "hmtx", 0) &&
                        check_table(maxp_, "maxp", 6);

      if (!has_tables) {
         return false;
      }

      // stb_truetype looks these up too, though ImGui never reads them.
      Table kerning = find_table("kern");
      Table positioning = find_table("GPOS");
      bool kerning_is_inside = !kerning.found || within(kerning.offset, kerning.length, file_.size);
      bool positioning_is_inside = !positioning.found || within(positioning.offset, positioning.length, file_.size);

      if (!kerning_is_inside || !positioning_is_inside) {
         return refuse("a kerning table ends past the end of the file");
      }

      // stb_truetype reads TrueType outlines whenever a glyf table exists.
      if (glyf_.found) {
         return check_table(glyf_, "glyf", 0) && check_table(loca_, "loca", 0);
      }

      if (!cff_.found) {
         return refuse("the font has no TrueType or CFF outlines");
      }

      return check_table(cff_, "CFF", 4);
   }

   bool check_metrics() {
      uint16_t units_per_em = file_.u16(head_.offset + 18);
      int line_height = int(file_.s16(hhea_.offset + 4)) - int(file_.s16(hhea_.offset + 6));
      uint16_t metric_count = file_.u16(hhea_.offset + 34);

      location_format_ = file_.u16(head_.offset + 50);
      glyph_count_ = file_.u16(maxp_.offset + 4);

      if (units_per_em < 16 || units_per_em > 16384) {
         return refuse("the font's units per em are outside 16 to 16384");
      }

      // Glyphs are scaled by the pixel size over this height.
      if (line_height <= 0) {
         return refuse("the font's ascent is not above its descent");
      }

      if (metric_count == 0) {
         return refuse("the font has no horizontal metrics");
      }

      if (glyph_count_ == 0) {
         return refuse("the font has no glyphs");
      }

      size_t metrics_length = glyph_count_ <= metric_count
                                 ? 4 * size_t(glyph_count_)
                                 : 4 * size_t(metric_count) + 2 * size_t(glyph_count_ - metric_count);

      if (hmtx_.length < metrics_length) {
         return refuse("the horizontal metrics are shorter than the glyphs need");
      }

      return true;
   }

   // The character map stbtt_InitFont_internal picks: the last Windows Unicode
   // or Unicode one.
   bool check_character_map() {
      size_t table_end = cmap_.offset + cmap_.length;
      uint16_t map_count = file_.u16(cmap_.offset + 2);

      if (!within(cmap_.offset + 4, 8 * size_t(map_count), table_end)) {
         return refuse("the character map list ends past its table");
      }

      bool found = false;
      uint32_t chosen = 0;

      for (size_t index = 0; index < map_count; index++) {
         size_t record = cmap_.offset + 4 + 8 * index;
         uint16_t platform = file_.u16(record);
         uint16_t encoding = file_.u16(record + 2);
         bool is_windows_unicode = platform == 3 && (encoding == 1 || encoding == 10);
         bool is_unicode = platform == 0;

         if (!is_windows_unicode && !is_unicode) {
            continue;
         }

         chosen = file_.u32(record + 4);
         found = true;

         if (chosen >= cmap_.length) {
            return refuse("a character map starts past its table");
         }
      }

      if (!found) {
         return refuse("the font has no Unicode character map");
      }

      size_t map = cmap_.offset + chosen;

      if (!within(map, 2, table_end)) {
         return refuse("the character map's header is cut off");
      }

      uint16_t format = file_.u16(map);

      switch (format) {
         case 0:
            return check_byte_map(map, table_end);
         case 4:
            return check_segment_map(map, table_end);
         case 6:
            return check_trimmed_map(map, table_end);
         case 12:
         case 13:
            return check_group_map(map, table_end, format);
         default: {
            char problem[sizeof(result_.problem)];
            snprintf(problem, sizeof(problem), "the character map has format %u, which the rasterizer cannot read",
                     unsigned(format));

            return refuse(problem);
         }
      }
   }

   bool check_byte_map(size_t map, size_t end) {
      if (!within(map, 6, end)) {
         return refuse("the character map's header is cut off");
      }

      // stbtt_FindGlyphIndex reads as many glyph bytes as the length allows.
      uint16_t length = file_.u16(map + 2);
      size_t glyph_bytes = length > 6 ? size_t(length) - 6 : 0;

      if (!within(map + 6, glyph_bytes, end)) {
         return refuse("the character map's glyphs end past its table");
      }

      for (size_t index = 0; index < glyph_bytes; index++) {
         if (file_.u8(map + 6 + index) >= glyph_count_) {
            return refuse_missing_glyph();
         }
      }

      return true;
   }

   bool check_trimmed_map(size_t map, size_t end) {
      if (!within(map, 10, end)) {
         return refuse("the character map's header is cut off");
      }

      size_t glyph_count = file_.u16(map + 8);

      if (!within(map + 10, 2 * glyph_count, end)) {
         return refuse("the character map's glyphs end past its table");
      }

      for (size_t index = 0; index < glyph_count; index++) {
         if (file_.u16(map + 10 + 2 * index) >= glyph_count_) {
            return refuse_missing_glyph();
         }
      }

      return true;
   }

   bool check_segment_map(size_t map, size_t end) {
      if (!within(map, 14, end)) {
         return refuse("the character map's header is cut off");
      }

      size_t segment_count = file_.u16(map + 6) >> 1;
      uint16_t search_range = uint16_t(file_.u16(map + 8) >> 1);
      uint16_t entry_selector = file_.u16(map + 10);
      size_t range_shift = file_.u16(map + 12) >> 1;

      size_t ends = map + 14;
      size_t starts = ends + 2 * segment_count + 2;
      size_t deltas = starts + 2 * segment_count;
      size_t range_offsets = deltas + 2 * segment_count;

      if (segment_count == 0) {
         return refuse("the character map has no segments");
      }

      if (!within(ends, 8 * segment_count + 2, end)) {
         return refuse("the character map's segments end past its table");
      }

      // stbtt_FindGlyphIndex binary-searches the segment ends with the step
      // sizes the header gives. Stepping right at every turn reads furthest,
      // so that path has to stay among the segments.
      const char *search_problem = "the character map's search header reaches past its segments";
      long segment_bytes = long(2 * segment_count);
      long furthest = 2 * long(range_shift);
      uint16_t step = search_range;

      if (furthest + 2 > segment_bytes) {
         return refuse(search_problem);
      }

      furthest -= 2;

      for (int round = 0; round < entry_selector && round <= 16; round++) {
         step = uint16_t(step >> 1);
         furthest += 2 * long(step);

         if (furthest + 2 > segment_bytes) {
            return refuse(search_problem);
         }
      }

      if ((furthest + 2) / 2 >= long(segment_count)) {
         return refuse(search_problem);
      }

      size_t mapped = 0;

      for (size_t segment = 0; segment < segment_count; segment++) {
         uint16_t last = file_.u16(ends + 2 * segment);
         uint16_t first = file_.u16(starts + 2 * segment);
         uint16_t delta = file_.u16(deltas + 2 * segment);
         size_t range_offset_at = range_offsets + 2 * segment;
         uint16_t range_offset = file_.u16(range_offset_at);

         // No character falls in an empty segment, so it is never read.
         if (first > last) {
            continue;
         }

         size_t span = size_t(last) - first + 1;
         mapped += span;

         if (mapped > kCodepointsInPlane) {
            return refuse("the character map's segments overlap");
         }

         if (range_offset == 0) {
            for (uint32_t codepoint = first; codepoint <= last; codepoint++) {
               if (uint16_t(codepoint + delta) >= glyph_count_) {
                  return refuse_missing_glyph();
               }
            }

            continue;
         }

         size_t glyphs = range_offset_at + range_offset;

         if (!within(glyphs, 2 * span, end)) {
            return refuse("the character map's glyphs end past its table");
         }

         for (size_t index = 0; index < span; index++) {
            if (file_.u16(glyphs + 2 * index) >= glyph_count_) {
               return refuse_missing_glyph();
            }
         }
      }

      return true;
   }

   bool check_group_map(size_t map, size_t end, uint16_t format) {
      if (!within(map, 16, end)) {
         return refuse("the character map's header is cut off");
      }

      size_t group_count = file_.u32(map + 12);

      if (!within(map + 16, 12 * group_count, end)) {
         return refuse("the character map's groups end past its table");
      }

      for (size_t index = 0; index < group_count; index++) {
         size_t group = map + 16 + 12 * index;
         uint32_t first = file_.u32(group);
         uint32_t last = file_.u32(group + 4);
         uint32_t first_glyph = file_.u32(group + 8);

         if (first > kLastCodepoint || last > kLastCodepoint) {
            return refuse("the character map has characters beyond Unicode");
         }

         if (first > last) {
            continue;
         }

         uint64_t last_glyph = format == 12 ? uint64_t(first_glyph) + (last - first) : uint64_t(first_glyph);

         if (last_glyph >= glyph_count_) {
            return refuse_missing_glyph();
         }
      }

      return true;
   }

   bool check_outlines() {
      // CFF outlines are bounded inside stb_truetype.
      if (!glyf_.found) {
         return true;
      }

      if (location_format_ > 1) {
         return refuse("the glyph locations have an unknown format");
      }

      size_t entry_size = location_format_ == 0 ? 2 : 4;

      if (loca_.length < entry_size * (size_t(glyph_count_) + 1)) {
         return refuse("the glyph locations are shorter than the glyphs need");
      }

      std::vector<size_t> locations(size_t(glyph_count_) + 1);

      for (size_t glyph = 0; glyph < locations.size(); glyph++) {
         size_t entry = loca_.offset + entry_size * glyph;

         locations[glyph] = location_format_ == 0 ? 2 * size_t(file_.u16(entry)) : size_t(file_.u32(entry));
      }

      for (size_t glyph = 0; glyph < glyph_count_; glyph++) {
         if (locations[glyph] > locations[glyph + 1]) {
            return refuse("the glyph locations go backwards");
         }
      }

      if (locations[glyph_count_] > glyf_.length) {
         return refuse("a glyph ends past the glyph table");
      }

      costs_.assign(glyph_count_, GlyphCost());
      parts_.clear();

      for (size_t glyph = 0; glyph < glyph_count_; glyph++) {
         size_t begin = glyf_.offset + locations[glyph];
         size_t end = glyf_.offset + locations[glyph + 1];

         // stb_truetype treats a glyph with no data as empty and never reads it.
         if (begin == end) {
            continue;
         }

         if (!check_glyph(glyph, begin, end)) {
            return false;
         }
      }

      for (size_t glyph = 0; glyph < glyph_count_; glyph++) {
         if (!check_nesting(glyph, 0)) {
            return false;
         }
      }

      return true;
   }

   bool check_glyph(size_t glyph, size_t begin, size_t end) {
      if (end - begin < 10) {
         return refuse("a glyph is shorter than its header");
      }

      int16_t contour_count = file_.s16(begin);

      if (contour_count > 0) {
         return check_simple_glyph(glyph, begin, end, size_t(contour_count));
      }

      if (contour_count < 0) {
         return check_compound_glyph(glyph, begin, end);
      }

      return true;
   }

   // Reads the outline the way stbtt__GetGlyphShapeTT does.
   bool check_simple_glyph(size_t glyph, size_t begin, size_t end, size_t contour_count) {
      size_t contour_ends = begin + 10;
      size_t instruction_length_at = contour_ends + 2 * contour_count;

      if (!within(contour_ends, 2 * contour_count + 2, end)) {
         return refuse("a glyph's contours are cut off");
      }

      const char *points_problem = "a glyph's points are cut off";
      size_t point_count = size_t(file_.u16(instruction_length_at - 2)) + 1;
      size_t cursor = instruction_length_at + 2 + file_.u16(instruction_length_at);
      uint8_t flag = 0;
      uint8_t repeats = 0;

      flags_.resize(point_count);

      for (size_t point = 0; point < point_count; point++) {
         if (repeats == 0) {
            if (cursor >= end) {
               return refuse(points_problem);
            }

            flag = file_.u8(cursor++);

            if (flag & 8) {
               if (cursor >= end) {
                  return refuse(points_problem);
               }

               repeats = file_.u8(cursor++);
            }
         } else {
            repeats--;
         }

         flags_[point] = flag;
      }

      for (size_t point = 0; point < point_count; point++) {
         uint8_t point_flag = flags_[point];
         size_t x_bytes = (point_flag & 2) ? 1 : (point_flag & 16) ? 0 : 2;
         size_t y_bytes = (point_flag & 4) ? 1 : (point_flag & 32) ? 0 : 2;

         cursor += x_bytes + y_bytes;
      }

      if (cursor > end) {
         return refuse(points_problem);
      }

      // stb_truetype's own bound on the vertices it makes from the points.
      costs_[glyph].vertices = point_count + 2 * contour_count;

      return true;
   }

   bool check_compound_glyph(size_t glyph, size_t begin, size_t end) {
      const char *parts_problem = "a compound glyph's parts are cut off";
      size_t cursor = begin + 10;
      bool has_more_parts = true;

      costs_[glyph].first_part = parts_.size();
      costs_[glyph].visit = Visit::pending;

      while (has_more_parts) {
         if (!within(cursor, 4, end)) {
            return refuse(parts_problem);
         }

         uint16_t part_flags = file_.u16(cursor);
         uint16_t part = file_.u16(cursor + 2);
         bool is_placed_by_offset = part_flags & 2;

         if (!is_placed_by_offset) {
            return refuse("a compound glyph places a part by matching points");
         }

         size_t offset_bytes = (part_flags & 1) ? 4 : 2;
         size_t transform_bytes = (part_flags & 8) ? 2 : (part_flags & 0x40) ? 4 : (part_flags & 0x80) ? 8 : 0;

         cursor += 4 + offset_bytes + transform_bytes;

         if (cursor > end) {
            return refuse(parts_problem);
         }

         parts_.push_back(part);
         has_more_parts = part_flags & 0x20;
      }

      costs_[glyph].part_count = parts_.size() - costs_[glyph].first_part;

      return true;
   }

   bool check_nesting(size_t glyph, int depth) {
      GlyphCost &cost = costs_[glyph];

      if (cost.visit == Visit::done) {
         return true;
      }

      if (cost.visit == Visit::visiting) {
         return refuse("a compound glyph contains itself");
      }

      if (depth > kDeepestCompound) {
         return refuse("compound glyphs nest more than 16 deep");
      }

      cost.visit = Visit::visiting;

      size_t vertices = 0;
      int nesting = 1;

      for (size_t index = 0; index < cost.part_count; index++) {
         size_t part = parts_[cost.first_part + index];

         // stb_truetype draws nothing for a part the font does not have.
         if (part >= glyph_count_) {
            continue;
         }

         if (!check_nesting(part, depth + 1)) {
            return false;
         }

         vertices += costs_[part].vertices;
         nesting = std::max(nesting, costs_[part].nesting + 1);

         if (vertices > kMostGlyphVertices) {
            return refuse("a compound glyph has more points than the rasterizer allows");
         }
      }

      if (nesting > kDeepestCompound) {
         return refuse("compound glyphs nest more than 16 deep");
      }

      costs_[glyph].vertices = vertices;
      costs_[glyph].nesting = nesting;
      costs_[glyph].visit = Visit::done;

      return true;
   }

   bool check_setup() {
      stbtt_fontinfo info;
      int offset = stbtt_GetFontOffsetForIndex(file_.data, 0);

      if (offset < 0 || size_t(offset) != font_) {
         return refuse("the rasterizer finds a different font in the file");
      }

      if (!stbtt_InitFont(&info, file_.data, offset)) {
         return refuse("the rasterizer cannot set the font up");
      }

      // With none of the characters it bakes, ImGui takes a glyph from before
      // the start of its empty glyph list (ImFont::BuildLookupTable).
      bool has_basic_latin = false;

      for (int codepoint = 0x20; codepoint <= 0x7E && !has_basic_latin; codepoint++) {
         has_basic_latin = stbtt_FindGlyphIndex(&info, codepoint) != 0;
      }

      if (!has_basic_latin) {
         return refuse("the font has no characters from U+0020 to U+007E");
      }

      return true;
   }

   Bytes file_;
   size_t font_ = 0;
   uint16_t table_count_ = 0;
   Table cmap_;
   Table head_;
   Table hhea_;
   Table hmtx_;
   Table maxp_;
   Table glyf_;
   Table loca_;
   Table cff_;
   uint16_t glyph_count_ = 0;
   uint16_t location_format_ = 0;
   std::vector<uint8_t> flags_;
   std::vector<GlyphCost> costs_;
   std::vector<uint16_t> parts_;
   PSFontCheck result_;
};

}  // namespace

PSFontCheck ps_font_check(const uint8_t *data, size_t size) {
   if (data == nullptr) {
      PSFontCheck check;
      snprintf(check.problem, sizeof(check.problem), "%s", "there is no font data");

      return check;
   }

   return Checker(data, size).run();
}
