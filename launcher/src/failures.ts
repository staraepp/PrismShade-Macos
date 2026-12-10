import type { Failure } from "./api";

// Play, Quit Roblox and Check again are always on the page, so failures offer
// only the actions that fix them.
export type FailureAction = "downloadRoblox" | "openAppManagement" | "showLog" | "startFresh";

export interface FailureCopy {
   tone: "danger" | "warning";
   title: string;
   summary: string;
   steps: string[];
   actions: FailureAction[];
   details?: string;
}

const SEND_LOG = "If it happens again, send the logs to the devs: Help, Diagnostics, Save logs for the devs.";

// Every failure says what was observed and gives the exact steps that fix it.
export function describeFailure(failure: Failure): FailureCopy {
   switch (failure.kind) {
      case "robloxMissing":
         return {
            tone: "warning",
            title: "Roblox isn't installed",
            summary: "PrismShade starts the Roblox app on this Mac, and Roblox wasn't found.",
            steps: [
               "Download Roblox from roblox.com.",
               "Open the installer and let it finish. Roblox opens when it's done.",
               "Quit Roblox, then press Check again.",
            ],
            actions: ["downloadRoblox"],
            details: `Looked for:\n${failure.searched.join("\n")}`,
         };

      case "robloxRunning":
         return {
            tone: "warning",
            title: "Roblox is already open",
            summary: "PrismShade loads when it starts Roblox itself, so it can't join a Roblox that's already open.",
            steps: ["Press Quit Roblox, or quit it yourself.", "Press Play again."],
            actions: [],
         };

      case "runtimeMissing":
         return {
            tone: "danger",
            title: "This copy of PrismShade is incomplete",
            summary: "The PrismShade runtime isn't inside the app.",
            steps: [
               "Download the latest PrismShade disk image again.",
               "Replace PrismShade in Applications with the new copy.",
            ],
            actions: [],
            details: `Missing: ${failure.path}`,
         };

      case "runtimeStageFailed":
         return {
            tone: "danger",
            title: "PrismShade couldn't copy its runtime",
            summary: "Before each launch the runtime is copied to Application Support/PrismShade, and that copy failed.",
            steps: ["Check that your disk has free space.", "Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.detail,
         };

      case "loaderUnavailable":
         return {
            tone: "danger",
            title: "PrismShade couldn't run its loader",
            summary: "The script that prepares and starts Roblox didn't run.",
            steps: ["Replace PrismShade with a fresh copy from the disk image.", "Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.detail,
         };

      case "appManagementDenied":
         return {
            tone: "warning",
            title: "macOS blocked PrismShade from preparing Roblox",
            summary:
               "Before the first launch, and after every Roblox update, PrismShade re-signs Roblox so it can load. " +
               "macOS asks before one app changes another.",
            steps: [
               "Open System Settings, then Privacy & Security, then App Management.",
               "Turn on PrismShade.",
               "Press Play again.",
            ],
            actions: ["openAppManagement"],
            details: failure.output,
         };

      case "robloxNotWritable":
         return {
            tone: "warning",
            title: "Your account can't change Roblox",
            summary: `PrismShade has to re-sign ${failure.app}, and your macOS account can't write to it.`,
            steps: [
               "Quit Roblox.",
               "Drag Roblox from Applications to the Trash.",
               "Download Roblox again and install it while logged in to this account.",
               "Press Play again.",
            ],
            actions: ["downloadRoblox"],
            details: failure.output,
         };

      case "prepareFailed":
         return {
            tone: "danger",
            title: "Roblox couldn't be prepared",
            summary: "Re-signing Roblox failed partway.",
            steps: [
               "If macOS said PrismShade was prevented from modifying apps, turn PrismShade on under " +
                  "Privacy & Security, App Management, then press Play again.",
               "Otherwise reinstall Roblox from roblox.com, then press Play again.",
               SEND_LOG,
            ],
            actions: ["openAppManagement", "downloadRoblox", "showLog"],
            details: failure.output,
         };

      case "prepareIncomplete":
         return {
            tone: "danger",
            title: "Roblox still isn't prepared",
            summary: "Re-signing finished, but Roblox still carries its original signature.",
            steps: ["Press Play again.", "If it fails again, reinstall Roblox from roblox.com.", SEND_LOG],
            actions: ["downloadRoblox", "showLog"],
            details: failure.detail,
         };

      case "launchFailed":
         return {
            tone: "danger",
            title: "Roblox couldn't be started",
            summary: "The loader didn't start Roblox.",
            steps: ["Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.detail,
         };

      case "closedDuringStartup":
         if (failure.updated) {
            return {
               tone: "warning",
               title: "Roblox updated itself",
               summary:
                  "Roblox closed while starting and its signature changed, which usually means it installed an " +
                  "update. PrismShade prepares the new version when you press Play.",
               steps: ["Press Play again."],
               actions: [],
               details: failure.logTail || undefined,
            };
         }

         return {
            tone: "danger",
            title: failure.runtimeLoaded
               ? "Roblox closed right after PrismShade loaded"
               : "Roblox closed before PrismShade loaded",
            summary: `Roblox exited during start-up (${failure.exit}).`,
            steps: ["Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.logTail || undefined,
         };

      case "updateFollowFailed":
         return {
            tone: "warning",
            title: "Roblox updated, but PrismShade couldn't open it again",
            summary:
               "Roblox handed the launch to its updater. PrismShade waited for the update but could not finish " +
               "opening Roblox with your effects.",
            steps: ["Quit Roblox if it opened.", "Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.detail,
         };

      case "persistenceFailed":
         return {
            tone: "warning",
            title: "PrismShade couldn't change how Roblox loads it",
            summary: "Roblox was left as it was, and it still opens the way it did before.",
            steps: ["Quit Roblox if it is open.", "Try again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.output,
         };

      case "runtimeNotLoaded":
         return {
            tone: "danger",
            title: "Roblox is running without PrismShade",
            summary:
               "Roblox started, but the PrismShade runtime didn't report loading within 30 seconds. " +
               "Roblox is running unmodified.",
            steps: ["Quit Roblox.", "Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.logTail || undefined,
         };

      case "architectureMismatch": {
         const isIntelRoblox = failure.roblox.includes("x86_64") && !failure.roblox.some((name) => name.startsWith("arm64"));

         return {
            tone: "warning",
            title: isIntelRoblox ? "This copy of PrismShade has no Intel version" : "This Roblox can't load PrismShade",
            summary: isIntelRoblox
               ? "Roblox here is the Intel version, and this copy of PrismShade was built for Apple silicon only, " +
                 "so macOS can't load PrismShade into it."
               : `Roblox is built for ${failure.roblox.join(" and ")} and PrismShade for ` +
                 `${failure.runtime.join(" and ")}, so macOS can't load one into the other.`,
            steps: isIntelRoblox
               ? [
                    "Quit Roblox.",
                    "Download the latest PrismShade, which runs on both Intel and Apple silicon Macs.",
                    "Press Check again.",
                 ]
               : [
                    "Quit Roblox.",
                    "Drag Roblox from Applications to the Trash.",
                    "Download Roblox from roblox.com and install it. On an Apple silicon Mac, a fresh install is the Apple silicon version.",
                    "Press Check again.",
                 ],
            actions: isIntelRoblox ? [] : ["downloadRoblox"],
            details:
               `Roblox: ${failure.app}\n` +
               `RobloxPlayer is built for: ${failure.roblox.join(", ")}\n` +
               `PrismShade runtime is built for: ${failure.runtime.join(", ")}`,
         };
      }

      case "robloxModsFailed":
         return {
            tone: "warning",
            title: "Your Roblox changes couldn't be applied",
            summary: "Roblox didn't open, and it was left exactly as it was.",
            steps: [
               "Press Play again. If macOS asks for your password, that lets PrismShade edit Roblox's settings file.",
               "Still stuck? Put the cursor, font, game settings or mods you changed back, then press Play.",
               SEND_LOG,
            ],
            actions: ["showLog"],
            details: failure.detail,
         };

      case "robloxRestoreFailed":
         return {
            tone: "danger",
            title: "The last Play's Roblox changes couldn't be put back",
            summary:
               "Roblox didn't open. PrismShade kept its backups of Roblox's original files, " +
               "so nothing was lost.",
            steps: [
               "Press Play again. A file that was busy or locked usually works the second time.",
               "Still stuck? Reinstall Roblox from roblox.com, which puts all of its files back.",
               "Then press Start fresh. PrismShade keeps the old backups in a folder beside its mods, and Play works again.",
            ],
            actions: ["downloadRoblox", "startFresh"],
            details: failure.detail,
         };

      case "hookNotInstalled":
         return {
            tone: "danger",
            title: "PrismShade loaded but couldn't attach to the renderer",
            summary:
               "The runtime loaded into Roblox, but its renderer hook didn't install within 15 seconds, " +
               "so no effects will draw.",
            steps: ["Quit Roblox.", "Press Play again.", SEND_LOG],
            actions: ["showLog"],
            details: failure.banner,
         };
   }
}
