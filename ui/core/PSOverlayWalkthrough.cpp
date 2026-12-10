#include "PSOverlayWalkthrough.h"

#include <algorithm>
#include <cmath>
#include <string>
#include <vector>

#include "PSOverlayShell.h"
#include "PSOverlayTheme.h"
#include "imgui_internal.h"

namespace {

struct Anchor {
   std::string name;
   PSWalkRect rect;
   int seen_frame = 0;
};

PSWalkthrough g_walk;
std::vector<Anchor> g_anchors;
bool g_replay_requested = false;
float g_card_height = 0.0f;

// A mark missing for longer than this is gone, as when the page that drew it is no longer shown.
constexpr int kMarkGraceFrames = 4;
constexpr float kLitPaddingFonts = 0.3f;
constexpr float kCardWidthFonts = 24.0f;

Anchor *find_anchor(const char *name) {
   for (Anchor &anchor : g_anchors) {
      if (anchor.name == name) {
         return &anchor;
      }
   }

   return nullptr;
}

void remember(const char *name, const PSWalkRect &rect) {
   if (!g_walk.active()) {
      return;
   }

   Anchor *anchor = find_anchor(name);

   if (anchor == nullptr) {
      g_anchors.push_back(Anchor{name, rect, ImGui::GetFrameCount()});

      return;
   }

   anchor->rect = rect;
   anchor->seen_frame = ImGui::GetFrameCount();
}

ImU32 colour(const ImVec4 &value, float alpha) {
   return ImGui::GetColorU32(ImVec4(value.x, value.y, value.z, alpha));
}

// A window that holds the mouse and keyboard away from the part of the overlay under it. It is
// brought to the front each frame, since a click through the lit box would raise the overlay.
void draw_barrier(const char *name, const PSWalkRect &rect, ImU32 dim) {
   if (!ps_walk_has_area(rect)) {
      return;
   }

   ImGui::SetNextWindowPos(ImVec2(rect.left, rect.top));
   ImGui::SetNextWindowSize(ImVec2(ps_walk_width(rect), ps_walk_height(rect)));

   ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoNav |
                            ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoFocusOnAppearing |
                            ImGuiWindowFlags_NoBackground | ImGuiWindowFlags_NoScrollWithMouse;

   ImGui::PushStyleVar(ImGuiStyleVar_WindowMinSize, ImVec2(1.0f, 1.0f));
   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(0.0f, 0.0f));
   ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0f);
   ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 0.0f);

   ImGui::Begin(name, nullptr, flags);

   ImGui::GetWindowDrawList()->AddRectFilled(ImVec2(rect.left, rect.top), ImVec2(rect.right, rect.bottom), dim);
   ImGui::BringWindowToDisplayFront(ImGui::GetCurrentWindow());

   ImGui::End();
   ImGui::PopStyleVar(4);
}

void draw_dim_and_barriers(const PSWalkRect &panel, const PSWalkRect *lit, bool try_it, ImU32 dim) {
   static const char *const kStripNames[4] = {"##wt_above", "##wt_below", "##wt_left", "##wt_right"};

   if (lit == nullptr) {
      draw_barrier(kStripNames[0], panel, dim);

      return;
   }

   std::array<PSWalkRect, 4> strips = ps_walk_strips(panel, *lit);

   for (size_t index = 0; index < strips.size(); index += 1) {
      draw_barrier(kStripNames[index], strips[index], dim);
   }

   if (!try_it) {
      draw_barrier("##wt_cover", *lit, IM_COL32(0, 0, 0, 0));
   }
}

void draw_ring(const PSWalkRect &lit, const ImVec4 &accent) {
   ImDrawList *draw = ImGui::GetForegroundDrawList();
   float font = ImGui::GetFontSize();
   float rounding = font * 0.4f;
   ImVec2 low = ImVec2(lit.left, lit.top);
   ImVec2 high = ImVec2(lit.right, lit.bottom);

   draw->AddRect(ImVec2(low.x - 2.0f, low.y - 2.0f), ImVec2(high.x + 2.0f, high.y + 2.0f), colour(accent, 0.28f),
                 rounding + 2.0f, 0, 4.0f);
   draw->AddRect(low, high, colour(accent, 0.95f), rounding, 0, 2.0f);
}

