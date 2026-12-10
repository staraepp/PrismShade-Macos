import { describe, expect, it } from "vitest";

import type { Session } from "./api";
import { describeFailure } from "./failures";
import { isBusy, summarize } from "./status";

const UPDATING: Session = { phase: "updatingRoblox" };

describe("an update hand-off", () => {
   it("keeps Play from starting another attempt", () => {
      expect(isBusy(UPDATING)).toBe(true);
      expect(isBusy({ phase: "idle" })).toBe(false);
   });

   it("says Roblox is updating and that PrismShade opens it again", () => {
      const summary = summarize(null, null, UPDATING);

      expect(summary.tone).toBe("busy");
      expect(summary.title).toBe("Roblox is updating");
      expect(summary.subtitle).toContain("opens it again");
      expect(summary.brief).toBe("Roblox is updating");
   });

   it("explains a follow-up that could not finish and offers the log", () => {
      const copy = describeFailure({ kind: "updateFollowFailed", detail: "Roblox's updater was still running after 10 minutes." });

      expect(copy.tone).toBe("warning");
      expect(copy.title).toContain("Roblox updated");
      expect(copy.details).toBe("Roblox's updater was still running after 10 minutes.");
      expect(copy.actions).toContain("showLog");
   });
});
