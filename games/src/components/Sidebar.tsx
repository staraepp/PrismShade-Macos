import { GearSix, MagnifyingGlass, Plus, SquaresFour } from "@phosphor-icons/react";
import { motion } from "motion/react";
import { useEffect, useRef } from "react";

import { iconUrl, type GameCard } from "../api";
import { shelves } from "../library";
import { Attribution } from "./Attribution";
import { Tip } from "./controls";
import { Logo } from "./Logo";

interface SidebarProps {
   games: GameCard[];
   query: string;
   selected: string | null;
   page: "library" | "settings";
   onQuery: (query: string) => void;
   onSelect: (path: string | null) => void;
   onSettings: () => void;
   onAdd: () => void;
}

const SPRING = { type: "spring", stiffness: 520, damping: 42 } as const;

function ActiveMark() {
   return <motion.span className="row__active" layoutId="sidebar-active" transition={SPRING} />;
}

function Running() {
   return (
      <span className="live" role="img" aria-label="Running">
         <span className="live__ring" />
      </span>
   );
}

function Row({ game, active, onSelect }: { game: GameCard; active: boolean; onSelect: (path: string) => void }) {
   const icon = iconUrl(game.icon);

   return (
      <motion.li layout="position" variants={ROW_VARIANTS}>
         <button
            type="button"
            className={`row${active ? " row--active" : ""}${game.missing ? " row--missing" : ""}`}
            aria-current={active ? "page" : undefined}
            onClick={() => onSelect(game.path)}
         >
            {active ? <ActiveMark /> : null}
            <span className="row__icon" aria-hidden="true">
               {icon !== null ? <img src={icon} alt="" draggable={false} /> : null}
            </span>
            <span className="row__name">{game.name}</span>
            {game.running ? <Running /> : null}
         </button>
      </motion.li>
   );
}

const ROW_VARIANTS = {
   hidden: { opacity: 0, x: -10 },
   shown: { opacity: 1, x: 0, transition: { type: "spring", stiffness: 420, damping: 34 } },
} as const;

const LIST_VARIANTS = {
   hidden: {},
   shown: { transition: { staggerChildren: 0.035, delayChildren: 0.12 } },
} as const;

function Shelf({ title, games, selected, onSelect }: {
   title: string;
   games: GameCard[];
   selected: string | null;
   onSelect: (path: string) => void;
}) {
   if (games.length === 0) {
      return null;
   }

   return (
      <section className="shelf" aria-label={title}>
         <h2 className="shelf__label">
            <span>{title}</span>
            <span className="shelf__count">{String(games.length).padStart(2, "0")}</span>
         </h2>
         <motion.ul variants={LIST_VARIANTS} initial="hidden" animate="shown">
            {games.map((game) => (
               <Row key={game.path} game={game} active={selected === game.path} onSelect={onSelect} />
            ))}
         </motion.ul>
      </section>
   );
}

export function Sidebar({ games, query, selected, page, onQuery, onSelect, onSettings, onAdd }: SidebarProps) {
   const { favorites, all } = shelves(games, query);
   const others = all.filter((game) => !game.favorite);
   const search = useRef<HTMLInputElement>(null);
   const inLibrary = page === "library";

   useEffect(() => {
      const focusSearch = (event: KeyboardEvent) => {
         if (event.metaKey && event.key.toLowerCase() === "k") {
            event.preventDefault();
            search.current?.focus();
            search.current?.select();
         }
      };

      window.addEventListener("keydown", focusSearch);

      return () => window.removeEventListener("keydown", focusSearch);
   }, []);

   return (
      <aside className="sidebar">
         <div className="sidebar__drag" data-tauri-drag-region />
         <div className="brand">
            <Logo size={32} />
            <span className="brand__text">
               <span className="brand__name">PrismShade</span>
               <span className="brand__product">Games</span>
            </span>
         </div>

         <div className="sidebar__tools">
            <label className="search">
               <MagnifyingGlass size={14} weight="bold" aria-hidden="true" />
               <input
                  ref={search}
                  type="search"
                  value={query}
                  placeholder="Search"
                  aria-label="Search games"
                  onChange={(event) => onQuery(event.target.value)}
               />
               <kbd className="search__key" aria-hidden="true">
                  ⌘K
               </kbd>
            </label>
            <Tip label="Add a game" side="bottom">
               <button type="button" className="tool" aria-label="Add a game" onClick={onAdd}>
                  <Plus size={16} weight="bold" aria-hidden="true" />
               </button>
            </Tip>
         </div>

         <button
            type="button"
            className={`row row--nav${inLibrary && selected === null ? " row--active" : ""}`}
            aria-current={inLibrary && selected === null ? "page" : undefined}
            onClick={() => onSelect(null)}
         >
            {inLibrary && selected === null ? <ActiveMark /> : null}
            <SquaresFour size={18} weight="duotone" aria-hidden="true" />
            <span className="row__name">Library</span>
         </button>

         <nav className="sidebar__list" aria-label="Games">
            <Shelf title="Favorites" games={favorites} selected={inLibrary ? selected : null} onSelect={onSelect} />
            <Shelf
               title={favorites.length > 0 ? "All games" : "Games"}
               games={others}
               selected={inLibrary ? selected : null}
               onSelect={onSelect}
            />
            {all.length === 0 ? (
               <p className="sidebar__empty">{games.length === 0 ? "No games yet" : "Nothing matches"}</p>
            ) : null}
         </nav>

         <button
            type="button"
            className={`row row--nav row--foot${page === "settings" ? " row--active" : ""}`}
            aria-current={page === "settings" ? "page" : undefined}
            onClick={onSettings}
         >
            {page === "settings" ? <ActiveMark /> : null}
            <GearSix size={18} weight="duotone" aria-hidden="true" />
            <span className="row__name">Settings</span>
         </button>

         <Attribution className="sidebar__attribution" />
      </aside>
   );
}