void draw_connector(const PSWalkRect &lit, const PSWalkRect &card, const PSWalkRect &panel, PSWalkSide side,
                    const ImVec4 &accent) {
   bool beside = side == PSWalkSide::outside || side == PSWalkSide::right || side == PSWalkSide::left;

   if (!beside) {
      return;
   }

   ImDrawList *draw = ImGui::GetForegroundDrawList();
   float font = ImGui::GetFontSize();
   float lit_middle = (lit.top + lit.bottom) * 0.5f;
   bool card_on_right = card.left >= lit.right;
   float from_x = card_on_right ? lit.right : lit.left;
   float to_x = card_on_right ? card.left : card.right;
   float to_y = std::min(std::max(lit_middle, card.top + font), card.bottom - font);

   // Over the dimmed panel the line stays faint so it does not cut across the text under it.
   float edge_x = card_on_right ? panel.right : panel.left;
   float span = to_x - from_x;
   float edge_share = std::fabs(span) > 0.5f ? std::min(std::max((edge_x - from_x) / span, 0.0f), 1.0f) : 0.0f;
   ImVec2 from = ImVec2(from_x, lit_middle);
   ImVec2 edge = ImVec2(from_x + span * edge_share, lit_middle + (to_y - lit_middle) * edge_share);
   ImVec2 to = ImVec2(to_x, to_y);

   draw->AddLine(from, edge, colour(accent, 0.35f), 2.0f);
   draw->AddLine(edge, to, colour(accent, 0.8f), 2.0f);
   draw->AddCircleFilled(from, 3.5f, colour(accent, 0.95f));
}

void draw_progress(size_t index, size_t count, const ImVec4 &accent) {
   float font = ImGui::GetFontSize();
   float radius = font * 0.17f;
   float step = radius * 3.2f;
   ImVec2 origin = ImGui::GetCursorScreenPos();
   ImDrawList *draw = ImGui::GetWindowDrawList();

   for (size_t dot = 0; dot < count; dot += 1) {
      ImVec2 centre = ImVec2(origin.x + radius + step * static_cast<float>(dot), origin.y + font * 0.5f);
      bool reached = dot <= index;

      draw->AddCircleFilled(centre, radius, reached ? colour(accent, 0.95f) : ImGui::GetColorU32(ImGuiCol_Border));
   }

   ImGui::Dummy(ImVec2(step * static_cast<float>(count), font));
}

float button_width(const char *label) {
   return ImGui::CalcTextSize(label).x + ImGui::GetStyle().FramePadding.x * 2.0f;
}

// Right arrow and Enter go on, Left arrow goes back and Escape skips. A step that leaves its
// controls usable (a slider, the search box) keeps the keys while one of them is active.
void handle_keys(void) {
   if (ImGui::IsAnyItemActive()) {
      return;
   }

   bool go_on = ImGui::IsKeyPressed(ImGuiKey_RightArrow, false) || ImGui::IsKeyPressed(ImGuiKey_Enter, false)
      || ImGui::IsKeyPressed(ImGuiKey_KeypadEnter, false);
   bool go_back = ImGui::IsKeyPressed(ImGuiKey_LeftArrow, false);
   bool leave = ImGui::IsKeyPressed(ImGuiKey_Escape, false);

   if (go_on) {
      g_walk.next();
   } else if (go_back) {
      g_walk.back();
   } else if (leave) {
      g_walk.skip();
   }
}

