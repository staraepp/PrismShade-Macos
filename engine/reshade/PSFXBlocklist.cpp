#include "PSFXBlocklist.h"

#include <cctype>

std::string ps_fx_technique_block_reason(const std::string &technique_name) {
   bool has_prefix = technique_name.size() > 3
      && std::toupper(static_cast<unsigned char>(technique_name[0])) == 'O'
      && std::toupper(static_cast<unsigned char>(technique_name[1])) == 'S' && technique_name[2] == '_';

   if (!has_prefix) {
      return {};
   }

   return "Blocked: OS_ effects froze and restarted testers' Macs";
}

bool ps_fx_technique_runs(bool wanted, const std::string &block_reason, bool effect_quarantined) {
   return wanted && block_reason.empty() && !effect_quarantined;
}
