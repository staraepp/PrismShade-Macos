#import "PSLutPanel.h"

#import <Cocoa/Cocoa.h>

#include <string.h>

#include "PSEngine.h"
#include "PSFinder.h"
#include "PSGpuCaps.h"
#include "PSLut.h"
#include "PSParamIndex.h"
#include "PSParams.h"
#include "PSParamWidgets.h"
#include "PSMaterialWidgets.h"
#include "imgui.h"

static id<MTLDevice> g_lut_panel_device = nil;

void ps_panel_lut_set_device(id<MTLDevice> device) {
   g_lut_panel_device = device;
}
static char g_lut_filter[64] = "";
static int g_lut_target_slot = 0;
static int g_lut_highlight = -1;
static char g_lut_import_path[512] = "";
static NSMutableDictionary<NSString *, id<MTLTexture>> *g_lut_previews = nil;
static bool g_lut_scanned = false;
static bool g_lut_list_dirty = true;

static void lut_reset_defaults(void) {
   ps_engine_set_param(PS_SLOT_LUT_ENABLED, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_MIX, 1.0f);
   ps_engine_set_param(PS_SLOT_LUT_STAGE, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_PRESERVE, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_HIGH_PROTECT, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_LOW_PROTECT, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_BLEND, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_DEBUG_VIEW, 0.0f);
   ps_engine_set_param(PS_SLOT_LUT_SPLIT_POS, 0.5f);
   ps_engine_set_param(PS_SLOT_LUT_SHAPER_MIN, -10.0f);
   ps_engine_set_param(PS_SLOT_LUT_SHAPER_MAX, 6.5f);
   ps_engine_set_param(PS_SLOT_LUT_SATURATION, 1.0f);
   ps_engine_set_param(PS_SLOT_LUT_HOT_RELOAD, 1.0f);

   ps_lut_select(0, "");
   ps_lut_select(1, "");
}

static void lut_apply_preset(float mix, float preserve, float highlight, float shadow) {
   ps_engine_set_param(PS_SLOT_LUT_ENABLED, 1.0f);
   ps_engine_set_param(PS_SLOT_LUT_MIX, mix);
   ps_engine_set_param(PS_SLOT_LUT_PRESERVE, preserve);
   ps_engine_set_param(PS_SLOT_LUT_HIGH_PROTECT, highlight);
   ps_engine_set_param(PS_SLOT_LUT_LOW_PROTECT, shadow);
}

// The strip is built on the loader thread; this only uploads whatever is ready
// and returns nothing until it is, so scrolling never blocks on a parse.
static ImTextureID lut_preview_texture(const char *name) {
   if (g_lut_panel_device == nil) {
      return (ImTextureID)0;
   }

   if (g_lut_previews == nil) {
      g_lut_previews = [NSMutableDictionary dictionary];
   }

   NSString *key = [NSString stringWithUTF8String:name];
   id<MTLTexture> cached = g_lut_previews[key];

   if (cached != nil) {
      return (ImTextureID)(__bridge void *)cached;
   }

   unsigned char pixels[PS_LUT_PREVIEW_W * PS_LUT_PREVIEW_H * 4];

   if (!ps_lut_copy_preview(name, pixels, sizeof(pixels))) {
      return (ImTextureID)0;
   }

   MTLTextureDescriptor *descriptor =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                         width:PS_LUT_PREVIEW_W
                                                        height:PS_LUT_PREVIEW_H
                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead;
   descriptor.storageMode = ps_cpu_written_texture_storage(g_lut_panel_device);

   id<MTLTexture> texture = [g_lut_panel_device newTextureWithDescriptor:descriptor];

   if (texture == nil) {
      return (ImTextureID)0;
   }

   [texture replaceRegion:MTLRegionMake2D(0, 0, PS_LUT_PREVIEW_W, PS_LUT_PREVIEW_H)
              mipmapLevel:0
                withBytes:pixels
              bytesPerRow:PS_LUT_PREVIEW_W * 4];

   g_lut_previews[key] = texture;

   return (ImTextureID)(__bridge void *)texture;
}

