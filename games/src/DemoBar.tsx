import { emit } from "@tauri-apps/api/event";

import { getSettings, saveSettings, WATCHDOG_EVENT } from "./api";

const SCENES = [
   { name: "library", label: "Library" },
   { name: "empty", label: "No games" },
   { name: "installer", label: "Installer" },
   { name: "installer-update", label: "Installer (update)" },
   { name: "noruntime", label: "No runtime" },
] as const;

// Only shown in the browser preview, where there is no real app to restart.
export function DemoBar() {
   async function restartOnboarding() {
      await saveSettings({ ...(await getSettings()), onboarded: false });
   }

   async function showFrozenGame() {
      await emit(WATCHDOG_EVENT, {
         kind: "quit",
         game: "The Sims 4",
         pid: 44532,
         message:
            "The Sims 4 stopped drawing and has been waiting on the GPU for 33 seconds, so PrismShade quit it to keep macOS from hanging.",
      });
   }

   return (
      <div className="demo" role="group" aria-label="Demo controls">
         <span className="demo__label">Demo</span>
         <button type="button" className="demo__button demo__button--primary" onClick={() => void restartOnboarding()}>
            Restart onboarding
         </button>
         <button type="button" className="demo__button" onClick={() => void showFrozenGame()}>
            Frozen game
         </button>
         {SCENES.map((scene) => (
            <a key={scene.name} className="demo__button" href={`?preview=${scene.name}`}>
               {scene.label}
            </a>
         ))}
      </div>
   );
}
