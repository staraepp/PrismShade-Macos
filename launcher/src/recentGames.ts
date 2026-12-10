import type { Join, RecentGame, RecentGames } from "./api";

const CACHE_KEY = "prismshade.launcher.recentGames";
// Roblox server IDs are UUIDs; anything else can't be rejoined.
const JOB_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// The last answer, shown while a new one is read so the Play page never
// starts empty. Anything stored that isn't a games list is ignored.
export function cachedRecentGames(): RecentGames | null {
   try {
      const stored: unknown = JSON.parse(localStorage.getItem(CACHE_KEY) ?? "null");
      const isObject = typeof stored === "object" && stored !== null;
      const hasGames = isObject && Array.isArray((stored as { games?: unknown }).games);

      return hasGames ? (stored as RecentGames) : null;
   } catch {
      return null;
   }
}

export function cacheRecentGames(recent: RecentGames) {
   localStorage.setItem(CACHE_KEY, JSON.stringify(recent));
}

export function gameName(game: RecentGame): string {
   return game.name ?? `Place ${game.placeId}`;
}

// Joins the game's start place, since a teleport can leave the last visit in a
// place that can't be joined directly.
export function joinGame(game: RecentGame): Join {
   return { placeId: game.rootPlaceId ?? game.placeId };
}

export function joinServer(game: RecentGame): Join | null {
   return JOB_ID.test(game.jobId) ? { placeId: game.placeId, jobId: game.jobId } : null;
}

export function timeAgo(seconds: number, now = Date.now()): string {
   const elapsed = Math.max(0, Math.floor(now / 1000) - seconds);
   const units: [number, string][] = [
      [365 * 86_400, "year"],
      [30 * 86_400, "month"],
      [7 * 86_400, "week"],
      [86_400, "day"],
      [3_600, "hour"],
      [60, "minute"],
   ];

   for (const [length, unit] of units) {
      const count = Math.floor(elapsed / length);

      if (count >= 1) {
         return count === 1 ? `1 ${unit} ago` : `${count} ${unit}s ago`;
      }
   }

   return "just now";
}

const COMPACT = new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });

// 57_512 -> "57.5K", as Roblox shows player counts.
export function compactCount(count: number): string {
   return COMPACT.format(count);
}

export function greeting(date = new Date()): string {
   const hour = date.getHours();

   if (hour >= 5 && hour < 12) {
      return "Good morning";
   }

   if (hour >= 12 && hour < 18) {
      return "Good afternoon";
   }

   return "Good evening";
}
