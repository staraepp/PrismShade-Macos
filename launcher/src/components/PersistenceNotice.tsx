import { ArrowsClockwise, CircleNotch } from "@phosphor-icons/react";

import { describeFailure } from "../failures";
import { usePersistentMode } from "../usePersistentMode";

// Home's note after a Roblox update took PrismShade out of a Roblox opened any other way.
export default function PersistenceNotice({ onChanged }: { onChanged: () => Promise<void> }) {
   const persistent = usePersistentMode(onChanged);
   const problem = persistent.failure === null ? null : describeFailure(persistent.failure);

   return (
      <section className="notice" aria-label="PrismShade is no longer in Roblox">
         <div className="notice-text">
            <strong>Roblox updated, so PrismShade is no longer in it.</strong>
            <span>
               {problem === null
                  ? "Set it up again so a Roblox you open yourself loads it. Pressing Play does this as well."
                  : `${problem.title}. ${problem.steps.join(" ")}`}
            </span>
         </div>

         <button type="button" className="button" disabled={persistent.pending} onClick={() => void persistent.change(true)}>
            {persistent.pending ? (
               <CircleNotch className="spin" size={16} weight="bold" aria-hidden />
            ) : (
               <ArrowsClockwise size={16} weight="bold" aria-hidden />
            )}
            Set up again
         </button>
      </section>
   );
}
