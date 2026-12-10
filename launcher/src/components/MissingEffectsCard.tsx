import { CircleNotch, DownloadSimple } from "@phosphor-icons/react";
import { useState } from "react";

import { installCatalogPack, openEffectSource, type CatalogPack, type PresetList } from "../api";
import { importedMessage, needTitle, packNames, presetNeed } from "../effectPacks";
import { useAction } from "../useAction";

interface MissingEffectsCardProps {
   presets: PresetList | null;
   // From `useEffectCatalog`, so the page can lay itself out around the card.
   catalog: CatalogPack[];
   // "active": only the preset in use, as on Home; "all": every preset, as on the Presets page.
   scope: "active" | "all";
   // Called after an install, so the presets are read again and stop listing the effects as missing.
   onInstalled: () => Promise<void>;
}

// Offers the packs that bring the effects a preset names but the Shaders folder lacks, so a
// preset that arrived without its effects is one press from working.
export default function MissingEffectsCard({ presets, catalog, scope, onInstalled }: MissingEffectsCardProps) {
   const { run, pending, error } = useAction();
   const [message, setMessage] = useState<string | null>(null);
   const need = presetNeed(catalog, presets, scope);

   function get(pack: CatalogPack) {
      setMessage(null);
      void run(pack.id, async () => {
         const imported = await installCatalogPack(pack.id);

         setMessage(importedMessage(imported));
         await onInstalled();
      });
   }

   if (need === null) {
      return message === null ? null : <p className="action-note">{message}</p>;
   }

   return (
      <section className="card need-card" aria-label="Effects to get">
         <div className="card-title">
            {needTitle(need, scope)}
            <div className="fix-actions">
               {need.packs.map((pack) => (
                  <button
                     key={pack.id}
                     type="button"
                     className="button button-primary"
                     disabled={pending !== null}
                     onClick={() => get(pack)}
                  >
                     {pending === pack.id ? (
                        <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
                     ) : (
                        <DownloadSimple size={15} weight="bold" aria-hidden />
                     )}
                     {pending === pack.id ? "Downloading" : `Get ${pack.name}`}
                  </button>
               ))}
               {need.packs.map((pack) => (
                  <button
                     key={`${pack.id}:source`}
                     type="button"
                     className="button"
                     onClick={() => void openEffectSource(pack.id)}
                  >
                     {`View ${pack.name} on GitHub`}
                  </button>
               ))}
            </div>
         </div>

         <p className="card-text">
            PrismShade downloads {packNames(need.packs)} from the author&apos;s own GitHub page and checks every file
            before installing.
         </p>

         {need.packs.map((pack) => (
            <p key={pack.id} className="card-fine">
               {pack.licence}
            </p>
         ))}

         {error && <p className="action-error">{error}</p>}
      </section>
   );
}
