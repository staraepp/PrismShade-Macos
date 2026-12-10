import { describe, expect, it } from "vitest";

import type { Overview, Persistence, Session } from "./api";
import { asFailure, needsSetUpAgain } from "./persistentMode";

function overview(persistence: Partial<Persistence>, changes: Partial<Overview> = {}): Overview {
   return {
      roblox: { app: "/Applications/Roblox.app", version: "0.743.0.7431134", writable: true, architectures: ["arm64"] },
      robloxRunning: false,
      persistence: { supported: true, wanted: true, active: false, detail: "", ...persistence },
      ...changes,
   } as Overview;
}

const IDLE: Session = { phase: "idle" };

describe("needsSetUpAgain", () => {
   it("is true when it is wanted and an update took it out", () => {
      expect(needsSetUpAgain(overview({}), IDLE)).toBe(true);
   });

   it("is false while it holds, while it is not wanted, and for a loader without it", () => {
      expect(needsSetUpAgain(overview({ active: true }), IDLE)).toBe(false);
      expect(needsSetUpAgain(overview({ wanted: false }), IDLE)).toBe(false);
      expect(needsSetUpAgain(overview({ supported: false }), IDLE)).toBe(false);
   });

   it("waits for Roblox to close and for a Play to end", () => {
      expect(needsSetUpAgain(overview({}, { robloxRunning: true }), IDLE)).toBe(false);
      expect(needsSetUpAgain(overview({}), { phase: "launching" })).toBe(false);
      expect(needsSetUpAgain(overview({}), { phase: "updatingRoblox" })).toBe(false);
   });

   it("needs an installed Roblox and an overview", () => {
      expect(needsSetUpAgain(overview({}, { roblox: null }), IDLE)).toBe(false);
      expect(needsSetUpAgain(null, IDLE)).toBe(false);
   });
});

describe("asFailure", () => {
   it("keeps the failure a command rejected with", () => {
      expect(asFailure({ kind: "robloxRunning" })).toEqual({ kind: "robloxRunning" });
   });

   it("wraps any other rejection so its text still shows", () => {
      expect(asFailure("the loader could not be started")).toEqual({
         kind: "persistenceFailed",
         output: "the loader could not be started",
      });
      expect(asFailure(null)).toEqual({ kind: "persistenceFailed", output: "null" });
   });
});
