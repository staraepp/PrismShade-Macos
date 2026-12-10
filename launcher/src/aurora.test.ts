import { describe, expect, it } from "vitest";

import { auroraPalette, mixColours, parseHex, shaderBudget, toHex } from "./aurora";

function brightness(hex: string): number {
   const { r, g, b } = parseHex(hex);

   return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

describe("auroraPalette", () => {
   it("gives four valid colours for every accent the launcher offers", () => {
      for (const accent of ["#2a6de8", "#7657e0", "#1a8058", "#c4433a", "#c98512", "#b8408f"]) {
         for (const light of [false, true]) {
            const palette = auroraPalette(accent, light);

            expect(palette).toHaveLength(4);
            palette.forEach((colour) => expect(colour).toMatch(/^#[0-9a-f]{6}$/));
         }
      }
   });

   it("keeps the dark window dark, deepest colour first, and never brighter than the accent", () => {
      const palette = auroraPalette("#2a6de8", false);
      const accent = brightness("#2a6de8");

      palette.forEach((colour) => expect(brightness(colour)).toBeLessThan(accent));
      expect(brightness(palette[0])).toBeLessThan(brightness(palette[1]));
      expect(brightness(palette[1])).toBeLessThan(brightness(palette[2]));
   });

   it("keeps the light window light", () => {
      const palette = auroraPalette("#2a6de8", true);
      const accent = brightness("#2a6de8");

      palette.forEach((colour) => expect(brightness(colour)).toBeGreaterThan(accent));
      expect(brightness(palette[0])).toBeGreaterThan(brightness(palette[2]));
   });

   it("keeps the hue of the accent", () => {
      const [, , rich] = auroraPalette("#c4433a", false);
      const { r, g, b } = parseHex(rich);

      expect(r).toBeGreaterThan(g);
      expect(r).toBeGreaterThan(b);
   });

   it("falls back to the default blue for a colour that is not a six digit hex", () => {
      expect(auroraPalette("blue", false)).toEqual(auroraPalette("#2a6de8", false));
      expect(auroraPalette("#12", true)).toEqual(auroraPalette("#2a6de8", true));
   });
});

describe("colour helpers", () => {
   it("round-trips a hex colour", () => {
      expect(toHex(parseHex("#1a8058"))).toBe("#1a8058");
   });

   it("mixes between two colours and clamps what it writes", () => {
      expect(mixColours({ r: 0, g: 0, b: 0 }, { r: 200, g: 100, b: 50 }, 0.5)).toEqual({ r: 100, g: 50, b: 25 });
      expect(toHex({ r: -20, g: 300, b: 127.6 })).toBe("#00ff80");
   });
});

describe("shaderBudget", () => {
   it("leaves a Mac with its own graphics memory alone", () => {
      expect(shaderBudget(false, 900_000, 0.1)).toEqual({ maxPixelCount: 900_000, speed: 0.1 });
   });

   it("draws fewer pixels, more slowly, on a low power Mac", () => {
      const budget = shaderBudget(true, 900_000, 0.1);

      expect(budget.maxPixelCount).toBe(360_000);
      expect(budget.speed).toBeCloseTo(0.06);
   });
});
