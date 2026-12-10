import type { SessionJournal } from "./api";

// The text after `name=` in a heartbeat line, such as the utc time or the memory pressure.
export function heartbeatField(heartbeat: string | null, name: string): string | null {
   const found = heartbeat?.match(new RegExp(`(?:^|\\s)${name}=(\\S+)`));

   return found ? found[1] : null;
}

// What a session's journal says about how it ended, in one line. A journal with no end line is
// a crash, a force quit or a restart; the last heartbeat says how far it got.
export function sessionSummary(session: SessionJournal): string {
   const started = session.started ?? "start unknown";

   if (session.endedCleanly) {
      return `${started}, ended normally`;
   }

   const last = heartbeatField(session.lastHeartbeat, "utc");
   const lastNote = last === null ? "no heartbeat recorded" : `last heartbeat ${last}`;

   return `${started}, did not end normally; ${lastNote}`;
}

// The memory facts of the last heartbeat, or null when the session never wrote one.
export function sessionMemoryNote(session: SessionJournal): string | null {
   const footprint = heartbeatField(session.lastHeartbeat, "footprint");
   const swap = heartbeatField(session.lastHeartbeat, "swap");
   const pressure = heartbeatField(session.lastHeartbeat, "pressure");
   const gpu = heartbeatField(session.lastHeartbeat, "gpu_allocated");
   const parts = [
      footprint && `Roblox used ${footprint}`,
      swap && `swap ${swap}`,
      pressure && `memory pressure ${pressure}`,
      gpu && `GPU holding ${gpu}`,
   ].filter((part): part is string => Boolean(part));

   return parts.length > 0 ? parts.join(", ") : null;
}

export function sessionsReport(sessions: SessionJournal[]): string[] {
   if (sessions.length === 0) {
      return ["Session journals", "  None recorded", ""];
   }

   const lines = ["Session journals, newest first"];

   for (const session of sessions) {
      lines.push(`  ${session.file}`, `    ${sessionSummary(session)}`);

      const memory = sessionMemoryNote(session);

      if (memory !== null) {
         lines.push(`    At the last heartbeat: ${memory}`);
      }

      if (session.lastHeartbeat !== null) {
         lines.push(`    ${session.lastHeartbeat}`);
      }

      lines.push("    Last lines:", ...session.tail.split("\n").map((line) => `      ${line}`), "");
   }

   return lines;
}
