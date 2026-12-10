import { ArrowSquareOut, CircleNotch, DownloadSimple, FileArrowUp, Wrench } from "@phosphor-icons/react";

import type { CatalogPack } from "../api";
import { catalogActionLabel, catalogStateNote } from "../effectPacks";
import { SettingGroup, SettingRow } from "./SettingRow";

interface EffectCatalogProps {
   packs: CatalogPack[];
   // The key of the import in progress, "catalog:<id>" for these buttons.
   pending: string | null;
   busy: boolean;
   onGet: (pack: CatalogPack) => void;
   onOpenSource: (pack: CatalogPack) => void;
   onChooseZip: () => void;
}

// Effect packs PrismShade gets from their authors in one click. Each row names the
// author and says plainly where the files come from.
export default function EffectCatalog({ packs, pending, busy, onGet, onOpenSource, onChooseZip }: EffectCatalogProps) {
   if (packs.length === 0) {
      return null;
   }

   return (
      <SettingGroup title="Get effects">
         {packs.map((pack) => {
            const action = catalogActionLabel(pack);
            const note = catalogStateNote(pack);
            const isWorking = pending === `catalog:${pack.id}`;
            const isProblem = pack.state === "partial" || pack.state === "changed";

            return (
               <div key={pack.id} className="catalog-pack">
                  <SettingRow
                     title={`${pack.name}, by ${pack.author}`}
                     description={
                        <>
                           {/* A problem note says what matters now, so it stands in for the summary. */}
                           {!isProblem && pack.summary}
                           {note && <span className={isProblem ? "missing-effects" : "catalog-note"}>{note}</span>}
                           <span className="catalog-licence">{pack.licence}</span>
                        </>
                     }
                     control={
                        <div className="catalog-actions">
                           {action === null ? (
                              <span className="tag tag-accent" title="Installed, as the author released it.">
                                 Installed
                              </span>
                           ) : (
                              <button
                                 type="button"
                                 className={pack.state === "missing" ? "button button-primary" : "button"}
                                 disabled={busy}
                                 onClick={() => onGet(pack)}
                              >
                                 {isWorking ? (
                                    <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
                                 ) : pack.state === "changed" ? (
                                    <Wrench size={15} weight="bold" aria-hidden />
                                 ) : (
                                    <DownloadSimple size={15} weight="bold" aria-hidden />
                                 )}
                                 {isWorking ? "Downloading" : action}
                              </button>
                           )}
                           <button type="button" className="button button-small" onClick={() => onOpenSource(pack)}>
                              <ArrowSquareOut size={14} aria-hidden />
                              View on GitHub
                           </button>
                           <button
                              type="button"
                              className="button button-small"
                              disabled={busy}
                              title="For when GitHub can't be reached: download the author's ZIP elsewhere, then choose it here."
                              onClick={onChooseZip}
                           >
                              <FileArrowUp size={14} aria-hidden />
                              Use a ZIP instead
                           </button>
                        </div>
                     }
                  />
               </div>
            );
         })}
      </SettingGroup>
   );
}
