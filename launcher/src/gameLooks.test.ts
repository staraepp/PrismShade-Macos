import { describe, expect, it } from "vitest";

import type { GameLooks } from "./api";
import { lookFor, shownLook } from "./gameLooks";

const looks: GameLooks = {
   looks: [
      { universeId: 10, placeId: 100, preset: "/p/Glossy.ini" },
      { universeId: null, placeId: 200, preset: "/p/Night.ini" },
   ],
};

describe("game looks", () => {
   it("finds a look by universe, or by place when either side lacks one", () => {
      expect(lookFor(looks, { universeId: 10, placeId: 101 })).toBe("/p/Glossy.ini");
      expect(lookFor(looks, { universeId: null, placeId: 100 })).toBe("/p/Glossy.ini");
      expect(lookFor(looks, { universeId: 20, placeId: 200 })).toBe("/p/Night.ini");
      expect(lookFor(looks, { universeId: 30, placeId: 300 })).toBeNull();
   });

   it("does not match another game in the same place number when both know the universe", () => {
      expect(lookFor(looks, { universeId: 11, placeId: 100 })).toBeNull();
   });

   it("shows a look whose preset file is gone as no look", () => {
      expect(shownLook("/p/Glossy.ini", ["/p/Glossy.ini"])).toBe("/p/Glossy.ini");
      expect(shownLook("/p/Gone.ini", ["/p/Glossy.ini"])).toBe("");
      expect(shownLook(null, ["/p/Glossy.ini"])).toBe("");
   });
});
