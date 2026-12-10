import { UserCircle } from "@phosphor-icons/react";
import { useState } from "react";

import type { Player } from "../api";
import { greeting } from "../recentGames";

interface GreetingProps {
   // The account that played last; unknown until a game was played.
   player: Player | null;
   subtitle: string;
}

export default function Greeting({ player, subtitle }: GreetingProps) {
   const [failedAvatar, setFailedAvatar] = useState<string | null>(null);
   const avatar = player?.avatarUrl ?? null;
   const showAvatar = avatar !== null && avatar !== failedAvatar;

   return (
      <header className="greeting">
         <span className="greeting-avatar">
            {showAvatar ? (
               <img src={avatar} alt="" onError={() => setFailedAvatar(avatar)} />
            ) : (
               <UserCircle size={34} weight="fill" aria-hidden />
            )}
         </span>

         <div className="greeting-text">
            <h1 className="greeting-title">
               {greeting()}
               {player && `, ${player.displayName}`}
            </h1>
            <p className="greeting-subtitle">{subtitle}</p>
         </div>
      </header>
   );
}
