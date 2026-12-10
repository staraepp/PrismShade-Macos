import { motion } from "motion/react";

import { iconUrl, type GameCard } from "../api";
import { toCss } from "../colour";
import { useGameColour } from "../hooks/useGameColour";

interface CoverProps {
   game: GameCard;
   index: number;
   onOpen: (path: string) => void;
}

const COVER_VARIANTS = {
   hidden: { opacity: 0, y: 18, scale: 0.97 },
   shown: (index: number) => ({
      opacity: 1,
      y: 0,
      scale: 1,
      transition: { type: "spring" as const, stiffness: 380, damping: 32, delay: 0.16 + Math.min(index, 14) * 0.04 },
   }),
} as const;

export function Cover({ game, index, onOpen }: CoverProps) {
   const icon = iconUrl(game.icon);
   const colour = useGameColour(game.name, icon);
   const note = game.missing ? "Not found" : game.running ? "Running" : null;

   return (
      <motion.button
         type="button"
         layout
         variants={COVER_VARIANTS}
         custom={index}
         initial="hidden"
         animate="shown"
         exit={{ opacity: 0, scale: 0.94, transition: { duration: 0.16 } }}
         whileHover={{ y: -5 }}
         whileTap={{ scale: 0.975 }}
         transition={{ type: "spring", stiffness: 500, damping: 34 }}
         className={`poster${game.missing ? " poster--missing" : ""}`}
         style={{ "--tint": toCss(colour) } as React.CSSProperties}
         onClick={() => onOpen(game.path)}
         aria-label={game.name}
      >
         <span className="poster__art" aria-hidden="true">
            <span className="poster__mark" />
            {icon !== null ? (
               <img className="poster__icon" src={icon} alt="" draggable={false} />
            ) : (
               <span className="poster__initial">{game.name.slice(0, 1)}</span>
            )}
         </span>
         <span className="poster__plate">
            <span className="poster__name">{game.name}</span>
            {note !== null ? (
               <span className={`poster__note poster__note--${game.missing ? "bad" : "live"}`}>{note}</span>
            ) : null}
         </span>
      </motion.button>
   );
}
