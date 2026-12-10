import { Check, CircleNotch, X } from "@phosphor-icons/react";

import type { Failure, Session } from "../api";

const STEPS = ["Find Roblox", "Set up Roblox", "Open Roblox", "Load PrismShade", "Connect"];
const ALL_DONE = STEPS.length;

function failedStep(failure: Failure): number {
   switch (failure.kind) {
      case "robloxMissing":
      case "robloxRunning":
      case "architectureMismatch":
      case "runtimeMissing":
      case "runtimeStageFailed":
      case "loaderUnavailable":
         return 0;
      case "appManagementDenied":
      case "robloxNotWritable":
      case "prepareFailed":
      case "prepareIncomplete":
      case "persistenceFailed":
      case "robloxModsFailed":
      case "robloxRestoreFailed":
         return 1;
      case "launchFailed":
      case "updateFollowFailed":
         return 2;
      case "runtimeNotLoaded":
         return 3;
      case "closedDuringStartup":
         return failure.runtimeLoaded ? 4 : 3;
      case "hookNotInstalled":
         return 4;
   }
}

// The step in progress or the one that failed; -1 before Play.
function currentStep(session: Session): number {
   switch (session.phase) {
      case "idle":
         return -1;
      case "checking":
         return 0;
      case "preparing":
         return 1;
      case "launching":
      case "updatingRoblox":
         return 2;
      case "waitingForRuntime":
         return 3;
      case "running":
         return session.hooked ? ALL_DONE : 4;
      case "failed":
         return failedStep(session.failure);
   }
}

// The steps of one Play, drawn along the bottom of the Home banner.
export default function LaunchSteps({ session }: { session: Session }) {
   const current = currentStep(session);
   const hasFailed = session.phase === "failed";

   return (
      <ol className="steps" aria-label="Progress">
         {STEPS.map((label, index) => {
            const isDone = index < current;
            const isCurrent = index === current;
            let state = "pending";
            let mark = null;

            if (isDone) {
               state = "done";
               mark = <Check size={13} weight="bold" aria-hidden />;
            } else if (isCurrent && hasFailed) {
               state = "failed";
               mark = <X size={13} weight="bold" aria-hidden />;
            } else if (isCurrent) {
               state = "active";
               mark = <CircleNotch className="spin" size={13} weight="bold" aria-hidden />;
            }

            return (
               <li key={label} className={`step step-${state}`} aria-current={isCurrent ? "step" : undefined}>
                  <span className="step-mark">{mark}</span>
                  {label}
               </li>
            );
         })}
      </ol>
   );
}
