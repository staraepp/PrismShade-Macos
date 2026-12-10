import { FolderOpen, Plus } from "@phosphor-icons/react";
import { useState } from "react";

import { addPreset, chooseFile, openLink, type PresetList } from "../api";
import GameLooksSection from "../components/GameLooksSection";
import LookBrowser from "../components/LookBrowser";
import MissingEffectsCard from "../components/MissingEffectsCard";
import PageHeader from "../components/PageHeader";
import Segmented from "../components/Segmented";
import { SettingGroup, SettingRow } from "../components/SettingRow";
import { withHomeShortened } from "../format";
import { PAGE_ICONS } from "../pageIcons";
import { effectSummary, missingEffectsNote } from "../presets";
import { OVERLAY_KEY } from "../status";
import { useEffectCatalog } from "../useEffectCatalog";

interface PresetsPageProps {
   presets: PresetList | null;
   locked: boolean;
   onChoose: (path: string) => Promise<void>;
   onAdded: () => Promise<void>;
}

type PresetsView = "list" | "previews" | "games";

const VIEW_OPTIONS: { value: PresetsView; label: string }[] = [
   { value: "list", label: "List" },
   { value: "previews", label: "Previews" },
   { value: "games", label: "Game looks" },
];

function fileStem(path: string): string {
   const fileName = path.split("/").pop() ?? path;

   return fileName.replace(/\.[^.]+$/, "");
}

export default function PresetsPage({ presets, locked, onChoose, onAdded }: PresetsPageProps) {
   const [pending, setPending] = useState<string | null>(null);
   const [error, setError] = useState<string | null>(null);
   const [added, setAdded] = useState<string | null>(null);
   const [view, setView] = useState<PresetsView>("list");
   const catalog = useEffectCatalog(presets);

   async function choose(path: string) {
      setPending(path);
      setError(null);

      try {
         await onChoose(path);
      } catch (reason) {
         setError(String(reason));
      } finally {
         setPending(null);
      }
   }

   async function add() {
      setError(null);
      setAdded(null);

      try {
         const source = await chooseFile("Choose a ReShade preset", ["ini", "txt"]);

         if (source === null) {
            return;
         }

         const copy = await addPreset(source);
         await onAdded();
         setAdded(fileStem(copy));
      } catch (reason) {
         setError(String(reason));
      }
   }

   async function openFolder() {
      setError(null);

      try {
         await openLink("presetsFolder");
      } catch (reason) {
         setError(String(reason));
      }
   }

   const headerActions = (
      <>
         <button type="button" className="button" onClick={() => void add()}>
            <Plus size={15} aria-hidden />
            Add preset
         </button>
         <button type="button" className="button" onClick={() => void openFolder()}>
            <FolderOpen size={15} aria-hidden />
            Open folder
         </button>
      </>
   );

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.presets}
            title="Presets"
            description="A preset is a saved look: which effects are on and how each one is set. Pick the one Roblox starts with."
            actions={headerActions}
         />

         {locked && (
            <p className="notice">
               Roblox is open, so switching is paused here. Press {OVERLAY_KEY} in game to switch presets from the
               overlay, or quit Roblox.
            </p>
         )}

         {error && <p className="action-error">{error}</p>}
         {added && !error && (
            <p className="notice">
               Added {added}. {locked ? `Switch to it from the overlay with ${OVERLAY_KEY}.` : "Press Use to start Roblox with it."}
            </p>
         )}

         {presets !== null && !presets.hasConfig && (
            <div className="empty">
               <p className="empty-title">No presets yet</p>
               <p>PrismShade creates its settings the first time it runs in Roblox. Press Play once, then come back.</p>
            </div>
         )}

         {presets !== null && presets.hasConfig && presets.presets.length === 0 && (
            <div className="empty">
               <p className="empty-title">No presets in the folder</p>
               <p>
                  Save one from the overlay in game, or add a ReShade preset (.ini) with Add preset. Files dropped into
                  the presets folder appear when you come back to PrismShade.
               </p>
            </div>
         )}

         {presets !== null && presets.presets.length > 0 && (
            <div className="presets-view">
               <Segmented label="Show presets as" value={view} options={VIEW_OPTIONS} onChange={setView} />
            </div>
         )}

         {presets !== null && presets.presets.length > 0 && view === "previews" && (
            <LookBrowser
               presets={presets.presets}
               locked={locked}
               switching={pending}
               onUse={(path) => void choose(path)}
            />
         )}

         {presets !== null && presets.presets.length > 0 && view === "games" && (
            <GameLooksSection presets={presets} robloxOpen={locked} />
         )}

         {/* Only with the list: the previews and game looks fill the page, and a preview already
             says when its effects are missing. */}
         {view === "list" && (
            <MissingEffectsCard presets={presets} catalog={catalog} scope="all" onInstalled={onAdded} />
         )}

         {presets !== null && presets.presets.length > 0 && view === "list" && (
            <SettingGroup>
               {presets.presets.map((preset) => (
                  <SettingRow
                     key={preset.path}
                     title={preset.name}
                     description={
                        <>
                           {effectSummary(preset.effects)}
                           {preset.missingEffects.length > 0 && (
                              <span className="missing-effects">{missingEffectsNote(preset.missingEffects)}</span>
                           )}
                        </>
                     }
                     control={
                        preset.active ? (
                           <span className="tag tag-accent">In use</span>
                        ) : (
                           <button
                              type="button"
                              className="button"
                              disabled={locked || pending !== null}
                              onClick={() => void choose(preset.path)}
                           >
                              {pending === preset.path ? "Switching" : "Use"}
                           </button>
                        )
                     }
                  />
               ))}
            </SettingGroup>
         )}

         {presets !== null && presets.hasConfig && view === "list" && (
            <p className="footnote">Presets live in {withHomeShortened(presets.folder)}</p>
         )}
      </div>
   );
}
