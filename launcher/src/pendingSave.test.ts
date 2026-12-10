import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { PendingSave } from "./pendingSave";

describe("PendingSave", () => {
   beforeEach(() => vi.useFakeTimers());
   afterEach(() => vi.useRealTimers());

   it("saves once changes pause", async () => {
      const saves = new PendingSave();
      const saved: string[] = [];

      saves.schedule(async () => void saved.push("first"), 500);
      await vi.advanceTimersByTimeAsync(300);
      saves.schedule(async () => void saved.push("second"), 500);
      await vi.advanceTimersByTimeAsync(300);

      expect(saved).toEqual([]);
      await vi.advanceTimersByTimeAsync(200);
      expect(saved).toEqual(["second"]);
      expect(saves.waiting).toBe(false);
   });

   it("saves a waiting change at once when flushed, and only once", async () => {
      const saves = new PendingSave();
      const order: string[] = [];

      saves.schedule(async () => void order.push("save"), 500);
      await saves.flush().then(() => order.push("close"));
      await vi.advanceTimersByTimeAsync(1000);

      expect(order).toEqual(["save", "close"]);
   });

   it("drops a cancelled change", async () => {
      const saves = new PendingSave();
      const saved: string[] = [];

      saves.schedule(async () => void saved.push("change"), 500);
      saves.cancel();
      await saves.flush();
      await vi.advanceTimersByTimeAsync(1000);

      expect(saved).toEqual([]);
   });
});
