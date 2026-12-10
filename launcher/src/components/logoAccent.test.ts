import { SRGBColorSpace } from "three";
import { describe, expect, it } from "vitest";

import { accentColour } from "./logoAccent";

describe("accentColour", () => {
   it("converts the accent from sRGB to the linear working space once", () => {
      const colour = accentColour("#2a6de8");

      expect(colour.r).toBeCloseTo(0.023153, 5);
      expect(colour.g).toBeCloseTo(0.152926, 5);
      expect(colour.b).toBeCloseTo(0.806952, 5);
      expect(colour.getHexString(SRGBColorSpace)).toBe("2a6de8");
   });
});
