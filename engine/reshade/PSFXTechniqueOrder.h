#pragma once

#include <cstddef>
#include <string>
#include <vector>

// What the technique list is ordered by. `position` is the technique's place in the
// preset's TechniqueSorting (or Techniques) list, the same past-the-end value for
// every technique the list leaves out; `label` is its ui_label or name in upper case.
struct PSFXTechniqueOrderItem {
   size_t position = 0;
   size_t effect = 0;
   std::string label;
};

// The techniques' indices in list order: by position, and techniques at the same
// position by their effect, kept together in declaration order.
std::vector<size_t> ps_fx_technique_order(const std::vector<PSFXTechniqueOrderItem> &items);
