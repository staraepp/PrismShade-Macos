import { describe, expect, it } from "vitest";

import { fractionWithin, magnetOffset } from "./pointerMotion";

describe("fractionWithin", () => {
   it("gives 0 at the start of a span, 1 at the far end and 0.5 in the middle", () => {
      expect(fractionWithin(100, 100, 200)).toBe(0);
      expect(fractionWithin(300, 100, 200)).toBe(1);
      expect(fractionWithin(200, 100, 200)).toBe(0.5);
   });

   it("keeps a pointer outside the span at the nearest edge", () => {
      expect(fractionWithin(40, 100, 200)).toBe(0);
      expect(fractionWithin(900, 100, 200)).toBe(1);
   });

   it("rests in the middle for a span with no size", () => {
      expect(fractionWithin(50, 50, 0)).toBe(0.5);
      expect(fractionWithin(50, 50, -4)).toBe(0.5);
   });
});

describe("magnetOffset", () => {
   it("leans towards the pointer by a share of its distance", () => {
      expect(magnetOffset(20, -10, 120, 0.25, 6)).toEqual({ x: 5, y: -2.5 });
   });

   it("never leans further than the maximum pull on either axis", () => {
      expect(magnetOffset(100, -100, 200, 0.5, 6)).toEqual({ x: 6, y: -6 });
   });

   it("lets go once the pointer is out of reach", () => {
      expect(magnetOffset(100, 100, 120, 0.25, 6)).toEqual({ x: 0, y: 0 });
   });

   it("does not move when the pointer is on the centre", () => {
      expect(magnetOffset(0, 0, 120, 0.25, 6)).toEqual({ x: 0, y: 0 });
   });
});
