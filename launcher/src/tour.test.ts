import { afterEach, describe, expect, it, vi } from "vitest";

import { SETTINGS_STORAGE_KEY } from "./settings";
import { OVERLAY_KEY } from "./status";
import {
   markTourShown,
   markTourStarted,
   paddedBox,
   placeCard,
   shouldStartTour,
   stepAfterKey,
   TOUR_STEPS,
   TOUR_STORAGE_KEY,
} from "./tour";

const WINDOW = { width: 1060, height: 700 };
const CARD = { width: 340, height: 220 };

function stubStorage(initial: Record<string, string> = {}) {
   const stored = new Map<string, string>(Object.entries(initial));

   vi.stubGlobal("localStorage", {
      getItem: (key: string) => stored.get(key) ?? null,
      setItem: (key: string, value: string) => void stored.set(key, value),
   });

   return stored;
}

describe("TOUR_STEPS", () => {
   it("opens on a centred welcome and closes on Help", () => {
      expect(TOUR_STEPS[0]?.id).toBe("welcome");
      expect(TOUR_STEPS[0]?.target).toBeNull();
      expect(TOUR_STEPS[TOUR_STEPS.length - 1]?.page).toBe("help");
   });

   it("gives every step a unique id, a title and some text", () => {
      expect(new Set(TOUR_STEPS.map((step) => step.id)).size).toBe(TOUR_STEPS.length);

      for (const step of TOUR_STEPS) {
         expect(step.title.length).toBeGreaterThan(0);
         expect(step.text.length).toBeGreaterThan(0);
      }
   });

   it("lights each sidebar target on the page it names, or a section for the group", () => {
      for (const step of TOUR_STEPS) {
         if (step.target?.startsWith("nav-")) {
            expect(step.target).toBe(`nav-${step.page}`);
         }
      }
   });

   it("teaches the overlay key the launcher shows everywhere else", () => {
      const overlay = TOUR_STEPS.find((step) => step.id === "overlay");

      expect(overlay?.key).toBe(OVERLAY_KEY);
      expect(overlay?.text).toContain(OVERLAY_KEY);
   });
});

describe("shouldStartTour", () => {
   afterEach(() => vi.unstubAllGlobals());

   it("starts on a launch that has no stored launcher data at all", () => {
      stubStorage();

      expect(shouldStartTour()).toBe(true);
   });

   it("does not start again once it was shown", () => {
      stubStorage();
      expect(markTourShown()).toBe(true);

      expect(shouldStartTour()).toBe(false);
   });

   it("leaves people who already have launcher settings alone", () => {
      stubStorage({ [SETTINGS_STORAGE_KEY]: "{}" });

      expect(shouldStartTour()).toBe(false);
   });

   it("never starts by itself when the storage cannot answer, so it cannot nag on every launch", () => {
      vi.stubGlobal("localStorage", {
         getItem: () => {
            throw new DOMException("denied", "SecurityError");
         },
         setItem: () => undefined,
      });

      expect(shouldStartTour()).toBe(false);
   });

   it("reports a record the storage refuses instead of throwing", () => {
      vi.stubGlobal("localStorage", {
         getItem: () => null,
         setItem: () => {
            throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
         },
      });

      expect(markTourShown()).toBe(false);
   });

   it("opens again on the next launch when it was started and not finished, even with settings saved", () => {
      stubStorage({ [SETTINGS_STORAGE_KEY]: "{}" });
      expect(markTourStarted()).toBe(true);

      expect(shouldStartTour()).toBe(true);
   });

   it("stops opening once it was finished or skipped", () => {
      stubStorage();
      markTourStarted();
      markTourShown();

      expect(shouldStartTour()).toBe(false);
   });

   it("does not reopen a finished tour when it is started again", () => {
      stubStorage();
      markTourShown();
      expect(markTourStarted()).toBe(true);

      expect(shouldStartTour()).toBe(false);
   });

   it("reads a record it cannot parse, or one without a done flag, as over", () => {
      stubStorage({ [TOUR_STORAGE_KEY]: "not json" });
      expect(shouldStartTour()).toBe(false);

      stubStorage({ [TOUR_STORAGE_KEY]: JSON.stringify({ version: 1 }) });
      expect(shouldStartTour()).toBe(false);

      stubStorage({ [TOUR_STORAGE_KEY]: "null" });
      expect(shouldStartTour()).toBe(false);

      stubStorage({ [TOUR_STORAGE_KEY]: JSON.stringify({ version: 1, done: "no" }) });
      expect(shouldStartTour()).toBe(false);
   });

   it("reports a started record the storage refuses instead of throwing", () => {
      vi.stubGlobal("localStorage", {
         getItem: () => null,
         setItem: () => {
            throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
         },
      });

      expect(markTourStarted()).toBe(false);
   });

   it("keeps its record under its own key, apart from the settings", () => {
      const stored = stubStorage();

      markTourShown();

      expect([...stored.keys()]).toEqual([TOUR_STORAGE_KEY]);
   });
});

