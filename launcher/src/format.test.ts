import { describe, expect, it } from "vitest";

import { shortHash } from "./format";

describe("shortHash", () => {
   it("keeps the first sixteen characters of a long hash", () => {
      const sha256 = "246ffc33818370e65152a5af9471ebfb7bf398902d178b2ff8f296cce09dea95";
      expect(shortHash(sha256)).toBe("246ffc33818370e6...");
   });

   it("leaves a short value whole", () => {
      expect(shortHash("0371e2107c4a")).toBe("0371e2107c4a");
   });
});
