import { describe, expect, it } from "vitest";

import { shaderBudget } from "./appearance";

describe("shaderBudget", () => {
   it("leaves the size and speed alone on a capable machine", () => {
      expect(shaderBudget(false, 700_000, 0.35)).toEqual({ maxPixelCount: 700_000, speed: 0.35 });
   });

   it("draws fewer pixels and moves slower on a light machine", () => {
      const budget = shaderBudget(true, 700_000, 0.35);

      expect(budget.maxPixelCount).toBe(280_000);
      expect(budget.speed).toBeCloseTo(0.21);
   });
});
