import type { Icon } from "@phosphor-icons/react";

import type { PageId } from "./Sidebar";

export interface LoadoutItem {
   page: PageId;
   icon: Icon;
   label: string;
   // A choice other than Roblox's own default, shown with the accent.
   isCustom: boolean;
   // Draws the label in a loaded font, such as the font chosen for Roblox.
   labelFont?: string;
}

interface LoadoutProps {
   items: LoadoutItem[];
   onOpen: (page: PageId) => void;
}

export default function Loadout({ items, onOpen }: LoadoutProps) {
   return (
      <section className="play-section" aria-labelledby="loadout-title">
         <div className="play-heading">
            <div className="play-heading-text">
               <h2 id="loadout-title">Your loadout</h2>
               <span>Applied every time you play</span>
            </div>
         </div>

         <div className="loadout-chips">
            {items.map(({ page, icon: ItemIcon, label, isCustom, labelFont }) => (
               <button
                  key={page}
                  type="button"
                  className={isCustom ? "loadout-chip is-custom" : "loadout-chip"}
                  onClick={() => onOpen(page)}
               >
                  <span className="loadout-chip-icon">
                     <ItemIcon size={17} weight={isCustom ? "bold" : "regular"} aria-hidden />
                  </span>
                  <span className="loadout-chip-label" style={labelFont ? { fontFamily: `"${labelFont}"` } : undefined}>
                     {label}
                  </span>
               </button>
            ))}
         </div>
      </section>
   );
}
