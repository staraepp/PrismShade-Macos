import { useEffect, useRef, useState } from "react";

import { setGameFlags, type GameFlags, type RobloxCustomization } from "../api";
import PageHeader from "../components/PageHeader";
import PlayNote from "../components/PlayNote";
import RangeSlider from "../components/RangeSlider";
import Segmented from "../components/Segmented";
import { SettingGroup, SettingRow } from "../components/SettingRow";
import Toggle from "../components/Toggle";
import {
   changedFlagCount,
   DEFAULT_FLAGS,
   DEFAULT_MASTER_VOLUME,
   DEFAULT_MOUSE_SENSITIVITY,
   FRAME_RATE_CAPS,
   GRAPHICS_QUALITY_LEVELS,
} from "../gameFlags";
import { LatestChanges } from "../latestChanges";
import { PAGE_ICONS } from "../pageIcons";
import { useAction } from "../useAction";

interface GameSettingsPageProps {
   roblox: RobloxCustomization | null;
   robloxOpen: boolean;
   onChanged: () => Promise<void>;
}

type Section = "graphics" | "display" | "controls";

const SECTIONS: { value: Section; label: string }[] = [
   { value: "graphics", label: "Graphics" },
   { value: "display", label: "Display" },
   { value: "controls", label: "Controls & sound" },
];

const SAVED_SETTINGS_NOTE =
   "PrismShade sets them when you press Play and puts yours back when Roblox quits, unless you changed one in game. Roblox needs to have been opened once.";

const FOOTNOTES: Record<Section, string> = {
   graphics: "The first time you use these, macOS asks for your password so PrismShade can edit Roblox's settings file.",
   display: `Frame rate, stats and reduced motion come from Roblox's own menu. ${SAVED_SETTINGS_NOTE}`,
   controls: `These come from Roblox's own menu. ${SAVED_SETTINGS_NOTE}`,
};

const AUTO = "auto";

const ANTI_ALIASING = [
   { value: AUTO, label: "Auto" },
   { value: "1", label: "Off" },
   { value: "2", label: "2x" },
   { value: "4", label: "4x" },
   { value: "8", label: "8x" },
];

const TEXTURES = [
   { value: AUTO, label: "Auto" },
   { value: "0", label: "Low" },
   { value: "1", label: "Medium" },
   { value: "2", label: "High" },
   { value: "3", label: "Max" },
];

const FRAME_RATES = [
   { value: AUTO, label: "Auto" },
   ...FRAME_RATE_CAPS.map((cap) => ({ value: String(cap), label: String(cap) })),
];

// Sliders move in whole steps: tenths of Roblox's 0 to 4 sensitivity, and
// percent of its 0 to 1 volume.
const SENSITIVITY_STEPS = 10;
const VOLUME_STEPS = 100;

function optionOf(value: number | null): string {
   return value === null ? AUTO : String(value);
}

function valueOf(option: string): number | null {
   return option === AUTO ? null : Number(option);
}

