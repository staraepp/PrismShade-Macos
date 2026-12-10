import type { Failure, Overview, Session } from "./api";

// Persistent mode keeps PrismShade in a Roblox opened any other way (ADR 0058). The page reads
// whether it is wanted and whether it holds; a Roblox update ends it and the devs set it up again.

// A rejected command carries a Failure; anything else becomes one that shows its text.
export function asFailure(reason: unknown): Failure {
   if (typeof reason === "object" && reason !== null && "kind" in reason && typeof reason.kind === "string") {
      return reason as Failure;
   }

   return { kind: "persistenceFailed", output: String(reason) };
}

// Persistent mode is wanted and the update took it out, with nothing in the way of setting it up
// again now: Roblox is closed and no Play is under way.
export function needsSetUpAgain(overview: Overview | null, session: Session): boolean {
   if (overview === null || overview.roblox === null || session.phase !== "idle" || overview.robloxRunning) {
      return false;
   }

   const { supported, wanted, active } = overview.persistence;

   return supported && wanted && !active;
}
