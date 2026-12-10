import { useEffect, useState } from "react";

import { getGameLooks, getRecentGames, setGameLook, type GameLooks, type PresetList, type RecentGame } from "../api";
import { GAME_LOOK_ROWS, lookFor, shownLook } from "../gameLooks";
import { cachedRecentGames, gameName, timeAgo } from "../recentGames";
import { SettingGroup, SettingRow } from "./SettingRow";

interface GameLooksSectionProps {
   presets: PresetList;
   robloxOpen: boolean;
}

// Game looks (ADR 0065): a preset per game, loaded when Roblox enters the game and undone when it
// leaves. Only the most recent games are offered, since they are the ones with names and places.
export default function GameLooksSection({ presets, robloxOpen }: GameLooksSectionProps) {
   const [games, setGames] = useState<RecentGame[]>(() => cachedRecentGames()?.games ?? []);
   const [looks, setLooks] = useState<GameLooks>({ looks: [] });
   const [saving, setSaving] = useState<number | null>(null);
   const [error, setError] = useState<string | null>(null);

   useEffect(() => {
      let cancelled = false;

      getGameLooks()
         .then((stored) => !cancelled && setLooks(stored))
         .catch((reason: unknown) => !cancelled && setError(String(reason)));
      getRecentGames()
         .then((recent) => !cancelled && setGames(recent.games))
         .catch(() => undefined);

      return () => {
         cancelled = true;
      };
   }, []);

   const shown = games.slice(0, GAME_LOOK_ROWS);
   const presetPaths = presets.presets.map((preset) => preset.path);

   if (shown.length === 0) {
      return (
         <div className="empty">
            <p className="empty-title">No games yet</p>
            <p>Games you play from this Mac appear here, so you can give each one its own look.</p>
         </div>
      );
   }

   async function choose(game: RecentGame, preset: string) {
      setSaving(game.placeId);
      setError(null);

      try {
         setLooks(await setGameLook(game.universeId, game.placeId, preset === "" ? null : preset));
      } catch (reason) {
         setError(String(reason));
      } finally {
         setSaving(null);
      }
   }

   return (
      <>
         <p className="game-looks-intro">
            Give a game its own look. PrismShade switches to it when Roblox joins the game and back to your
            preset when you leave.
         </p>
         <SettingGroup>
            {shown.map((game) => {
               const name = gameName(game);
               const look = shownLook(lookFor(looks, game), presetPaths);

               return (
                  <SettingRow
                     key={game.universeId ?? `place-${game.placeId}`}
                     title={name}
                     description={look === "" ? `Played ${timeAgo(game.lastPlayed)}` : "Switches when you join, back when you leave"}
                     control={
                        <select
                           className="select"
                           aria-label={`Look for ${name}`}
                           value={look}
                           disabled={saving !== null}
                           onChange={(event) => void choose(game, event.target.value)}
                        >
                           <option value="">Your preset</option>
                           {presets.presets.map((preset) => (
                              <option key={preset.path} value={preset.path}>
                                 {preset.name}
                              </option>
                           ))}
                        </select>
                     }
                  />
               );
            })}
         </SettingGroup>
         {error && <p className="action-error">{error}</p>}
         <p className="footnote">
            {robloxOpen
               ? "Changes here start with the next Play. A preset you pick in game stays until you pick another."
               : "Needs Roblox started from PrismShade. A preset you pick in game stays until you pick another."}
         </p>
      </>
   );
}
