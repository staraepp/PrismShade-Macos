import { CircleNotch, DownloadSimple, FileArrowUp, FolderOpen, Trash } from "@phosphor-icons/react";
import { useEffect, useState, type FormEvent, type ReactNode } from "react";

import {
   chooseEffectFiles,
   chooseFile,
   chooseFolder,
   importEffectsFromFiles,
   importEffectsFromLink,
   installCatalogPack,
   listEffectCatalog,
   listEffectPacks,
   openEffectSource,
   removeEffectPack,
   type CatalogPack,
   type ImportedEffects,
   type ImportedPack,
} from "../api";
import { effectCount, importedMessage } from "../effectPacks";
import { timeAgo } from "../recentGames";
import { useAction } from "../useAction";
import EffectCatalog from "./EffectCatalog";
import { SettingGroup, SettingRow } from "./SettingRow";

const CONFIRM_WINDOW_MS = 4000;

export default function EffectImport() {
   const { run, pending, error } = useAction();
   const [packs, setPacks] = useState<ImportedPack[]>([]);
   const [catalog, setCatalog] = useState<CatalogPack[]>([]);
   const [link, setLink] = useState("");
   const [message, setMessage] = useState<string | null>(null);
   const [confirming, setConfirming] = useState<string | null>(null);
   const busy = pending !== null;

   async function refresh() {
      const [imported, available] = await Promise.all([
         listEffectPacks(),
         listEffectCatalog().catch(() => [] as CatalogPack[]),
      ]);

      setPacks(imported);
      setCatalog(available);
   }

   useEffect(() => {
      refresh().catch(() => setPacks([]));
   }, []);

   useEffect(() => {
      if (confirming === null) {
         return undefined;
      }

      const timer = window.setTimeout(() => setConfirming(null), CONFIRM_WINDOW_MS);

      return () => window.clearTimeout(timer);
   }, [confirming]);

   // Nothing is imported when a picker is cancelled.
   function importWith(key: string, work: () => Promise<ImportedEffects | null>) {
      setMessage(null);
      void run(key, async () => {
         const imported = await work();

         if (imported !== null) {
            setMessage(importedMessage(imported));
            await refresh();
         }
      });
   }

   function importLink(event: FormEvent) {
      event.preventDefault();

      const pasted = link.trim();

      if (pasted === "") {
         return;
      }

      importWith("link", async () => {
         const imported = await importEffectsFromLink(pasted);

         setLink("");
         return imported;
      });
   }

   const importFiles = () =>
      importWith("files", async () => {
         const paths = await chooseEffectFiles();

         return paths.length === 0 ? null : importEffectsFromFiles(paths);
      });

   const importFolder = () =>
      importWith("folder", async () => {
         const path = await chooseFolder("Choose an effect pack folder");

         return path === null ? null : importEffectsFromFiles([path]);
      });

   const getFromAuthor = (pack: CatalogPack) => importWith(`catalog:${pack.id}`, () => installCatalogPack(pack.id));

   const importAuthorsZip = () =>
      importWith("zip", async () => {
         const path = await chooseFile("Choose the author's ZIP", ["zip"]);

         return path === null ? null : importEffectsFromFiles([path]);
      });

   const remove = (folder: string) => {
      if (confirming !== folder) {
         setConfirming(folder);
         return;
      }

      setConfirming(null);
      setMessage(null);
      void run(`remove:${folder}`, async () => {
         await removeEffectPack(folder);
         await refresh();
      });
   };

   function iconOrSpinner(key: string, icon: ReactNode): ReactNode {
      return pending === key ? <CircleNotch className="spin" size={15} weight="bold" aria-hidden /> : icon;
   }

   return (
      <>
         <EffectCatalog
            packs={catalog}
            pending={pending}
            busy={busy}
            onGet={getFromAuthor}
            onOpenSource={(pack) => void openEffectSource(pack.id)}
            onChooseZip={importAuthorsZip}
         />

         <SettingGroup title="Import effects">
            <div className="setting-row setting-row-stacked">
               <div className="setting-row-text">
                  <span className="setting-row-title">From GitHub</span>
                  <span className="setting-row-description">
                     Paste a link to a repo, a folder in one, or an .fx file. A whole repo brings the headers and textures
                     its effects need.
                  </span>
               </div>

               <form className="import-link" noValidate onSubmit={importLink}>
                  <input
                     className="text-field"
                     type="text"
                     inputMode="url"
                     placeholder="https://github.com/owner/repo"
                     aria-label="GitHub link"
                     spellCheck={false}
                     autoCapitalize="off"
                     autoCorrect="off"
                     value={link}
                     disabled={busy}
                     onChange={(event) => setLink(event.target.value)}
                  />
                  <button type="submit" className="button button-primary" disabled={busy || link.trim() === ""}>
                     {iconOrSpinner("link", <DownloadSimple size={15} weight="bold" aria-hidden />)}
                     {pending === "link" ? "Importing" : "Import"}
                  </button>
               </form>
            </div>

            <SettingRow
               title="From this Mac"
               description=".fx and .fxh files, a pack's .zip, or its folder. Loose files go into My effects."
               control={
                  <>
                     <button type="button" className="button" disabled={busy} onClick={importFiles}>
                        {iconOrSpinner("files", <FileArrowUp size={15} aria-hidden />)}
                        Choose files
                     </button>
                     <button type="button" className="button" disabled={busy} onClick={importFolder}>
                        {iconOrSpinner("folder", <FolderOpen size={15} aria-hidden />)}
                        Choose folder
                     </button>
                  </>
               }
            />
         </SettingGroup>

         {error && <p className="action-error">{error}</p>}
         {message && <p className="action-note">{message}</p>}

         {packs.length > 0 && (
            <SettingGroup title="Imported effects">
               {packs.map((pack) => {
                  const isConfirming = confirming === pack.folder;

                  return (
                     <SettingRow
                        key={pack.folder}
                        title={pack.folder}
                        description={`${pack.label}, ${effectCount(pack.effects)}, imported ${timeAgo(pack.importedAt)}`}
                        control={
                           <button
                              type="button"
                              className={isConfirming ? "button button-danger" : "button button-icon"}
                              aria-label={isConfirming ? `Confirm removing ${pack.folder}` : `Remove ${pack.folder}`}
                              title="Deletes this pack from the Shaders folder."
                              disabled={busy}
                              onClick={() => remove(pack.folder)}
                           >
                              {iconOrSpinner(`remove:${pack.folder}`, <Trash size={15} aria-hidden />)}
                              {isConfirming && "Remove"}
                           </button>
                        }
                     />
                  );
               })}
            </SettingGroup>
         )}
      </>
   );
}
