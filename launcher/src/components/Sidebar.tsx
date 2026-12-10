import type { Icon } from "@phosphor-icons/react";
import * as m from "motion/react-m";

import appIcon from "../../src-tauri/icons/128x128@2x.png";
import { PAGE_ICONS } from "../pageIcons";
import Attribution from "./Attribution";

export type PageId =
   | "home"
   | "presets"
   | "clips"
   | "cursor"
   | "font"
   | "gameSettings"
   | "mods"
   | "appearance"
   | "settings"
   | "help";

interface PageEntry {
   id: PageId;
   label: string;
   icon: Icon;
}

interface PageSection {
   title: string;
   pages: PageEntry[];
}

const SECTIONS: PageSection[] = [
   {
      title: "Play",
      pages: [
         { id: "home", label: "Home", icon: PAGE_ICONS.home },
         { id: "presets", label: "Presets", icon: PAGE_ICONS.presets },
         { id: "clips", label: "Clips", icon: PAGE_ICONS.clips },
      ],
   },
   {
      title: "Roblox",
      pages: [
         { id: "cursor", label: "Cursor", icon: PAGE_ICONS.cursor },
         { id: "font", label: "Font", icon: PAGE_ICONS.font },
         { id: "gameSettings", label: "Game settings", icon: PAGE_ICONS.gameSettings },
         { id: "mods", label: "Mods", icon: PAGE_ICONS.mods },
      ],
   },
   {
      title: "Launcher",
      pages: [
         { id: "appearance", label: "Appearance", icon: PAGE_ICONS.appearance },
         { id: "settings", label: "Settings", icon: PAGE_ICONS.settings },
      ],
   },
];

// The highlight slides from the old page to the new one.
const ACTIVE_SPRING = { type: "spring", bounce: 0.18, visualDuration: 0.34 } as const;

const HELP: PageEntry = { id: "help", label: "Help", icon: PAGE_ICONS.help };

interface SidebarProps {
   page: PageId;
   logo: string | null;
   onSelect: (page: PageId) => void;
}

export default function Sidebar({ page, logo, onSelect }: SidebarProps) {
   const row = ({ id, label, icon: PageIcon }: PageEntry) => {
      const isActive = id === page;

      return (
         <button
            key={id}
            type="button"
            className={isActive ? "sidebar-row is-active" : "sidebar-row"}
            aria-current={isActive ? "page" : undefined}
            data-tour={`nav-${id}`}
            onClick={() => onSelect(id)}
         >
            {isActive && <m.span layoutId="sidebar-active" className="sidebar-active" transition={ACTIVE_SPRING} />}
            <PageIcon size={18} weight={isActive ? "fill" : "regular"} aria-hidden />
            {label}
         </button>
      );
   };

   return (
      <nav className="sidebar" aria-label="Pages">
         <div className="sidebar-brand">
            <img src={logo ?? appIcon} alt="" width={28} height={28} />
            PrismShade
         </div>

         {SECTIONS.map((section) => (
            <div key={section.title} className="sidebar-section" data-tour={`section-${section.title.toLowerCase()}`}>
               <h2 className="sidebar-section-title">{section.title}</h2>
               {section.pages.map(row)}
            </div>
         ))}

         <div className="sidebar-footer">
            {row(HELP)}
            <Attribution className="sidebar-attribution" />
         </div>
      </nav>
   );
}
