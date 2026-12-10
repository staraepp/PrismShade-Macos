import { useState } from "react";

import { openLink, quitLauncher, type Link, type Persistence } from "../api";
import EffectImport from "../components/EffectImport";
import FixCard from "../components/FixCard";
import PageHeader from "../components/PageHeader";
import Segmented from "../components/Segmented";
import { SettingGroup, SettingRow } from "../components/SettingRow";
import Toggle from "../components/Toggle";
import { describeFailure, type FailureAction } from "../failures";
import { PAGE_ICONS } from "../pageIcons";
import { SETTINGS_UNSAVED, type LauncherSettings } from "../settings";
import { usePersistentMode } from "../usePersistentMode";

type SettingsTab = "general" | "effects";

const TABS: { value: SettingsTab; label: string }[] = [
   { value: "general", label: "General" },
   { value: "effects", label: "Effects" },
];

interface SettingsPageProps {
   settings: LauncherSettings;
   // The last change could not be stored.
   unsaved: boolean;
   discordAvailable: boolean;
   // Whether a Roblox opened any other way loads PrismShade; null before the first check.
   persistence: Persistence | null;
   // Roblox is open, or a Play is under way: neither lets Roblox's files change.
   robloxBusy: boolean;
   onChange: (changes: Partial<LauncherSettings>) => void;
   onReset: () => void;
   onPersistenceChanged: () => Promise<void>;
}

export default function SettingsPage(props: SettingsPageProps) {
   const { settings, unsaved, discordAvailable, persistence, robloxBusy, onChange, onReset, onPersistenceChanged } = props;
   const [error, setError] = useState<string | null>(null);
   const [tab, setTab] = useState<SettingsTab>("general");
   const persistent = usePersistentMode(onPersistenceChanged);

   async function runFix(action: FailureAction) {
      switch (action) {
         case "downloadRoblox":
            await openLink("robloxDownload");
            return;
         case "openAppManagement":
            await openLink("appManagementSettings");
            return;
         case "showLog":
            await openLink("globalLog");
            return;
         case "startFresh":
            return;
      }
   }

   async function open(link: Link) {
      setError(null);

      try {
         await openLink(link);
      } catch (reason) {
         setError(String(reason));
      }
   }

   const persistenceLost = persistence !== null && persistence.wanted && !persistence.active;

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.settings}
            eyebrow="Launcher"
            title="Settings"
            description="How PrismShade behaves, and where it keeps its files."
            actions={<Segmented label="Settings section" value={tab} options={TABS} onChange={setTab} />}
         />

         {unsaved && (
            <p className="action-error" role="alert">
               {SETTINGS_UNSAVED}
            </p>
         )}

         {tab === "effects" && <EffectImport />}

         {tab === "general" && (
            <>
               {error && <p className="action-error">{error}</p>}

               <SettingGroup title="Playing">
                  <SettingRow
                     title="Hide in the menu bar"
                     description="Once Roblox is running, PrismShade tucks itself into the menu bar. Click its icon there to bring this window back."
                     control={
                        <Toggle
                           label="Hide in the menu bar"
                           checked={settings.hideAfterPlay}
                           onChange={(hideAfterPlay) => onChange({ hideAfterPlay })}
                        />
                     }
                  />
                  {discordAvailable && (
                     <SettingRow
                        title="Show on Discord"
                        description="While Discord is open, your profile shows the Roblox game you're in and your preset."
                        control={
                           <Toggle
                              label="Show on Discord"
                              checked={settings.showOnDiscord}
                              onChange={(showOnDiscord) => onChange({ showOnDiscord })}
                           />
                        }
                     />
                  )}
                  {persistence?.supported && (
                     <SettingRow
                        title={persistenceLost ? "PrismShade is not in Roblox right now" : "Keep PrismShade in Roblox"}
                        description={
                           (persistenceLost
                              ? "Roblox updated since this was turned on. Set it up again, or press Play, which does it on the way."
                              : "Roblox loads PrismShade every time it opens, even from the Dock or a browser, until a Roblox " +
                                "update takes it out. Turning it on or off changes Roblox's own files.") +
                           (robloxBusy ? " Close Roblox to change it." : "")
                        }
                        control={
                           <div className="button-row">
                              {persistenceLost && (
                                 <button
                                    type="button"
                                    className="button"
                                    disabled={persistent.pending || robloxBusy}
                                    onClick={() => void persistent.change(true)}
                                 >
                                    Set up again
                                 </button>
                              )}
                              <Toggle
                                 label="Keep PrismShade in Roblox"
                                 checked={persistence.wanted}
                                 disabled={persistent.pending || robloxBusy}
                                 onChange={(enabled) => void persistent.change(enabled)}
                              />
                           </div>
                        }
                     />
                  )}
               </SettingGroup>

               {persistent.failure && (
                  <>
                     <p className="action-error" role="alert">
                        {describeFailure(persistent.failure).title}. {describeFailure(persistent.failure).summary}
                     </p>
                     <FixCard copy={describeFailure(persistent.failure)} onAction={runFix} />
                  </>
               )}

               <SettingGroup title="Folders">
                  <SettingRow
                     title="Open a folder"
                     description="Your effects, your presets with ReShade's settings, and PrismShade's copies of your mods."
                     control={
                        <div className="button-row">
                           <button type="button" className="button" onClick={() => void open("shadersFolder")}>
                              Shaders
                           </button>
                           <button type="button" className="button" onClick={() => void open("presetsFolder")}>
                              Presets
                           </button>
                           <button type="button" className="button" onClick={() => void open("modsFolder")}>
                              Mods
                           </button>
                        </div>
                     }
                  />
               </SettingGroup>

               <SettingGroup title="Start over">
                  <SettingRow
                     title="Reset the launcher"
                     description="Puts the launcher's look and settings back to how they started. Presets and Roblox choices stay."
                     control={
                        <button type="button" className="button" onClick={onReset}>
                           Reset
                        </button>
                     }
                  />
                  <SettingRow
                     title="Quit PrismShade"
                     description="Closes the launcher. If Roblox is open, it keeps running with its effects."
                     control={
                        <button type="button" className="button" onClick={() => void quitLauncher()}>
                           Quit
                        </button>
                     }
                  />
               </SettingGroup>
            </>
         )}
      </div>
   );
}