static void lut_rescan(void) {
   ps_lut_scan();
   [g_lut_previews removeAllObjects];
   g_lut_scanned = true;
   g_lut_list_dirty = true;
}

static bool lut_row_matches(const char *name) {
   if (g_lut_filter[0] == '\0') {
      return true;
   }

   return strcasestr(name, g_lut_filter) != NULL;
}

static void lut_state_chip(int slot) {
   int state = ps_lut_state(slot);

   ImVec4 color = ImVec4(0.55f, 0.55f, 0.58f, 1.0f);
   const char *label = "Empty";

   if (state == PS_LUT_LOADING) {
      color = ImVec4(0.85f, 0.68f, 0.25f, 1.0f);
      label = "Loading";
   } else if (state == PS_LUT_READY) {
      color = ImVec4(0.35f, 0.75f, 0.42f, 1.0f);
      label = "Ready";
   } else if (state == PS_LUT_ERROR) {
      color = ImVec4(0.85f, 0.35f, 0.35f, 1.0f);
      label = "Error";
   }

   ImGui::TextColored(color, "%s", label);

   if (state == PS_LUT_ERROR && ImGui::IsItemHovered()) {
      char error[256];

      ps_lut_copy_last_error(error, sizeof(error));
      ImGui::SetTooltip("%s", error);
   }
}

static void lut_slot_row(int slot) {
   char name[PS_LUT_NAME_MAX];
   bool has_selection = ps_lut_copy_selected(slot, name, sizeof(name)) != 0;
   bool empty = !has_selection;

   ImGui::PushID(slot);

   ImGui::Text("%s", slot == 0 ? "A" : "B");
   ImGui::SameLine(28.0f);

   bool targeted = g_lut_target_slot == slot;

   if (ps_md_radio_button("##target", targeted)) {
      g_lut_target_slot = slot;
   }

   if (ImGui::IsItemHovered()) {
      ImGui::SetTooltip("Library clicks load into this slot");
   }

   ImGui::SameLine();
   ImGui::TextUnformatted(empty ? "(none)" : name);

   if (!empty && ps_lut_state(slot) == PS_LUT_READY) {
      ImGui::SameLine();
      ImGui::TextDisabled("%d cubed  %s", ps_lut_size(slot), ps_lut_format_name(ps_lut_format(slot)));
   }

   ImGui::SameLine(ImGui::GetContentRegionAvail().x - 60.0f);
   lut_state_chip(slot);

   ImGui::SameLine(ImGui::GetContentRegionAvail().x + 60.0f - 52.0f);

   if (ImGui::SmallButton("Clear")) {
      ps_lut_select(slot, "");
   }

   ImGui::PopID();
}

