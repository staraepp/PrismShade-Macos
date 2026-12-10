import { describe, expect, it } from "vitest";

import { ATTRIBUTION_ADDRESS, ATTRIBUTION_LEAD, ATTRIBUTION_LINE } from "./attribution";

describe("attribution", () => {
   it("reads as agreed", () => {
      expect(ATTRIBUTION_LINE).toBe("Created and maintained by the people at discord.gg/prismshade.");
   });

   it("is the lead and the address, in that order", () => {
      expect(ATTRIBUTION_LINE.startsWith(ATTRIBUTION_LEAD)).toBe(true);
      expect(ATTRIBUTION_LINE.includes(ATTRIBUTION_ADDRESS)).toBe(true);
      expect(ATTRIBUTION_LINE.indexOf(ATTRIBUTION_LEAD)).toBeLessThan(ATTRIBUTION_LINE.indexOf(ATTRIBUTION_ADDRESS));
   });
});
