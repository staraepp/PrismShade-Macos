import { openLink } from "../api";
import { ATTRIBUTION_ADDRESS, ATTRIBUTION_LEAD } from "../attribution";

// A quiet line saying who makes PrismShade, with the address as a link.
export default function Attribution({ className }: { className?: string }) {
   return (
      <p className={className === undefined ? "attribution" : `attribution ${className}`}>
         {ATTRIBUTION_LEAD}{" "}
         <button
            type="button"
            className="attribution-link"
            onClick={() => void openLink("discordInvite")}
            title="Open the PrismShade Discord"
         >
            {ATTRIBUTION_ADDRESS}
         </button>
         .
      </p>
   );
}