static void lut_library_list(void) {
   if (!g_lut_scanned) {
      lut_rescan();
   }

   // The entry table only changes on a rescan and the filtered view only on a
   // keystroke, so both are cached across frames rather than rebuilt every one.
   static PSLutEntry entries[PS_LUT_MAX];
   static int count = 0;
   static int visible[PS_LUT_MAX];
   static int visible_count = 0;
   static char filter_snapshot[sizeof(g_lut_filter)] = "";

   bool list_refilled = false;

   if (g_lut_list_dirty) {
      count = ps_lut_list(entries, PS_LUT_MAX);
      g_lut_list_dirty = false;
      list_refilled = true;
   }

   ImGui::SetNextItemWidth(-1.0f);
   ImGui::InputTextWithHint("##lutfilter", "Filter", g_lut_filter, sizeof(g_lut_filter));

   if (count == 0) {
      ImGui::TextDisabled("No tables in %s", ps_lut_directory());
      ImGui::TextDisabled("Drop .cube files or ReShade PNG strips there, then Rescan.");

      return;
   }

   bool filter_changed = strncmp(filter_snapshot, g_lut_filter, sizeof(g_lut_filter)) != 0;

   if (list_refilled || filter_changed) {
      visible_count = 0;

      for (int index = 0; index < count; index += 1) {
         if (lut_row_matches(entries[index].name)) {
            visible[visible_count] = index;
            visible_count += 1;
         }
      }

      memcpy(filter_snapshot, g_lut_filter, sizeof(g_lut_filter));
   }

   // Arrow keys audition the library: each step loads immediately, so twenty
   // looks can be judged in the scene in a few seconds.
   bool focused = ImGui::IsWindowFocused(ImGuiFocusedFlags_RootAndChildWindows);

   if (focused && visible_count > 0) {
      int step = 0;

      if (ImGui::IsKeyPressed(ImGuiKey_DownArrow, true)) {
         step = 1;
      } else if (ImGui::IsKeyPressed(ImGuiKey_UpArrow, true)) {
         step = -1;
      }

      if (step != 0) {
         g_lut_highlight = g_lut_highlight < 0 ? 0 : g_lut_highlight + step;

         if (g_lut_highlight < 0) {
            g_lut_highlight = visible_count - 1;
         }
         if (g_lut_highlight >= visible_count) {
            g_lut_highlight = 0;
         }

         ps_lut_select(g_lut_target_slot, entries[visible[g_lut_highlight]].name);
      }
   }

   ImGui::BeginChild("lutlist", ImVec2(0.0f, 220.0f), true);

   ImGuiListClipper clipper;
   clipper.Begin(visible_count);

   while (clipper.Step()) {
      for (int row = clipper.DisplayStart; row < clipper.DisplayEnd; row += 1) {
         const PSLutEntry *entry = &entries[visible[row]];

         ImGui::PushID(row);

         ImTextureID preview = lut_preview_texture(entry->name);
         float strip_height = ImGui::GetTextLineHeight();

         if (preview != (ImTextureID)0) {
            ImGui::Image(preview, ImVec2(strip_height * 4.0f, strip_height));
         } else {
            ImGui::Dummy(ImVec2(strip_height * 4.0f, strip_height));
         }

         ImGui::SameLine();

         bool selected = row == g_lut_highlight;

         if (ImGui::Selectable(entry->name, selected)) {
            g_lut_highlight = row;
            ps_lut_select(g_lut_target_slot, entry->name);
         }

         if (ImGui::BeginPopupContextItem("lutrow")) {
            if (ImGui::MenuItem("Load into slot A")) {
               ps_lut_select(0, entry->name);
            }
            if (ImGui::MenuItem("Load into slot B")) {
               ps_lut_select(1, entry->name);
            }
            if (ImGui::MenuItem("Reveal in Finder")) {
               NSString *path = [NSString stringWithUTF8String:entry->path];
               [[NSWorkspace sharedWorkspace] selectFile:path inFileViewerRootedAtPath:@""];
            }

            ImGui::EndPopup();
         }

         ImGui::PopID();
      }
   }

   ImGui::EndChild();
}

