import { describe, expect, it } from "vitest";

import type { GameCard } from "./api";
import type { InstallStatus } from "./api";
import {
   describeInstall,
   graphicsText,
   isHandoffName,
   lastPlayedGame,
   lastPlayedText,
   librarySummary,
   shelves,
   storeText,
} from "./library";

function game(name: string, extra: Partial<GameCard> = {}): GameCard {
   return {
      path: `/Applications/${name}.app`,
      name,
      icon: null,
      addedAt: 0,
      lastPlayed: null,
      favorite: false,
      handoffEnv: null,
      running: false,
      missing: false,
      ...extra,
   };
}

describe("library shelves", () => {
   const games = [
      game("Zeta", { lastPlayed: 100 }),
      game("alpha", { favorite: true }),
      game("Mid", { lastPlayed: 300, favorite: true }),
   ];

   it("sorts all games by name without regard to case", () => {
      expect(shelves(games, "").all.map((entry) => entry.name)).toEqual(["alpha", "Mid", "Zeta"]);
   });

   it("lists recently played games newest first and leaves out never-played ones", () => {
      expect(shelves(games, "").recent.map((entry) => entry.name)).toEqual(["Mid", "Zeta"]);
   });

   it("keeps favorites in name order", () => {
      expect(shelves(games, "").favorites.map((entry) => entry.name)).toEqual(["alpha", "Mid"]);
   });

   it("filters every shelf by the search text", () => {
      const found = shelves(games, " ZE ");

      expect(found.all.map((entry) => entry.name)).toEqual(["Zeta"]);
      expect(found.recent.map((entry) => entry.name)).toEqual(["Zeta"]);
      expect(found.favorites).toEqual([]);
   });

   it("shows at most eight recent games", () => {
      const many = Array.from({ length: 12 }, (_, index) => game(`G${index}`, { lastPlayed: index + 1 }));

      expect(shelves(many, "").recent).toHaveLength(8);
   });
});

describe("lastPlayedText", () => {
   it("words how long ago", () => {
      expect(lastPlayedText(null, 1000)).toBe("Never");
      expect(lastPlayedText(990, 1000)).toBe("Just now");
      expect(lastPlayedText(1000 - 5 * 60, 1000)).toBe("5 min ago");
      expect(lastPlayedText(1000 - 3 * 3600, 1000)).toBe("3 h ago");
      expect(lastPlayedText(1000 - 30 * 3600, 1000)).toBe("Yesterday");
   });
});

describe("isHandoffName", () => {
   it("accepts only plain variable names or nothing", () => {
      expect(isHandoffName("")).toBe(true);
      expect(isHandoffName("EALaunchCode")).toBe(true);
      expect(isHandoffName("A=1")).toBe(false);
      expect(isHandoffName("1A")).toBe(false);
   });
});

describe("clue text", () => {
   it("words the detected graphics and stores", () => {
      expect(graphicsText(["metal", "moltenVk"])).toBe("Metal, Vulkan through MoltenVK");
      expect(storeText(["eaApp"])).toBe("EA app");
      expect(storeText([])).toBe("");
   });
});

describe("installing", () => {
   const status = (installedVersion: string | null): InstallStatus => ({
      origin: "diskImage",
      version: "0.2.0",
      installedVersion,
      installPath: "/Applications/PrismShade Games.app",
   });

   it("installs, updates or reinstalls depending on what is already there", () => {
      expect(describeInstall(status(null)).action).toBe("Install");
      expect(describeInstall(status("0.1.0")).action).toBe("Update");
      expect(describeInstall(status("0.1.0")).text).toContain("0.1.0");
      expect(describeInstall(status("0.2.0")).action).toBe("Reinstall");
   });
});

describe("the library overview", () => {
   it("finds the game played last, ignoring missing ones", () => {
      const games = [
         game("A", { lastPlayed: 10 }),
         game("B", { lastPlayed: 30, missing: true }),
         game("C", { lastPlayed: 20 }),
         game("D"),
      ];

      expect(lastPlayedGame(games)?.name).toBe("C");
      expect(lastPlayedGame([game("D")])).toBeNull();
   });

   it("counts games and running games", () => {
      expect(librarySummary([])).toBe("0 games");
      expect(librarySummary([game("A")])).toBe("1 game");
      expect(librarySummary([game("A", { running: true }), game("B")])).toBe("2 games, 1 running");
   });
});
