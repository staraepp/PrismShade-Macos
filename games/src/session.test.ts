import { describe, expect, it } from "vitest";

import type { SessionSummary } from "./api";
import { describeSession } from "./session";

const BASE: SessionSummary = {
   file: "a.log",
   started: "2026-10-10T15:57:09Z",
   endedCleanly: true,
   runtime: null,
   profile: null,
   gpu: "Apple M2 Pro",
   drewAFrame: true,
   presents: 1200,
   gradedFrames: 1100,
   depthAttachment: "fmt=252 1920x1018",
   depthResolve: null,
   depthClears: "reversed(zero=90,one=0,other=0)",
   gpuWatchdog: null,
   bypassReasons: [{ reason: "enabled effects are still compiling or failed", count: 2 }],
};

describe("describeSession", () => {
   it("says so when a game has never run with PrismShade", () => {
      expect(describeSession(null).headline).toContain("No PrismShade session");
   });

   it("lists the observed facts of a healthy session without problems", () => {
      const report = describeSession(BASE);

      expect(report.headline).toContain("ended normally");
      expect(report.lines.some((line) => line.problem)).toBe(false);
      expect(report.lines.find((line) => line.label === "Frames")?.text).toBe("1,200 presented, 1,100 graded");
      expect(report.lines.find((line) => line.label === "Bypassed")?.text).toContain("(2)");
   });

   it("does not call a missing end record a crash", () => {
      const report = describeSession({ ...BASE, endedCleanly: false });

      expect(report.headline).toContain("still running, crashed, or was force-quit");
   });

   it("reports missing depth as unavailable, in the diagnostics wording", () => {
      const report = describeSession({ ...BASE, depthAttachment: null });
      const depth = report.lines.find((line) => line.label === "Depth");

      expect(depth?.problem).toBe(true);
      expect(depth?.text).toContain("Scene depth unavailable");
   });

   it("says when the runtime ended the game because the GPU stopped answering", () => {
      const report = describeSession({ ...BASE, gpuWatchdog: "the GPU has not answered for 8 seconds, so the game is ending before it hangs macOS" });
      const line = report.lines.find((entry) => entry.label === "GPU watchdog");

      expect(line?.problem).toBe(true);
      expect(line?.text).toContain("ended the game");
   });

   it("flags frames that were presented but never graded", () => {
      const report = describeSession({ ...BASE, gradedFrames: 0 });

      expect(report.lines.find((line) => line.label === "Scene")?.problem).toBe(true);
   });

   it("flags a runtime that never found a frame to draw on", () => {
      const report = describeSession({ ...BASE, drewAFrame: false, presents: null, gradedFrames: null });

      expect(report.lines.find((line) => line.label === "Frames")?.problem).toBe(true);
   });
});