static void ps_overlay_window_lut(bool *open) {
   if (!begin_advanced_window("LUT advanced", open)) {
      return;
   }

   if (ImGui::BeginTabBar("lut_advanced")) {
      if (ImGui::BeginTabItem("Apply##lut")) {
         static const char *stages[] = {"After tonemap", "Before tonemap (log)"};
         slot_combo("Stage##lut", PS_SLOT_LUT_STAGE, stages, 2);

         bool log_stage = ps_engine_get_param(PS_SLOT_LUT_STAGE) > 0.5f;

         if (!log_stage) {
            ImGui::BeginDisabled();
         }

         slot_slider("Shaper low EV##lut", PS_SLOT_LUT_SHAPER_MIN, -16.0f, -2.0f, "%.1f");
         slot_slider("Shaper high EV##lut", PS_SLOT_LUT_SHAPER_MAX, 2.0f, 16.0f, "%.1f");

         if (!log_stage) {
            ImGui::EndDisabled();
         }

         slot_checkbox("Hot reload##lut", PS_SLOT_LUT_HOT_RELOAD);
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Debug##lut")) {
         static const char *debug_views[] = {"Off", "Split screen", "Table ramp", "Difference"};
         slot_combo("Debug view##lut", PS_SLOT_LUT_DEBUG_VIEW, debug_views, 4);
         slot_slider("Split position##lut", PS_SLOT_LUT_SPLIT_POS, 0.0f, 1.0f, "%.2f");
         ImGui::EndTabItem();
      }

      if (ImGui::BeginTabItem("Info##lut")) {
         stat_row("Directory", ps_lut_directory(), NULL);
         stat_row_fmt("Slot A load", NULL, "%.1f ms", ps_lut_load_ms(0));
         stat_row_fmt("Slot B load", NULL, "%.1f ms", ps_lut_load_ms(1));
         stat_row_fmt("Table memory", NULL, "%.0f KB", (double)ps_lut_bytes() / 1024.0);
         char last_error[256];

         ps_lut_copy_last_error(last_error, sizeof(last_error));
         stat_row("Last error", last_error[0] != '\0' ? last_error : "none", NULL);

         ImGui::Spacing();
         ImGui::SetNextItemWidth(-90.0f);
         ImGui::InputTextWithHint("##lutimport", "Path to a .cube or .png", g_lut_import_path,
                                  sizeof(g_lut_import_path));
         ImGui::SameLine();

         if (ps_md_button("Import##lut")) {
            if (ps_lut_import(g_lut_import_path)) {
               g_lut_import_path[0] = '\0';
               lut_rescan();
            }
         }

         ImGui::EndTabItem();
      }

      ImGui::EndTabBar();
   }

   ImGui::End();
}

void ps_panel_lut_draw(void) {
   static bool advanced_open = false;

   bool lut_on = feature_header_row("LUT", PS_SLOT_LUT_ENABLED, "LUT advanced",
                                    &advanced_open, lut_reset_defaults);

   ps_overlay_window_lut(&advanced_open);

   if (!lut_on) {
      ImGui::BeginDisabled();
   }

   if (section_header("Presets##lut")) {
      static const char *presets[] = {"Subtle", "Balanced", "Strong", "Full"};
      int preset = preset_row("lut_presets", presets, 4);

      if (preset == 0) {
         lut_apply_preset(0.25f, 0.35f, 0.4f, 0.3f);
      } else if (preset == 1) {
         lut_apply_preset(0.6f, 0.2f, 0.25f, 0.15f);
      } else if (preset == 2) {
         lut_apply_preset(0.85f, 0.1f, 0.1f, 0.0f);
      } else if (preset == 3) {
         lut_apply_preset(1.0f, 0.0f, 0.0f, 0.0f);
      }
   }

   if (section_header("Library##lut")) {
      lut_library_list();

      if (ps_md_button("Rescan##lut")) {
         lut_rescan();
      }

      ImGui::SameLine();

      if (ps_md_button("Open folder##lut")) {
         ps_finder_open_directory(ps_lut_directory());
      }
   }

   if (section_header("Slots##lut")) {
      lut_slot_row(0);
      lut_slot_row(1);

      bool pair_ready = ps_lut_state(0) == PS_LUT_READY && ps_lut_state(1) == PS_LUT_READY;

      if (!pair_ready) {
         ImGui::BeginDisabled();
      }

      slot_slider("Blend A to B##lut", PS_SLOT_LUT_BLEND, 0.0f, 1.0f, "%.2f");

      if (!pair_ready) {
         ImGui::EndDisabled();
      }
   }

   if (section_header("Look##lut")) {
      slot_slider("Intensity##lut", PS_SLOT_LUT_MIX, 0.0f, 1.0f, "%.2f");
      slot_slider("Preserve luminance##lut", PS_SLOT_LUT_PRESERVE, 0.0f, 1.0f, "%.2f");
      slot_slider("Shadow protect##lut", PS_SLOT_LUT_LOW_PROTECT, 0.0f, 1.0f, "%.2f");
      slot_slider("Highlight protect##lut", PS_SLOT_LUT_HIGH_PROTECT, 0.0f, 1.0f, "%.2f");
      slot_slider("Saturation##lut", PS_SLOT_LUT_SATURATION, 0.0f, 2.0f, "%.2f");
   }

   if (!lut_on) {
      ImGui::EndDisabled();
   }
}
