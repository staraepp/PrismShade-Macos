import { File, Folder, FolderOpen, Plus, Trash } from "@phosphor-icons/react";
import { useEffect, useState } from "react";

import {
   addRobloxMod,
   chooseFolder,
   openLink,
   removeRobloxMod,
   setRobloxModEnabled,
   type RobloxCustomization,
} from "../api";
import PageHeader from "../components/PageHeader";
import PlayNote from "../components/PlayNote";
import { SettingGroup, SettingRow } from "../components/SettingRow";
import Toggle from "../components/Toggle";
import { PAGE_ICONS } from "../pageIcons";
import { useAction } from "../useAction";

interface ModsPageProps {
   roblox: RobloxCustomization | null;
   robloxOpen: boolean;
   onChanged: () => Promise<void>;
}

const CONFIRM_WINDOW_MS = 4000;

function ExampleMod() {
   return (
      <ul className="example-tree" aria-label="Example mod">
         <li>
            <Folder size={15} weight="duotone" aria-hidden />
            My mod
            <ul>
               <li>
                  <Folder size={15} weight="duotone" aria-hidden />
                  sounds
                  <ul>
                     <li>
                        <File size={15} weight="duotone" aria-hidden />
                        ouch.ogg
                        <span className="example-tree-note">the classic oof</span>
                     </li>
                  </ul>
               </li>
               <li>
                  <Folder size={15} weight="duotone" aria-hidden />
                  textures
                  <span className="example-tree-note">any texture Roblox ships</span>
               </li>
            </ul>
         </li>
      </ul>
   );
}

export default function ModsPage({ roblox, robloxOpen, onChanged }: ModsPageProps) {
   const { run, pending, error } = useAction();
   const [confirming, setConfirming] = useState<string | null>(null);
   const mods = roblox?.mods ?? [];

   useEffect(() => {
      if (confirming === null) {
         return undefined;
      }

      const timer = window.setTimeout(() => setConfirming(null), CONFIRM_WINDOW_MS);

      return () => window.clearTimeout(timer);
   }, [confirming]);

   const add = () =>
      run("add", async () => {
         const path = await chooseFolder("Choose a mod folder");

         if (path !== null) {
            await addRobloxMod(path);
            await onChanged();
         }
      });

   const toggle = (id: string, enabled: boolean) =>
      run(id, async () => {
         await setRobloxModEnabled(id, enabled);
         await onChanged();
      });

   const remove = (id: string) => {
      if (confirming !== id) {
         setConfirming(id);
         return;
      }

      setConfirming(null);
      void run(id, async () => {
         await removeRobloxMod(id);
         await onChanged();
      });
   };

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.mods}
            eyebrow="Roblox"
            title="Add mods to Roblox"
            description="Swap Roblox's sounds, textures and other files for your own."
            actions={
               <>
                  <button
                     type="button"
                     className="button button-primary"
                     disabled={roblox === null || pending !== null}
                     onClick={() => void add()}
                  >
                     <Plus size={15} weight="bold" aria-hidden />
                     Add a mod
                  </button>
                  <button type="button" className="button" onClick={() => void run("open", () => openLink("modsFolder"))}>
                     <FolderOpen size={15} aria-hidden />
                     Open folder
                  </button>
               </>
            }
         />

         <PlayNote robloxOpen={robloxOpen} />

         {error && <p className="action-error">{error}</p>}

         {mods.length > 0 && (
            <SettingGroup>
               {mods.map((mod) => {
                  const isConfirming = confirming === mod.id;

                  return (
                     <SettingRow
                        key={mod.id}
                        title={mod.name}
                        description={mod.fileCount === 1 ? "1 file" : `${mod.fileCount} files`}
                        control={
                           <>
                              <button
                                 type="button"
                                 className={isConfirming ? "button button-danger" : "button button-icon"}
                                 aria-label={isConfirming ? `Confirm removing ${mod.name}` : `Remove ${mod.name}`}
                                 title="Removes PrismShade's copy. Your folder stays."
                                 disabled={pending !== null}
                                 onClick={() => remove(mod.id)}
                              >
                                 <Trash size={15} aria-hidden />
                                 {isConfirming && "Remove"}
                              </button>
                              <Toggle
                                 label={`Use ${mod.name}`}
                                 checked={mod.enabled}
                                 onChange={(enabled) => void toggle(mod.id, enabled)}
                              />
                           </>
                        }
                     />
                  );
               })}
            </SettingGroup>
         )}

         <div className={mods.length === 0 ? "empty empty-mods" : "card empty-mods"}>
            <div>
               <p className="empty-title">{mods.length === 0 ? "No mods yet" : "Making a mod"}</p>
               <p>
                  A mod is a folder laid out like Roblox's own files. Put a file where Roblox keeps the one it
                  replaces, then press Add a mod and choose the folder.
               </p>
            </div>
            <ExampleMod />
         </div>

         <p className="footnote">
            PrismShade keeps its own copy of each mod, so your folder stays as it is. When two mods change the same
            file, the one lower in the list wins.
         </p>
      </div>
   );
}
