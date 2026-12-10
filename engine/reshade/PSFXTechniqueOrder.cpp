#include "PSFXTechniqueOrder.h"

#include <algorithm>
#include <map>
#include <string>
#include <tuple>
#include <utility>

std::vector<size_t> ps_fx_technique_order(const std::vector<PSFXTechniqueOrderItem> &items) {
   // An effect's techniques at one position sort under the label of the first one
   // declared, so they stay together; the effect and declaration order break ties.
   // A key per technique, compared whole, keeps the comparison a strict weak
   // ordering, as std::sort needs.
   std::map<std::pair<size_t, size_t>, size_t> first_of_group;

   for (size_t index = 0; index < items.size(); index++) {
      first_of_group.emplace(std::make_pair(items[index].effect, items[index].position), index);
   }

   auto key = [&](size_t index) {
      const PSFXTechniqueOrderItem &item = items[index];
      const std::string &group_label = items[first_of_group.at({item.effect, item.position})].label;

      return std::tuple<size_t, const std::string &, size_t, size_t>(item.position, group_label, item.effect, index);
   };

   std::vector<size_t> order(items.size());

   for (size_t index = 0; index < order.size(); index++) {
      order[index] = index;
   }

   std::sort(order.begin(), order.end(), [&](size_t left, size_t right) { return key(left) < key(right); });

   return order;
}
