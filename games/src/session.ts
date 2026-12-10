import type { SessionSummary } from "./api";

export interface SessionLine {
   label: string;
   text: string;
   // Marks a line that explains something that is not working.
   problem: boolean;
}

export interface SessionReport {
   headline: string;
   lines: SessionLine[];
}

function count(value: number): string {
   return value.toLocaleString("en-US");
}

// Turns a journal summary into plain statements of what was observed. Nothing here guesses a cause.
export function describeSession(session: SessionSummary | null): SessionReport {
   if (session === null) {
      return { headline: "No PrismShade session has been recorded for this game yet.", lines: [] };
   }

   const lines: SessionLine[] = [];
   const ended = session.endedCleanly
      ? "The last session ended normally."
      : "The last session has no end record: the game is still running, crashed, or was force-quit.";

   if (session.gpuWatchdog !== null) {
      lines.push({ label: "GPU watchdog", text: `PrismShade ended the game: ${session.gpuWatchdog}`, problem: true });
   }

   if (session.gpu !== null) {
      lines.push({ label: "GPU", text: session.gpu, problem: false });
   }

   if (session.profile !== null) {
      lines.push({ label: "Profile", text: session.profile, problem: false });
   }

   if (!session.drewAFrame) {
      lines.push({
         label: "Frames",
         text: "The runtime loaded, but no frame was presented where it could draw.",
         problem: true,
      });
   } else {
      const presents = session.presents !== null ? `${count(session.presents)} presented` : "presented";
      const graded = session.gradedFrames !== null ? `, ${count(session.gradedFrames)} graded` : "";

      lines.push({ label: "Frames", text: `${presents}${graded}`, problem: false });

      if (session.gradedFrames === 0 && (session.presents ?? 0) > 0) {
         lines.push({
            label: "Scene",
            text: "No frame was graded: no scene pass survived classification.",
            problem: true,
         });
      }
   }

   if (session.depthAttachment !== null) {
      lines.push({ label: "Depth", text: session.depthAttachment, problem: false });
   } else if (session.drewAFrame) {
      lines.push({
         label: "Depth",
         text: "Scene depth unavailable: no depth attachment was observed on a scene pass.",
         problem: true,
      });
   }

   if (session.depthClears !== null) {
      lines.push({ label: "Depth clears", text: session.depthClears, problem: false });
   }

   for (const bypass of session.bypassReasons) {
      lines.push({ label: "Bypassed", text: `${bypass.reason} (${count(bypass.count)})`, problem: false });
   }

   return { headline: ended, lines };
}
