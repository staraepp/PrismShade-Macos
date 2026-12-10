import type { Clip, ExportProgress, ExportUpdate } from "./api";

// How the Clips page describes a recording.

export interface ClipNote {
   label: string;
   detail: string;
   warning: boolean;
}

// "1:24", or "1:02:05" past an hour.
export function clipDuration(milliseconds: number): string {
   const total = Math.max(0, Math.floor(milliseconds / 1000));
   const hours = Math.floor(total / 3600);
   const minutes = Math.floor((total % 3600) / 60);
   const seconds = String(total % 60).padStart(2, "0");

   return hours > 0 ? `${hours}:${String(minutes).padStart(2, "0")}:${seconds}` : `${minutes}:${seconds}`;
}

// "0:12.4", a position in a clip to a tenth of a second, or "1:02:05.0" past an hour.
export function clipTimecode(milliseconds: number): string {
   const tenths = Math.max(0, Math.floor(milliseconds / 100));

   return `${clipDuration(Math.floor(tenths / 10) * 1000)}.${tenths % 10}`;
}

// The last frame shown by `milliseconds` into a clip whose frames are at `times`.
export function frameAt(times: number[], milliseconds: number): number {
   let low = 0;
   let high = times.length - 1;

   while (low < high) {
      const middle = Math.ceil((low + high) / 2);

      if (times[middle] <= milliseconds) {
         low = middle;
      } else {
         high = middle - 1;
      }
   }

   return Math.max(0, low);
}

// "Today, 10:15 AM", "Yesterday, 6:02 PM", "Sep 28, 6:02 PM", or "Sep 28, 2025" for
// another year.
export function clipDate(started: number, now: Date = new Date()): string {
   const date = new Date(started * 1000);
   const time = date.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
   const dayStart = (value: Date) => new Date(value.getFullYear(), value.getMonth(), value.getDate()).getTime();
   const daysAgo = Math.round((dayStart(now) - dayStart(date)) / 86_400_000);

   if (daysAgo === 0) {
      return `Today, ${time}`;
   }

   if (daysAgo === 1) {
      return `Yesterday, ${time}`;
   }

   if (date.getFullYear() !== now.getFullYear()) {
      return date.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
   }

   return `${date.toLocaleDateString(undefined, { month: "short", day: "numeric" })}, ${time}`;
}

export function clipSize(bytes: number): string {
   const gigabyte = 1024 ** 3;
   const megabytes = Math.max(1, Math.round(bytes / 1024 ** 2));

   return bytes >= gigabyte ? `${(bytes / gigabyte).toFixed(1)} GB` : `${megabytes} MB`;
}

// "1080p, 60 frames a second", or "1080p, every frame" for a recording that took
// every frame the game drew.
export function clipFormat(clip: Clip): string {
   const rows = `${clip.height}p`;

   return clip.frameRateCap > 0 ? `${rows}, ${clip.frameRateCap} frames a second` : `${rows}, every frame`;
}

// The game it was recorded in, or just Roblox when that is not known.
export function clipTitle(clip: Clip): string {
   return clip.game?.name ?? "Roblox";
}

// What is unusual about a clip: how it ended and what happened to its sound.
export function clipNotes(clip: Clip): ClipNote[] {
   const notes: ClipNote[] = [];

   if (clip.state === "failed") {
      notes.push({
         label: "Ended early",
         detail:
            clip.stopReason !== "" ? `The recording stopped: ${clip.stopReason}.` : "An error stopped the recording.",
         warning: true,
      });
   }

   if (clip.state === "interrupted") {
      notes.push({
         label: "Interrupted",
         detail: "Roblox stopped before the recording ended. The clip keeps every frame that was saved.",
         warning: true,
      });
   }

   if (clip.sound === "none") {
      notes.push({ label: "Sound off", detail: "Game sound was off for this recording.", warning: false });
   }

   if (clip.sound === "partial") {
      const reason = clip.soundProblem !== "" ? ` (${clip.soundProblem})` : "";

      notes.push({
         label: "Sound cut short",
         detail: `Game sound stopped partway through${reason}. Exports keep the sound recorded before that.`,
         warning: true,
      });
   }

   if (clip.sound === "missing") {
      notes.push({
         label: "Sound missing",
         detail:
            "Game sound was on, but none was recorded. PrismShade has to be open while Roblox records, and macOS " +
            "has to allow it to record other apps' sound.",
         warning: true,
      });
   }

   return notes;
}

const EXPORT_STEP: Record<ExportProgress["phase"], number> = {
   preparing: 0,
   writing: 1,
   done: 2,
   failed: 2,
   cancelled: 2,
};

// The update to show: a newer export's, or a later step of the same export. The
// answer to an export's start can arrive after the steps it has already sent.
export function laterExportUpdate(current: ExportUpdate | null, next: ExportUpdate): ExportUpdate | null {
   if (current === null || next.id !== current.id) {
      return current === null || next.id > current.id ? next : current;
   }

   return EXPORT_STEP[next.progress.phase] >= EXPORT_STEP[current.progress.phase] ? next : current;
}
