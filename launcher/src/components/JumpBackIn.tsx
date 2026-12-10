import { ArrowClockwise, Cube, Play } from "@phosphor-icons/react";
import * as m from "motion/react-m";
import { useState } from "react";

import type { RecentGame } from "../api";
import { useTilt } from "../pointerMotion";
import { gameName, timeAgo } from "../recentGames";

// As many as fit beside each other at the launcher's default size.
const SHOWN_GAMES = 4;

interface JumpBackInProps {
   games: RecentGame[];
   canJoin: boolean;
   refreshing: boolean;
   onJoin: (game: RecentGame) => void;
   onRefresh: () => void;
}

function GameIcon({ game }: { game: RecentGame }) {
   const [failed, setFailed] = useState(false);

   if (game.iconUrl === null || failed) {
      return (
         <span className="jump-game-icon jump-game-icon-empty" aria-hidden>
            {gameName(game).charAt(0)}
         </span>
      );
   }

   return <img className="jump-game-icon" src={game.iconUrl} alt="" onError={() => setFailed(true)} />;
}

// A tile leans towards the pointer; the large card on Home stays still.
const TILE_TILT_DEGREES = 4;

interface GameTileProps {
   game: RecentGame;
   canJoin: boolean;
   onJoin: (game: RecentGame) => void;
}

function GameTile({ game, canJoin, onJoin }: GameTileProps) {
   const tilt = useTilt(TILE_TILT_DEGREES);

   return (
      <m.button
         type="button"
         className="jump-game tilt pointer-light"
         disabled={!canJoin}
         title={`Join ${gameName(game)}`}
         onClick={() => onJoin(game)}
         style={tilt.style}
         {...tilt.handlers}
      >
         <GameIcon game={game} />
         <span className="jump-game-text">
            <span className="jump-game-name">{gameName(game)}</span>
            <span className="jump-game-note">{timeAgo(game.lastPlayed)}</span>
         </span>
         <Play className="jump-game-play" size={14} weight="fill" aria-hidden />
      </m.button>
   );
}

export default function JumpBackIn({ games, canJoin, refreshing, onJoin, onRefresh }: JumpBackInProps) {
   return (
      <section className="play-section" aria-labelledby="jump-title">
         <div className="play-heading">
            <div className="play-heading-text">
               <h2 id="jump-title">Jump back in</h2>
               <span>From your Roblox history on this Mac</span>
            </div>

            <button type="button" className="button-raised-quiet is-small" disabled={refreshing} onClick={onRefresh}>
               <ArrowClockwise className={refreshing ? "spin" : undefined} size={16} weight="bold" aria-hidden />
               Refresh
            </button>
         </div>

         {games.length === 0 ? (
            <div className="jump-empty">
               <Cube size={30} aria-hidden />
               <p>Games you play show up here, ready to rejoin in one click.</p>
            </div>
         ) : (
            <ul className="jump-games">
               {games.slice(0, SHOWN_GAMES).map((game) => (
                  <li key={game.universeId ?? `place-${game.placeId}`}>
                     <GameTile game={game} canJoin={canJoin} onJoin={onJoin} />
                  </li>
               ))}
            </ul>
         )}
      </section>
   );
}