void draw_card(const PSWalkthroughStep &step, const std::string &text, const PSWalkRect *lit, const PSWalkRect &panel,
               const PSShellSurface &surface, const ImVec4 &accent) {
   ImGuiViewport *viewport = ImGui::GetMainViewport();
   float font = ImGui::GetFontSize();
   float width = font * kCardWidthFonts;
   float height = g_card_height > 0.0f ? g_card_height : font * 13.0f;
   size_t index = g_walk.index();
   size_t count = ps_walkthrough_step_count();

   // Placement works in the work area's own coordinates; the window positions are screen coordinates.
   PSWalkRect local_panel = ps_walk_shifted(panel, -viewport->WorkPos.x, -viewport->WorkPos.y);
   PSWalkRect local_lit;

   if (lit != nullptr) {
      local_lit = ps_walk_shifted(*lit, -viewport->WorkPos.x, -viewport->WorkPos.y);
   }

   PSWalkPlacement placed = ps_walk_place_card(lit != nullptr ? &local_lit : nullptr, width, height, local_panel,
                                               viewport->WorkSize.x, viewport->WorkSize.y, font * 1.1f, font);

   ImVec4 background = surface.popup;
   background.w = 1.0f;

   ImGui::SetNextWindowPos(ImVec2(viewport->WorkPos.x + placed.x, viewport->WorkPos.y + placed.y));
   ImGui::SetNextWindowSize(ImVec2(width, 0.0f));

   ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(font * 1.0f, font * 0.9f));
   ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, font * 0.6f);
   ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0f);
   ImGui::PushStyleColor(ImGuiCol_WindowBg, background);
   ImGui::PushStyleColor(ImGuiCol_Border, ImVec4(accent.x, accent.y, accent.z, 0.55f));

   ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoNav |
                            ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoFocusOnAppearing |
                            ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse;

   ImGui::Begin("##wt_card", nullptr, flags);
   ImGui::BringWindowToDisplayFront(ImGui::GetCurrentWindow());

   ImGui::TextColored(accent, "Step %zu of %zu", index + 1, count);
   ImGui::Spacing();

   ImGui::SetWindowFontScale(1.15f);
   ImGui::TextUnformatted(step.title);
   ImGui::SetWindowFontScale(1.0f);
   ImGui::Spacing();

   ImGui::PushTextWrapPos(0.0f);
   ImGui::TextUnformatted(text.c_str());
   ImGui::PopTextWrapPos();

   ImGui::Dummy(ImVec2(0.0f, font * 0.4f));
   draw_progress(index, count, accent);
   ImGui::Dummy(ImVec2(0.0f, font * 0.2f));

   bool first_step = index == 0;
   bool last_step = index + 1 >= count;
   const char *next_label = first_step ? "Start" : (last_step ? "Finish" : "Next");
   const char *skip_label = first_step ? "Skip" : "Skip tour";
   float spacing = ImGui::GetStyle().ItemSpacing.x;
   float right_edge = ImGui::GetWindowContentRegionMax().x;
   float next_width = std::max(button_width(next_label), font * 4.5f);
   float back_width = button_width("Back");

   if (!last_step && ImGui::Button(skip_label, ImVec2(button_width(skip_label), 0.0f))) {
      g_walk.skip();
   }

   ImGui::SameLine(0.0f, 0.0f);
   ImGui::SetCursorPosX(right_edge - next_width - (first_step ? 0.0f : back_width + spacing));

   if (!first_step) {
      if (ImGui::Button("Back", ImVec2(back_width, 0.0f))) {
         g_walk.back();
      }

      ImGui::SameLine();
   }

   ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(accent.x, accent.y, accent.z, 0.85f));
   ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(accent.x, accent.y, accent.z, 1.0f));
   ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(accent.x, accent.y, accent.z, 0.7f));

   if (ImGui::Button(next_label, ImVec2(next_width, 0.0f))) {
      g_walk.next();
   }

   ImGui::PopStyleColor(3);

   g_card_height = ImGui::GetWindowHeight();

   ImVec2 card_position = ImGui::GetWindowPos();
   ImVec2 card_size = ImGui::GetWindowSize();

   ImGui::End();
   ImGui::PopStyleColor(2);
   ImGui::PopStyleVar(3);

   if (lit != nullptr) {
      PSWalkRect card = {card_position.x, card_position.y, card_position.x + card_size.x, card_position.y + card_size.y};

      draw_connector(*lit, card, panel, placed.side, accent);
   }
}

}  // namespace

