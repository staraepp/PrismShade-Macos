import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { LookEffect } from "./api";
import { LookListing } from "./lookListing";

function effect(label: string, status: LookEffect["status"] = "ready"): LookEffect {
   return {
      technique: 1,
      label,
      tooltip: "",
      file: `${label}.fx`,
      effect: 1,
      enabled: true,
      status,
      problem: null,
      settings: null,
   };
}

// A list the test answers when it says, in the order the test chooses.
function held() {
   const answers: Array<(effects: LookEffect[]) => void> = [];
   const rejections: Array<(reason: unknown) => void> = [];
   const fetchList = () =>
      new Promise<LookEffect[]>((resolve, reject) => {
         answers.push(resolve);
         rejections.push(reject);
      });

   return { answers, rejections, fetchList };
}

describe("LookListing", () => {
   beforeEach(() => vi.useFakeTimers());
   afterEach(() => vi.useRealTimers());

   it("shows what the look lists", async () => {
      const shown: string[][] = [];
      const source = held();
      const listing = new LookListing(source.fetchList, (list) => shown.push(list.map((row) => row.label)), () => {}, 400);

      listing.restart();
      source.answers[0]([effect("Bloom")]);
      await vi.advanceTimersByTimeAsync(0);

      expect(shown).toEqual([["Bloom"]]);
   });

   it("drops a list of the old look that arrives after the new look's", async () => {
      const shown: string[][] = [];
      const source = held();
      const listing = new LookListing(source.fetchList, (list) => shown.push(list.map((row) => row.label)), () => {}, 400);

      listing.restart();
      listing.restart();
      source.answers[1]([effect("NewLook")]);
      await vi.advanceTimersByTimeAsync(0);
      source.answers[0]([effect("OldLook")]);
      await vi.advanceTimersByTimeAsync(0);

      expect(shown).toEqual([["NewLook"]]);
   });

   it("drops a failure of the old look's list once the new look is listed", async () => {
      const failures: unknown[] = [];
      const source = held();
      const listing = new LookListing(source.fetchList, () => {}, (reason) => failures.push(reason), 400);

      listing.restart();
      listing.restart();
      source.rejections[0]("old look failed");
      await vi.advanceTimersByTimeAsync(0);

      expect(failures).toEqual([]);
   });

   it("asks again until an added effect is listed", async () => {
      const shown: number[][] = [];
      const source = held();
      const listing = new LookListing(source.fetchList, (list) => shown.push(list.map((row) => row.effect)), () => {}, 400);

      listing.restart();
      source.answers[0]([]);
      await vi.advanceTimersByTimeAsync(0);
      listing.expect(7);
      source.answers[1]([]);
      await vi.advanceTimersByTimeAsync(400);
      source.answers[2]([{ ...effect("MXAO"), effect: 7 }]);
      await vi.advanceTimersByTimeAsync(400);

      expect(shown).toEqual([[], [], [7]]);
      expect(source.answers).toHaveLength(3);
   });

   it("stops waiting for an added effect once the look changes", async () => {
      const source = held();
      const listing = new LookListing(source.fetchList, () => {}, () => {}, 400);

      listing.restart();
      source.answers[0]([]);
      await vi.advanceTimersByTimeAsync(0);
      listing.expect(7);
      listing.restart();
      source.answers[1]([]);
      source.answers[2]([]);
      await vi.advanceTimersByTimeAsync(400);

      expect(source.answers).toHaveLength(3);
   });

   it("does not ask again for an old look's loading effect", async () => {
      const source = held();
      const listing = new LookListing(source.fetchList, () => {}, () => {}, 400);

      listing.restart();
      listing.restart();
      source.answers[0]([effect("OldLook", "loading")]);
      await vi.advanceTimersByTimeAsync(2000);

      expect(source.answers).toHaveLength(2);
   });

   it("asks again while an effect loads, and stops once it has", async () => {
      const source = held();
      const listing = new LookListing(source.fetchList, () => {}, () => {}, 400);

      listing.restart();
      source.answers[0]([effect("Bloom", "loading")]);
      await vi.advanceTimersByTimeAsync(400);
      expect(source.answers).toHaveLength(2);

      source.answers[1]([effect("Bloom")]);
      await vi.advanceTimersByTimeAsync(2000);
      expect(source.answers).toHaveLength(2);
   });

   it("shows nothing once the panel has closed", async () => {
      const shown: string[][] = [];
      const source = held();
      const listing = new LookListing(source.fetchList, (list) => shown.push(list.map((row) => row.label)), () => {}, 400);

      listing.restart();
      listing.close();
      source.answers[0]([effect("Bloom")]);
      await vi.advanceTimersByTimeAsync(0);

      expect(shown).toEqual([]);
   });
});
