import type { GameCard, GameDelivery, GameReport, GameVerdict, GraphicsClue, InstallStatus, StoreClue } from "./api";

export const VERDICT_LABELS: Record<GameVerdict, string> = {
   ready: "Ready",
   caution: "Proceed with caution",
   blocked: "Not supported",
};

const DELIVERY_SENTENCES: Record<GameDelivery, string> = {
   dyldInsert: "PrismShade starts the game with its runtime inserted. Nothing about the game changes.",
   debuggerAttach:
      "PrismShade opens the game, then attaches a debugger to load its runtime. Nothing about the game changes.",
   resignThenInsert: "The game has to be re-signed first, then PrismShade starts it with its runtime inserted.",
   resignThenAttach:
      "The game has to be re-signed first, then PrismShade opens it and attaches a debugger to load its runtime.",
   unavailable: "PrismShade will not load into this game.",
};

export function describeDelivery(delivery: GameDelivery): string {
   return DELIVERY_SENTENCES[delivery];
}

// True when loading changes the game's signature, which only happens after the player agrees.
export function needsResign(report: GameReport): boolean {
   return report.delivery === "resignThenInsert" || report.delivery === "resignThenAttach";
}

export function canLoad(report: GameReport): boolean {
   return report.verdict !== "blocked" && report.delivery !== "unavailable";
}

export function matchesQuery(game: GameCard, query: string): boolean {
   const needle = query.trim().toLowerCase();

   return needle === "" || game.name.toLowerCase().includes(needle);
}

export function byName(first: GameCard, second: GameCard): number {
   return first.name.localeCompare(second.name, undefined, { sensitivity: "base" });
}

export interface Shelves {
   favorites: GameCard[];
   all: GameCard[];
   recent: GameCard[];
}

const RECENT_SHELF_SIZE = 8;

export function shelves(games: GameCard[], query: string): Shelves {
   const visible = games.filter((game) => matchesQuery(game, query));
   const all = [...visible].sort(byName);
   const recent = visible
      .filter((game) => game.lastPlayed !== null)
      .sort((first, second) => (second.lastPlayed ?? 0) - (first.lastPlayed ?? 0))
      .slice(0, RECENT_SHELF_SIZE);

   return { favorites: all.filter((game) => game.favorite), all, recent };
}

const MINUTE = 60;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

export function lastPlayedText(lastPlayed: number | null, now: number): string {
   if (lastPlayed === null) {
      return "Never";
   }

   const age = Math.max(0, now - lastPlayed);

   if (age < MINUTE) {
      return "Just now";
   }

   if (age < HOUR) {
      return `${Math.floor(age / MINUTE)} min ago`;
   }

   if (age < DAY) {
      return `${Math.floor(age / HOUR)} h ago`;
   }

   if (age < 2 * DAY) {
      return "Yesterday";
   }

   return new Date(lastPlayed * 1000).toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

export function isHandoffName(name: string): boolean {
   return name === "" || /^[A-Za-z_][A-Za-z0-9_]*$/.test(name);
}

const GRAPHICS_LABELS: Record<GraphicsClue, string> = {
   metal: "Metal",
   openGl: "OpenGL",
   moltenVk: "Vulkan through MoltenVK",
   translatedWindows: "Windows game through translation",
};

const STORE_LABELS: Record<StoreClue, string> = {
   steam: "Steam",
   eaApp: "EA app",
   battleNet: "Battle.net",
   epicOnlineServices: "Epic Online Services",
};

export function graphicsText(clues: GraphicsClue[]): string {
   return clues.map((clue) => GRAPHICS_LABELS[clue]).join(", ");
}

export function storeText(clues: StoreClue[]): string {
   return clues.map((clue) => STORE_LABELS[clue]).join(", ");
}

export function describeInstall(status: InstallStatus): { title: string; text: string; action: string } {
   if (status.installedVersion === null) {
      return {
         title: "Install PrismShade Games",
         text: "This puts PrismShade Games in your Applications folder and sets up the runtime that draws the effects.",
         action: "Install",
      };
   }

   if (status.installedVersion === status.version) {
      return {
         title: "PrismShade Games is installed",
         text: `Version ${status.version} is already in your Applications folder. Reinstalling fixes a damaged copy and keeps your library and settings.`,
         action: "Reinstall",
      };
   }

   return {
      title: "Update PrismShade Games",
      text: `Version ${status.installedVersion} is installed. This replaces it with version ${status.version} and updates the runtime. Your library and settings stay as they are.`,
      action: "Update",
   };
}

export function lastPlayedGame(games: GameCard[]): GameCard | null {
   const played = games.filter((game) => !game.missing && game.lastPlayed !== null);

   return played.reduce<GameCard | null>(
      (latest, game) => (latest === null || (game.lastPlayed ?? 0) > (latest.lastPlayed ?? 0) ? game : latest),
      null,
   );
}

export function librarySummary(games: GameCard[]): string {
   const running = games.filter((game) => game.running).length;
   const count = `${games.length} ${games.length === 1 ? "game" : "games"}`;

   return running > 0 ? `${count}, ${running} running` : count;
}