describe("paddedBox", () => {
   it("grows the box and stays inside the window", () => {
      expect(paddedBox({ x: 100, y: 100, width: 50, height: 40 }, 8, WINDOW)).toEqual({
         x: 92,
         y: 92,
         width: 66,
         height: 56,
      });
      expect(paddedBox({ x: 2, y: 2, width: 50, height: 40 }, 8, WINDOW)).toEqual({ x: 0, y: 0, width: 60, height: 50 });
      expect(paddedBox({ x: 1040, y: 680, width: 40, height: 40 }, 8, WINDOW)).toEqual({
         x: 1032,
         y: 672,
         width: 28,
         height: 28,
      });
   });
});

describe("placeCard", () => {
   it("centres the card when nothing is lit", () => {
      expect(placeCard(null, CARD, WINDOW)).toEqual({ x: 360, y: 240, side: "centre" });
   });

   it("puts the card to the right of a sidebar row, level with it", () => {
      const row = { x: 12, y: 150, width: 190, height: 34 };
      const placed = placeCard(row, CARD, WINDOW);

      expect(placed.side).toBe("right");
      expect(placed.x).toBe(12 + 190 + 16);
      expect(placed.y).toBe(Math.round(150 + 17 - CARD.height / 2));
   });

   it("keeps a tall card inside the window when the row is near the top or the bottom", () => {
      const top = placeCard({ x: 12, y: 4, width: 190, height: 34 }, CARD, WINDOW);
      const bottom = placeCard({ x: 12, y: 660, width: 190, height: 34 }, CARD, WINDOW);

      expect(top.y).toBe(16);
      expect(bottom.y).toBe(WINDOW.height - CARD.height - 16);
   });

   it("goes below a box that has no room beside it", () => {
      const wide = { x: 20, y: 100, width: 1000, height: 60 };
      const placed = placeCard(wide, CARD, WINDOW);

      expect(placed.side).toBe("below");
      expect(placed.y).toBe(100 + 60 + 16);
   });

   it("goes above a box at the bottom when there is no room beside or below", () => {
      const wide = { x: 20, y: 560, width: 1000, height: 100 };
      const placed = placeCard(wide, CARD, WINDOW);

      expect(placed.side).toBe("above");
      expect(placed.y).toBe(560 - 16 - CARD.height);
   });

   it("falls back to the middle when the box leaves no room anywhere", () => {
      const everything = { x: 0, y: 0, width: WINDOW.width, height: WINDOW.height };

      expect(placeCard(everything, CARD, WINDOW).side).toBe("centre");
   });

   it("never places the card outside the window", () => {
      const spots = [
         { x: 0, y: 0, width: 40, height: 40 },
         { x: 1020, y: 0, width: 40, height: 40 },
         { x: 0, y: 660, width: 40, height: 40 },
         { x: 1020, y: 660, width: 40, height: 40 },
         { x: 500, y: 330, width: 60, height: 40 },
      ];

      for (const spot of spots) {
         const placed = placeCard(spot, CARD, WINDOW);

         expect(placed.x).toBeGreaterThanOrEqual(0);
         expect(placed.y).toBeGreaterThanOrEqual(0);
         expect(placed.x + CARD.width).toBeLessThanOrEqual(WINDOW.width);
         expect(placed.y + CARD.height).toBeLessThanOrEqual(WINDOW.height);
      }
   });
});

describe("stepAfterKey", () => {
   it("leaves on Escape", () => {
      expect(stepAfterKey("Escape", 2, 7)).toBe("leave");
   });

   it("moves with the arrows and stops at the first step going back", () => {
      expect(stepAfterKey("ArrowRight", 2, 7)).toBe(3);
      expect(stepAfterKey("ArrowLeft", 2, 7)).toBe(1);
      expect(stepAfterKey("ArrowLeft", 0, 7)).toBe(0);
   });

   it("finishes when the right arrow is pressed on the last step", () => {
      expect(stepAfterKey("ArrowRight", 6, 7)).toBe("leave");
   });

   it("leaves every other key to the focused button", () => {
      expect(stepAfterKey("Enter", 2, 7)).toBeNull();
      expect(stepAfterKey(" ", 2, 7)).toBeNull();
      expect(stepAfterKey("Tab", 2, 7)).toBeNull();
   });
});
