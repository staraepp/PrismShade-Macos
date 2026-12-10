import { useState } from "react";

import type { FailureAction, FailureCopy } from "../failures";

const ACTION_LABELS: Record<FailureAction, string> = {
   downloadRoblox: "Download Roblox",
   openAppManagement: "Open App Management",
   showLog: "Show global log",
   startFresh: "Start fresh",
};

interface FixCardProps {
   copy: FailureCopy;
   onAction: (action: FailureAction) => Promise<void>;
}

// The status card above names the problem; this card says how to fix it.
export default function FixCard({ copy, onAction }: FixCardProps) {
   const [pending, setPending] = useState<FailureAction | null>(null);
   const [actionError, setActionError] = useState<string | null>(null);

   async function run(action: FailureAction) {
      setPending(action);
      setActionError(null);

      try {
         await onAction(action);
      } catch (error) {
         setActionError(String(error));
      } finally {
         setPending(null);
      }
   }

   return (
      <section className="card" aria-label="How to fix it">
         <div className="card-title">How to fix it</div>

         <ol className="fix-steps">
            {copy.steps.map((step) => (
               <li key={step}>{step}</li>
            ))}
         </ol>

         {copy.actions.length > 0 && (
            <div className="fix-actions">
               {copy.actions.map((action) => (
                  <button
                     key={action}
                     type="button"
                     className="button"
                     disabled={pending !== null}
                     onClick={() => void run(action)}
                  >
                     {ACTION_LABELS[action]}
                  </button>
               ))}
            </div>
         )}

         {actionError && <p className="action-error">{actionError}</p>}

         {copy.details && (
            <details>
               <summary>Details</summary>
               <pre>{copy.details}</pre>
            </details>
         )}
      </section>
   );
}
