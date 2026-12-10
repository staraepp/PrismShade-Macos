import { Info } from "@phosphor-icons/react";

// Shown on every Roblox page: choices are saved now and reach Roblox at Play.
export default function PlayNote({ robloxOpen }: { robloxOpen: boolean }) {
   const text = robloxOpen
      ? "Roblox is open. Changes here apply the next time you press Play."
      : "Applies when you press Play. Roblox goes back to normal when it closes.";

   return (
      <p className="play-note">
         <Info size={15} weight="duotone" aria-hidden />
         {text}
      </p>
   );
}
