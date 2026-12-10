import { ArrowRight, Play } from "@phosphor-icons/react";
import { AnimatePresence, motion } from "motion/react";

import { iconUrl, type GameCard } from "../api";
import { Logo } from "../components/Logo";
import { Aurora } from "../components/Shader";
import { Cover } from "../components/Cover";
import { useGameColour } from "../hooks/useGameColour";
import { useNow } from "../hooks/useNow";
import { lastPlayedText, librarySummary, shelves } from "../library";

interface HomeProps {
   games: GameCard[];
   query: string;
   showFeatured: boolean;
   runtimeMissing: boolean;
   onOpen: (path: string) => void;
   onAdd: () => void;
}

function Featured({ game, onOpen }: { game: GameCard; onOpen: (path: string) => void }) {
   const icon = iconUrl(game.icon);
   const colour = useGameColour(game.name, icon);
   const now = useNow(30_000);

   return (
      <motion.button
         type="button"
         className="featured"
         initial={{ opacity: 0, y: 14 }}
         animate={{ opacity: 1, y: 0 }}
         transition={{ type: "spring", stiffness: 260, damping: 30, delay: 0.05 }}
         whileTap={{ scale: 0.992 }}
         onClick={() => onOpen(game.path)}
      >
         <Aurora colour={colour} className="featured__shader" />
         <span className="featured__shade" />
         <span className="featured__text">
            <span className="featured__kicker">{game.running ? "Running now" : "Jump back in"}</span>
            <span className="featured__title">{game.name}</span>
            <span className="featured__meta">
               {game.running ? "Open its page" : `Last played ${lastPlayedText(game.lastPlayed, now)}`}
            </span>
         </span>
         <span className="featured__art" aria-hidden="true">
            {icon !== null ? <img src={icon} alt="" draggable={false} /> : <span>{game.name.slice(0, 1)}</span>}
         </span>
         <span className="featured__go" aria-hidden="true">
            <Play size={20} weight="fill" />
         </span>
      </motion.button>
   );
}

function EmptyLibrary({ onAdd }: { onAdd: () => void }) {
   return (
      <div className="empty">
         <motion.div
            className="empty__logo"
            initial={{ opacity: 0, scale: 0.8, rotate: -13 }}
            animate={{ opacity: 1, scale: 1, rotate: 0 }}
            transition={{ type: "spring", stiffness: 180, damping: 18 }}
         >
            <motion.div animate={{ y: [0, -6, 0] }} transition={{ duration: 5, repeat: Infinity, ease: "easeInOut" }}>
               <Logo size={96} />
            </motion.div>
         </motion.div>
         <motion.h1
            className="empty__title"
            initial={{ opacity: 0, y: 10 }}
            animate={{ opacity: 1, y: 0 }}
            transition={{ delay: 0.12 }}
         >
            Add your first game
         </motion.h1>
         <motion.p
            className="empty__text"
            initial={{ opacity: 0, y: 10 }}
            animate={{ opacity: 1, y: 0 }}
            transition={{ delay: 0.2 }}
         >
            PrismShade checks a game before it loads anything into it, and asks before it changes anything.
         </motion.p>
         <motion.button
            type="button"
            className="button button--primary"
            initial={{ opacity: 0, y: 10 }}
            animate={{ opacity: 1, y: 0 }}
            transition={{ delay: 0.28 }}
            whileTap={{ scale: 0.97 }}
            onClick={onAdd}
         >
            Find games
            <ArrowRight size={14} weight="bold" aria-hidden="true" />
         </motion.button>
      </div>
   );
}

export function Home({ games, query, showFeatured, runtimeMissing, onOpen, onAdd }: HomeProps) {
   if (games.length === 0) {
      return <EmptyLibrary onAdd={onAdd} />;
   }

   const { recent, all } = shelves(games, query);
   const searching = query.trim() !== "";
   const featured = searching || !showFeatured ? null : (recent[0] ?? null);
   const rest = featured === null ? all : all.filter((game) => game.path !== featured.path);

   return (
      <div className="home">
         <header className="page-head">
            <h1 className="page-title">Library</h1>
            <p className="page-meta">{librarySummary(games)}</p>
         </header>

         {runtimeMissing ? (
            <p className="banner banner--bad" role="alert">
               The PrismShade runtime is missing from this app, so games cannot load effects. Reinstall PrismShade Games from its disk image.
            </p>
         ) : null}

         {featured !== null ? <Featured game={featured} onOpen={onOpen} /> : null}

         {rest.length > 0 ? (
            <section aria-label="All games">
               <h2 className="label">
                  <span>{searching ? "Results" : "All games"}</span>
                  <span className="label__count">{String(rest.length).padStart(2, "0")}</span>
               </h2>
               <div className="grid">
                  <AnimatePresence mode="popLayout">
                     {rest.map((game, index) => (
                        <Cover key={game.path} game={game} index={index} onOpen={onOpen} />
                     ))}
                  </AnimatePresence>
               </div>
            </section>
         ) : featured === null ? (
            <p className="muted">No game matches that search.</p>
         ) : null}
      </div>
   );
}
