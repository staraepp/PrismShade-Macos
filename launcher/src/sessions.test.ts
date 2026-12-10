import { describe, expect, it } from "vitest";

import type { SessionJournal } from "./api";
import { heartbeatField, sessionMemoryNote, sessionsReport, sessionSummary } from "./sessions";

const HEARTBEAT =
   "HEARTBEAT utc=2026-10-01T20:00:20Z footprint=900MiB peak=950MiB available=210MiB compressed=1800MiB swap=3100MiB pressure=critical thermal=nominal presents=4410 gpu_allocated=2210MiB gpu_budget=4096MiB";

function session(overrides: Partial<SessionJournal> = {}): SessionJournal {
   return {
      file: "20261001T200010Z-RobloxPlayer-2210.log",
      started: "2026-10-01T20:00:10Z",
      endedCleanly: false,
      lastHeartbeat: HEARTBEAT,
      banner: null,
      gpu: null,
      tail: "+ 10.020 heartbeat  HEARTBEAT utc=x\n+ 10.100 fx         COMPILE y",
      ...overrides,
   };
}

describe("heartbeatField", () => {
   it("reads a named value and not one that only ends the same way", () => {
      expect(heartbeatField(HEARTBEAT, "swap")).toBe("3100MiB");
      expect(heartbeatField(HEARTBEAT, "gpu_allocated")).toBe("2210MiB");
      expect(heartbeatField(HEARTBEAT, "allocated")).toBeNull();
      expect(heartbeatField(null, "swap")).toBeNull();
   });
});

describe("sessionSummary", () => {
   it("says a session with an end line ended normally", () => {
      expect(sessionSummary(session({ endedCleanly: true }))).toBe("2026-10-01T20:00:10Z, ended normally");
   });

   it("says a session without one did not, and when it last reported", () => {
      expect(sessionSummary(session())).toBe(
         "2026-10-01T20:00:10Z, did not end normally; last heartbeat 2026-10-01T20:00:20Z",
      );
   });

   it("copes with a session that wrote nothing but its start", () => {
      expect(sessionSummary(session({ started: null, lastHeartbeat: null }))).toBe(
         "start unknown, did not end normally; no heartbeat recorded",
      );
   });
});

describe("sessionMemoryNote", () => {
   it("names the memory facts of the last heartbeat", () => {
      expect(sessionMemoryNote(session())).toBe(
         "Roblox used 900MiB, swap 3100MiB, memory pressure critical, GPU holding 2210MiB",
      );
      expect(sessionMemoryNote(session({ lastHeartbeat: null }))).toBeNull();
   });
});

describe("sessionsReport", () => {
   it("lists each session with its last lines indented", () => {
      const lines = sessionsReport([session()]);

      expect(lines[0]).toBe("Session journals, newest first");
      expect(lines).toContain("    2026-10-01T20:00:10Z, did not end normally; last heartbeat 2026-10-01T20:00:20Z");
      expect(lines).toContain("      + 10.100 fx         COMPILE y");
   });

   it("says so when there are none", () => {
      expect(sessionsReport([])).toEqual(["Session journals", "  None recorded", ""]);
   });
});
