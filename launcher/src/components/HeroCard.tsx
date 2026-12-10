import { UsersThree } from "@phosphor-icons/react";
import * as m from "motion/react-m";
import { lazy, Suspense, useState, type ReactNode } from "react";

import type { RecentGame, Session } from "../api";
import { useLight } from "../pointerMotion";
import { compactCount, gameName, timeAgo } from "../recentGames";
import type { StatusSummary } from "../status";
import LaunchSteps from "./LaunchSteps";
import type { LogoMood } from "./LogoStage";

// three.js is most of the interface's code, so the window paints before it loads.
const LogoStage = lazy(() => import("./LogoStage"));

interface HeroCardProps {
   // The last game played; without one the card shows the logo.
   game: RecentGame | null;
   summary: StatusSummary;
   // Whether Roblox is open, which the card says in place of the status.
   robloxOpen: boolean;
   session: Session;
   accent: string;
   logo: string | null;
   logoMood: LogoMood;
   playHovered: boolean;
   stagePaused: boolean;
   children: ReactNode;
}

export default function HeroCard(props: HeroCardProps) {
   const { game, summary, robloxOpen, session, accent, logo, logoMood, playHovered, stagePaused, children } = props;
   const [failedArt, setFailedArt] = useState<string | null>(null);
   const light = useLight();

   const isHooked = session.phase === "running" && session.hooked;
   const showProgress = session.phase !== "idle" && !isHooked;
   const art = game?.artUrl ?? null;
   const showArt = art !== null && art !== failedArt;
   const status = robloxOpen && !showProgress ? "Roblox is open" : summary.brief;

   return (
      <m.section
         className={`hero pointer-light hero-${summary.tone}${showArt ? "" : " hero-no-art"}`}
         aria-live="polite"
         style={light.style}
         {...light.handlers}
      >
         {showArt ? (
            <img className="hero-art" src={art} alt="" onError={() => setFailedArt(art)} />
         ) : (
            <Suspense fallback={null}>
               <LogoStage accent={accent} logo={logo} mood={logoMood} playHovered={playHovered} paused={stagePaused} />
            </Suspense>
         )}

         <div className="hero-body">
            <span className="hero-pill">
               {game ? (
                  <>
                     <strong>Last played</strong>
                     <span className="hero-pill-dot" aria-hidden />
                     {timeAgo(game.lastPlayed)}
                  </>
               ) : (
                  <strong>PrismShade</strong>
               )}
            </span>

            <h2 className="hero-title">{game ? gameName(game) : summary.title}</h2>

            {showProgress ? (
               <LaunchSteps session={session} />
            ) : (
               <p className="hero-meta">
                  {game?.playing != null && (
                     <span>
                        <UsersThree size={18} weight="fill" aria-hidden />
                        {compactCount(game.playing)} playing now
                     </span>
                  )}
                  <span>
                     <span className="hero-status-dot" aria-hidden />
                     {status}
                  </span>
               </p>
            )}

            <div className="hero-actions">{children}</div>
         </div>
      </m.section>
   );
}
