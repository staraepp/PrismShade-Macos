import type { GameLooks, RecentGame } from "./api";

// The games the Presets page offers looks for: the most recent ones, newest first.
export const GAME_LOOK_ROWS = 6;

// The preset chosen for a game, matched as the launcher matches a join: by universe when both
// sides know it, otherwise by place.
export function lookFor(looks: GameLooks, game: Pick<RecentGame, "universeId" | "placeId">): string | null {
   const look = looks.looks.find((candidate) => {
      const bothKnowUniverse = candidate.universeId !== null && game.universeId !== null;

      return bothKnowUniverse ? candidate.universeId === game.universeId : candidate.placeId === game.placeId;
   });

   return look?.preset ?? null;
}

// A look whose preset file is gone is shown as no look, so the menu never names a missing file.
export function shownLook(look: string | null, presetPaths: string[]): string {
   return look !== null && presetPaths.includes(look) ? look : "";
}