ImVec2 ps_walkthrough_mark_start(void) {
   return ImGui::GetCursorScreenPos();
}

void ps_walkthrough_mark(const char *anchor, ImVec2 start) {
   ImVec2 end = ImGui::GetItemRectMax();

   remember(anchor, PSWalkRect{start.x, start.y, std::max(end.x, start.x), std::max(end.y, start.y)});
}

void ps_walkthrough_mark_item(const char *anchor) {
   ImVec2 low = ImGui::GetItemRectMin();
   ImVec2 high = ImGui::GetItemRectMax();

   remember(anchor, PSWalkRect{low.x, low.y, high.x, high.y});
}

void ps_walkthrough_mark_rect(const char *anchor, ImVec2 low, ImVec2 high) {
   remember(anchor, PSWalkRect{low.x, low.y, std::max(high.x, low.x), std::max(high.y, low.y)});
}

void ps_walkthrough_mark_window(const char *anchor) {
   ImVec2 position = ImGui::GetWindowPos();
   ImVec2 size = ImGui::GetWindowSize();

   remember(anchor, PSWalkRect{position.x, position.y, position.x + size.x, position.y + size.y});
}

void ps_walkthrough_start(size_t step) {
   g_walk.start(step);
}

bool ps_walkthrough_active(void) {
   return g_walk.active();
}

size_t ps_walkthrough_step_index(void) {
   return g_walk.index();
}

bool ps_walkthrough_wanted_page(PSWalkthroughPage *page) {
   if (!g_walk.active()) {
      return false;
   }

   *page = ps_walkthrough_step(g_walk.index()).page;

   return true;
}

void ps_walkthrough_request_replay(void) {
   g_replay_requested = true;
}

bool ps_walkthrough_take_replay_request(void) {
   bool requested = g_replay_requested;

   g_replay_requested = false;

   return requested;
}

PSWalkthroughEnd ps_walkthrough_draw(const PSWalkthroughFrame &frame) {
   if (!g_walk.active()) {
      return g_walk.take_end();
   }

   handle_keys();

   if (!g_walk.active()) {
      return g_walk.take_end();
   }

   int now = ImGui::GetFrameCount();
   const PSWalkthroughStep &step = ps_walkthrough_step(g_walk.index());
   PSWalkRect panel = {frame.panel_position.x, frame.panel_position.y, frame.panel_position.x + frame.panel_size.x,
                       frame.panel_position.y + frame.panel_size.y};
   float padding = ImGui::GetFontSize() * kLitPaddingFonts;

   PSWalkRect lit_box;
   bool has_lit = false;

   if (step.anchor != nullptr && frame.simple_view) {
      const Anchor *found = find_anchor(step.anchor);
      bool mark_is_current = found != nullptr && now - found->seen_frame <= kMarkGraceFrames;

      if (mark_is_current) {
         lit_box = ps_walk_pad_within(found->rect, padding, panel);
         has_lit = ps_walk_has_area(lit_box);
      }
   }

   PSOverlayPrefs fallback_prefs = {};
   const PSOverlayPrefs &prefs = frame.prefs != nullptr ? *frame.prefs : fallback_prefs;
   PSShellSurface surface = ps_shell_surface(prefs);
   ImVec4 accent = ps_theme_palette().accent;
   ImU32 dim = IM_COL32(6, 7, 10, 158);

   draw_dim_and_barriers(panel, has_lit ? &lit_box : nullptr, step.try_it, dim);

   if (has_lit) {
      draw_ring(lit_box, accent);
   }

   std::string text = ps_walkthrough_text(step, frame.overlay_key_name);

   draw_card(step, text, has_lit ? &lit_box : nullptr, panel, surface, accent);

   return g_walk.take_end();
}

void ps_walkthrough_reset(void) {
   g_walk = PSWalkthrough();
   g_anchors.clear();
   g_replay_requested = false;
   g_card_height = 0.0f;
}
