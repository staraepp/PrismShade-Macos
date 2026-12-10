import type { Failure, Overview, Session } from "./api";
import { describeFailure } from "./failures";

export type StatusTone = "idle" | "busy" | "running" | "warn" | "failed";

export interface StatusSummary {
   tone: StatusTone;
   title: string;
   subtitle: string;
   // The short form shown in the title bar.
   brief: string;
}

// A Play attempt is under way and Play cannot start another.
export function isBusy(session: Session): boolean {
   const isAttaching = session.phase === "running" && !session.hooked;

   return (
      session.phase === "checking" ||
      session.phase === "preparing" ||
      session.phase === "launching" ||
      session.phase === "waitingForRuntime" ||
      session.phase === "updatingRoblox" ||
      isAttaching
   );
}

export function runtimeLabel(overview: Overview): string {
   const manifest = overview.runtime.manifest;

   return manifest ? `${manifest.version} (${manifest.revision})` : "bundled";
}

// A failure from the last Play, or a problem the checks already show before
// Play: Roblox or the runtime missing.
export function visibleFailure(overview: Overview | null, session: Session): Failure | null {
   if (session.phase === "failed") {
      return session.failure;
   }

   if (session.phase !== "idle" || overview === null) {
      return null;
   }

   if (overview.roblox === null) {
      return { kind: "robloxMissing", searched: overview.searched };
   }

   if (!overview.runtime.available) {
      return { kind: "runtimeMissing", path: overview.runtime.path };
   }

   if (!overview.runtimeFitsRoblox) {
      return {
         kind: "architectureMismatch",
         app: overview.roblox.app,
         roblox: overview.roblox.architectures,
         runtime: overview.runtime.architectures,
      };
   }

   return null;
}

// The in-game overlay's default key; the devs can rebind it in the overlay.
export const OVERLAY_KEY = "F8";

function busySummary(session: Session): StatusSummary | null {
   switch (session.phase) {
      case "checking":
         return { tone: "busy", title: "Checking things over", subtitle: "Looking for Roblox on this Mac.", brief: "Checking" };
      case "preparing":
         return {
            tone: "busy",
            title: "Setting up Roblox",
            subtitle: "This happens once, and again after Roblox updates. It takes a few seconds.",
            brief: "Setting up Roblox",
         };
      case "launching":
         return { tone: "busy", title: "Opening Roblox", subtitle: "Roblox is starting with PrismShade.", brief: "Opening Roblox" };
      case "waitingForRuntime":
         return {
            tone: "busy",
            title: "Loading PrismShade",
            subtitle: "Roblox is open. PrismShade is loading inside it.",
            brief: "Loading PrismShade",
         };
      case "updatingRoblox":
         return {
            tone: "busy",
            title: "Roblox is updating",
            subtitle: "Roblox updated itself as it opened. PrismShade opens it again with your effects when the update is done.",
            brief: "Roblox is updating",
         };
      case "running":
         return session.hooked
            ? null
            : { tone: "busy", title: "Almost there", subtitle: "PrismShade is connecting to Roblox's renderer.", brief: "Almost there" };
      default:
         return null;
   }
}

export function summarize(overview: Overview | null, overviewError: string | null, session: Session): StatusSummary {
   const busy = busySummary(session);

   if (busy !== null) {
      return busy;
   }

   if (session.phase === "running") {
      return {
         tone: "running",
         title: "You're playing with PrismShade",
         subtitle: `Press ${OVERLAY_KEY} in Roblox to open the overlay and change effects.`,
         brief: "Playing",
      };
   }

   const failure = visibleFailure(overview, session);

   if (failure !== null) {
      const copy = describeFailure(failure);
      const brief = session.phase === "failed" ? "Play didn't finish" : "Needs attention";

      return { tone: copy.tone === "warning" ? "warn" : "failed", title: copy.title, subtitle: copy.summary, brief };
   }

   if (overviewError !== null) {
      return { tone: "failed", title: "Something went wrong checking this Mac", subtitle: overviewError, brief: "Check failed" };
   }

   if (overview === null || overview.roblox === null) {
      return { tone: "idle", title: "One moment", subtitle: "Looking for Roblox on this Mac.", brief: "Checking" };
   }

   if (overview.robloxRunning) {
      return {
         tone: "warn",
         title: "Roblox is already open",
         subtitle: "PrismShade can only join a Roblox it opens itself. Quit Roblox, then press Play.",
         brief: "Roblox is open",
      };
   }

   const robloxName = overview.roblox.version ? `Roblox ${shortVersion(overview.roblox.version)}` : "Roblox";
   const isPrepared = overview.preparation?.prepared === true;
   const cannotPrepare = !isPrepared && !overview.roblox.writable;

   if (cannotPrepare) {
      return {
         tone: "warn",
         title: "Roblox can't be set up from this account",
         subtitle: "Your Mac account can't change Roblox. Reinstall Roblox from roblox.com while signed in to this account.",
         brief: "Needs attention",
      };
   }

   const staysLoaded = overview.persistence.active;
   const subtitle = isPrepared
      ? staysLoaded
         ? `${robloxName} is set up, and PrismShade loads every time Roblox opens.`
         : `${robloxName} is set up. Your effects load when the game starts.`
      : `${robloxName} gets set up the first time you press Play.`;

   return { tone: "idle", title: "Ready to play", subtitle, brief: "Ready" };
}

// Roblox reports four-part versions such as 0.740.0.7400927.
export function shortVersion(version: string): string {
   return version.split(".").slice(0, 2).join(".");
}