export default function GameSettingsPage({ roblox, robloxOpen, onChanged }: GameSettingsPageProps) {
   const { run, error } = useAction();
   const [flags, setFlags] = useState<GameFlags>(roblox?.flags ?? DEFAULT_FLAGS);
   const [section, setSection] = useState<Section>("graphics");
   const latest = useRef(new LatestChanges<GameFlags>(flags));
   // Saves go out in order, so quick changes can't land out of order.
   const saving = useRef(Promise.resolve());

   useEffect(() => {
      if (roblox !== null && latest.current.read(roblox.flags)) {
         setFlags(roblox.flags);
      }
   }, [roblox]);

   const change = (changes: Partial<GameFlags>) => {
      const next = latest.current.ask(changes);

      setFlags(next);
      saving.current = saving.current.then(() =>
         run("flags", async () => {
            try {
               await setGameFlags(next);
            } finally {
               // Once no save waits, what is on disk is read back, which also
               // undoes a change that failed to save.
               if (latest.current.finished()) {
                  await onChanged();
               }
            }
         }),
      );
   };

   const hasChanges = changedFlagCount(flags) > 0;
   const qualityLevel = flags.graphicsQuality;

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.gameSettings}
            eyebrow="Roblox"
            title="Customize your Roblox settings"
            description="Graphics, display and control options, set from outside the game."
            actions={
               <button type="button" className="button" disabled={!hasChanges} onClick={() => change(DEFAULT_FLAGS)}>
                  Use Roblox's settings
               </button>
            }
         />

         <PlayNote robloxOpen={robloxOpen} />

         {error && <p className="action-error">{error}</p>}

         <div className="section-switch">
            <Segmented label="Settings section" value={section} options={SECTIONS} onChange={setSection} />
         </div>

         {section === "graphics" && (
            <SettingGroup>
               <SettingRow
                  title="Lock graphics quality"
                  description="Roblox keeps one quality level whatever its in-game slider says. Render distance still follows the slider."
                  control={
                     <Toggle
                        label="Lock graphics quality"
                        checked={qualityLevel !== null}
                        onChange={(isLocked) =>
                           change({ graphicsQuality: isLocked ? GRAPHICS_QUALITY_LEVELS.highest : null })
                        }
                     />
                  }
               />
               {qualityLevel !== null && (
                  <SettingRow
                     title="Quality level"
                     description="21 is the highest. Some older games don't load properly at the lowest levels."
                     control={
                        <RangeSlider
                           label="Quality level"
                           value={qualityLevel}
                           min={GRAPHICS_QUALITY_LEVELS.lowest}
                           max={GRAPHICS_QUALITY_LEVELS.highest}
                           onCommit={(level) => change({ graphicsQuality: level })}
                        />
                     }
                  />
               )}
               <SettingRow
                  title="Texture quality"
                  description="Higher looks sharper and uses more memory."
                  control={
                     <Segmented
                        label="Texture quality"
                        value={optionOf(flags.textureQuality)}
                        options={TEXTURES}
                        onChange={(option) => change({ textureQuality: valueOf(option) })}
                     />
                  }
               />
               <SettingRow
                  title="Anti-aliasing"
                  description="Smooths jagged edges."
                  control={
                     <Segmented
                        label="Anti-aliasing"
                        value={optionOf(flags.antiAliasing)}
                        options={ANTI_ALIASING}
                        onChange={(option) => change({ antiAliasing: valueOf(option) })}
                     />
                  }
               />
               <SettingRow
                  title="Simpler unions"
                  description="Unions switch to their simplest shapes at every distance. Faster in busy builds, blockier up close."
                  control={
                     <Toggle
                        label="Simpler unions"
                        checked={flags.simpleUnions}
                        onChange={(simpleUnions) => change({ simpleUnions })}
                     />
                  }
               />
               <SettingRow
                  title="Freeze lighting"
                  description="Roblox stops recalculating its lighting grid. Faster, but light and shadow no longer follow things that move."
                  control={
                     <Toggle
                        label="Freeze lighting"
                        checked={flags.freezeLighting}
                        onChange={(freezeLighting) => change({ freezeLighting })}
                     />
                  }
               />
               <SettingRow
                  title="Gray sky"
                  description="Swaps Roblox's default sky for plain gray. Games with their own sky keep it."
                  control={
                     <Toggle label="Gray sky" checked={flags.graySky} onChange={(graySky) => change({ graySky })} />
                  }
               />
            </SettingGroup>
         )}

         {section === "display" && (
            <SettingGroup>
               <SettingRow
                  title="Frame rate cap"
                  description="The most frames Roblox draws each second. A Mac also stops at its display's refresh rate."
                  control={
                     <Segmented
                        label="Frame rate cap"
                        value={optionOf(flags.frameRateCap)}
                        options={FRAME_RATES}
                        onChange={(option) => change({ frameRateCap: valueOf(option) })}
                     />
                  }
               />
               <SettingRow
                  title="Full resolution"
                  description="Roblox draws at your display's full resolution when macOS scales it. Sharper, and more work for the GPU."
                  control={
                     <Toggle
                        label="Full resolution"
                        checked={flags.fullResolution}
                        onChange={(fullResolution) => change({ fullResolution })}
                     />
                  }
               />
               <SettingRow
                  title="Ray traced reflections (experimental)"
                  description="Reflections that include what is off screen, such as the ground reflecting the sky or a building behind you. It records what the game draws and traces rays into it where the screen has no answer, so it costs GPU time and works best on a Mac with an M3 or newer. Its mode (Off, Hybrid or Full) is under Reflections in the F8 overlay. Applies the next time you press Play."
                  control={
                     <Toggle
                        label="Ray traced reflections"
                        checked={flags.rayTracedReflections}
                        onChange={(rayTracedReflections) => change({ rayTracedReflections })}
                     />
                  }
               />
               <SettingRow
                  title="Performance stats"
                  description="Shows Roblox's frame time, memory and network readout, handy for seeing what effects cost."
                  control={
                     <Toggle
                        label="Performance stats"
                        checked={flags.performanceStats}
                        onChange={(performanceStats) => change({ performanceStats })}
                     />
                  }
               />
               <SettingRow
                  title="Reduced motion"
                  description="Fewer interface animations in Roblox's menus."
                  control={
                     <Toggle
                        label="Reduced motion"
                        checked={flags.reducedMotion}
                        onChange={(reducedMotion) => change({ reducedMotion })}
                     />
                  }
               />
            </SettingGroup>
         )}

         {section === "controls" && (
            <SettingGroup>
               <SettingRow
                  title="Set mouse sensitivity"
                  description="How far the camera turns as the mouse moves."
                  control={
                     <Toggle
                        label="Set mouse sensitivity"
                        checked={flags.mouseSensitivity !== null}
                        onChange={(isSet) => change({ mouseSensitivity: isSet ? DEFAULT_MOUSE_SENSITIVITY : null })}
                     />
                  }
               />
               {flags.mouseSensitivity !== null && (
                  <SettingRow
                     title="Sensitivity"
                     description="1 is Roblox's default, 4 the most it allows."
                     control={
                        <RangeSlider
                           label="Mouse sensitivity"
                           value={Math.round(flags.mouseSensitivity * SENSITIVITY_STEPS)}
                           min={1}
                           max={4 * SENSITIVITY_STEPS}
                           format={(steps) => (steps / SENSITIVITY_STEPS).toFixed(1)}
                           onCommit={(steps) => change({ mouseSensitivity: steps / SENSITIVITY_STEPS })}
                        />
                     }
                  />
               )}
               <SettingRow
                  title="Set volume"
                  description="Roblox's master volume when a game starts."
                  control={
                     <Toggle
                        label="Set volume"
                        checked={flags.masterVolume !== null}
                        onChange={(isSet) => change({ masterVolume: isSet ? DEFAULT_MASTER_VOLUME : null })}
                     />
                  }
               />
               {flags.masterVolume !== null && (
                  <SettingRow
                     title="Volume"
                     control={
                        <RangeSlider
                           label="Volume"
                           value={Math.round(flags.masterVolume * VOLUME_STEPS)}
                           min={0}
                           max={VOLUME_STEPS}
                           format={(percent) => `${percent}%`}
                           onCommit={(percent) => change({ masterVolume: percent / VOLUME_STEPS })}
                        />
                     }
                  />
               )}
            </SettingGroup>
         )}

         <p className="footnote">{FOOTNOTES[section]}</p>
      </div>
   );
}
