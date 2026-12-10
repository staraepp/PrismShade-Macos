import { openCommunity } from "../api";
import { ATTRIBUTION_ADDRESS, ATTRIBUTION_LEAD } from "../attribution";

// A quiet line saying who makes PrismShade, with the address as a link.
export function Attribution({ className }: { className?: string }) {
   return (
      <p className={className === undefined ? "attribution" : `attribution ${className}`}>
         {ATTRIBUTION_LEAD}{" "}
         <button
            type="button"
            className="attribution__link"
            onClick={() => void openCommunity()}
            title="Open the PrismShade Discord"
         >
            {ATTRIBUTION_ADDRESS}
         </button>
         .
      </p>
   );
}
