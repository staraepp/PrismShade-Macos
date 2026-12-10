import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { PreviewOwner } from "./previewOwner";

describe("PreviewOwner", () => {
   beforeEach(() => vi.useFakeTimers());
   afterEach(() => vi.useRealTimers());

   it("saves a waiting look before the preview closes", async () => {
      const order: string[] = [];
      const owner = new PreviewOwner(async (session) => void order.push(`close ${session}`));

      await owner.open(Promise.resolve({ session: 7 }));
      owner.lookSave.schedule(async () => void order.push("save look"), 500);
      await owner.release();
      await vi.advanceTimersByTimeAsync(1000);

      expect(order).toEqual(["save look", "close 7"]);
   });

   it("closes a preview once", async () => {
      const closed: number[] = [];
      const owner = new PreviewOwner(async (session) => void closed.push(session));

      await owner.open(Promise.resolve({ session: 7 }));
      await owner.release();
      await owner.release();

      expect(closed).toEqual([7]);
   });

   it("closes a preview that finishes opening after the page has gone", async () => {
      const closed: number[] = [];
      const owner = new PreviewOwner(async (session) => void closed.push(session));
      let finishOpening = (_timeline: { session: number }) => {};
      const opening = owner.open(new Promise<{ session: number }>((resolve) => (finishOpening = resolve)));

      await owner.release();
      finishOpening({ session: 3 });

      expect(await opening).toBeNull();
      expect(closed).toEqual([3]);
   });

   it("keeps only the newest of two openings", async () => {
      const closed: number[] = [];
      const owner = new PreviewOwner(async (session) => void closed.push(session));
      let finishFirst = (_timeline: { session: number }) => {};
      const first = owner.open(new Promise<{ session: number }>((resolve) => (finishFirst = resolve)));
      const second = owner.open(Promise.resolve({ session: 2 }));

      expect(await second).toEqual({ session: 2 });
      finishFirst({ session: 1 });
      expect(await first).toBeNull();
      expect(closed).toEqual([1]);

      await owner.release();
      expect(closed).toEqual([1, 2]);
   });
});
