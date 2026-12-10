import { describe, expect, it } from "vitest";

import type { Clip, ExportProgress, ExportUpdate } from "./api";
import { clipNotes, laterExportUpdate } from "./clips";

const CLIP: Clip = {
   id: "Recording 2026-09-30 at 12.00.00.prismclip",
   started: 1_790_000_000,
   durationMs: 10_000,
   frames: 600,
   width: 1920,
   height: 1080,
   frameRateCap: 60,
   sizeBytes: 50_000_000,
   state: "complete",
   stopReason: "stopped from the overlay",
   sound: "recorded",
   soundProblem: "",
   game: null,
};

describe("clipNotes", () => {
   it("says sound that stopped early was kept up to then, and why it stopped", () => {
      const notes = clipNotes({ ...CLIP, sound: "partial", soundProblem: "the tap stopped" });

      expect(notes).toHaveLength(1);
      expect(notes[0].label).toBe("Sound cut short");
      expect(notes[0].detail).toContain("the tap stopped");
      expect(notes[0].detail).not.toContain("none was recorded");
      expect(notes[0].warning).toBe(true);
   });

   it("still says when no sound was recorded at all", () => {
      const notes = clipNotes({ ...CLIP, sound: "missing" });

      expect(notes.map((note) => note.label)).toEqual(["Sound missing"]);
   });
});

function exportUpdate(id: number, progress: ExportProgress): ExportUpdate {
   return { id, clip: CLIP.id, video: "/Exports/Clip.mp4", progress };
}

describe("laterExportUpdate", () => {
   it("keeps an export's end when its start's answer arrives after it", () => {
      const done = exportUpdate(3, { phase: "done", seconds: 2, notes: [] });

      expect(laterExportUpdate(done, exportUpdate(3, { phase: "preparing" }))).toBe(done);
   });

   it("keeps an export's progress when its start's answer arrives after it", () => {
      const writing = exportUpdate(3, { phase: "writing", written: 40, frames: 600 });

      expect(laterExportUpdate(writing, exportUpdate(3, { phase: "preparing" }))).toBe(writing);
   });

   it("follows an export's steps in order and moves on to a newer export", () => {
      const preparing = exportUpdate(3, { phase: "preparing" });
      const writing = exportUpdate(3, { phase: "writing", written: 40, frames: 600 });
      const further = exportUpdate(3, { phase: "writing", written: 80, frames: 600 });
      const failed = exportUpdate(3, { phase: "failed", reason: "the disk is full" });
      const newer = exportUpdate(4, { phase: "preparing" });

      expect(laterExportUpdate(null, preparing)).toBe(preparing);
      expect(laterExportUpdate(preparing, writing)).toBe(writing);
      expect(laterExportUpdate(writing, further)).toBe(further);
      expect(laterExportUpdate(further, failed)).toBe(failed);
      expect(laterExportUpdate(failed, newer)).toBe(newer);
      expect(laterExportUpdate(newer, failed)).toBe(newer);
   });
});
