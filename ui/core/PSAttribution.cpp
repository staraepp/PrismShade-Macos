#include "PSAttribution.h"

#include "imgui.h"

const char *ps_attribution_line(void) {
   return PS_ATTRIBUTION_LEAD " " PS_ATTRIBUTION_ADDRESS ".";
}

float ps_attribution_height(float width) {
   ImVec2 size = ImGui::CalcTextSize(ps_attribution_line(), nullptr, false, width);

   return size.y + ImGui::GetStyle().ItemSpacing.y;
}

void ps_attribution_draw(void) {
   const char *line = ps_attribution_line();
   float available = ImGui::GetContentRegionAvail().x;
   ImVec2 size = ImGui::CalcTextSize(line);
   bool fits = size.x <= available;

   if (fits) {
      ImGui::SetCursorPosX(ImGui::GetCursorPosX() + (available - size.x) * 0.5f);
      ImGui::TextDisabled("%s", line);

      return;
   }

   ImGui::PushTextWrapPos(0.0f);
   ImGui::TextDisabled("%s", line);
   ImGui::PopTextWrapPos();
}
