import * as Tooltip from "@radix-ui/react-tooltip";
import { AnimatePresence, MotionConfig, motion } from "motion/react";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";

import {
   appInfo,
   getSettings,
   installStatus,
   listGames,
   saveSettings,
   SETTINGS_CHANGED,
   type GameCard,
   type InstallStatus,
   type Settings as SettingsValues,
} from "./api";
import { AppearanceProvider } from "./appearance";
import { WatchdogNotice } from "./components/WatchdogNotice";
import { AddGames } from "./components/AddGames";
import { Backdrop } from "./components/Shader";
import { Sidebar } from "./components/Sidebar";
import { lastPlayedGame } from "./library";
import { GameView } from "./pages/GameView";
import { Home } from "./pages/Home";
import { Installer } from "./pages/Installer";
import { Onboarding } from "./pages/Onboarding";
import { Settings } from "./pages/Settings";

const POLL_MS = 3000;

type Page = "library" | "settings";

export default function App() {
   const [games, setGames] = useState<GameCard[]>([]);
   const [loaded, setLoaded] = useState(false);
   const [settings, setSettings] = useState<SettingsValues | null>(null);
   const [install, setInstall] = useState<InstallStatus | null>(null);
   const [runtimeMissing, setRuntimeMissing] = useState(false);
   const [intelMac, setIntelMac] = useState(false);
   const [query, setQuery] = useState("");
   const [page, setPage] = useState<Page>("library");
   const [selected, setSelected] = useState<string | null>(null);
   const [adding, setAdding] = useState(false);
   const startApplied = useRef(false);

   const refresh = useCallback(async () => {
      try {
         setGames(await listGames());
      } finally {
         setLoaded(true);
      }
   }, []);

   useEffect(() => {
      void refresh();
      const timer = window.setInterval(() => void refresh(), POLL_MS);

      return () => window.clearInterval(timer);
   }, [refresh]);

   useEffect(() => {
      void getSettings().then(setSettings);
      void installStatus().then(setInstall);
      void appInfo().then((info) => {
         setRuntimeMissing(!info.runtime.available);
         setIntelMac(info.intelMac);
      });

      const onChanged = (event: Event) => setSettings((event as CustomEvent<SettingsValues>).detail);

      window.addEventListener(SETTINGS_CHANGED, onChanged);

      return () => window.removeEventListener(SETTINGS_CHANGED, onChanged);
   }, []);

   useEffect(() => {
      if (settings === null) {
         return;
      }

      const root = document.documentElement;

      root.dataset.accent = settings.accent;
      root.dataset.tiles = settings.tileSize;
      root.dataset.dots = settings.showRunningDots ? "on" : "off";
      root.dataset.motion = settings.animations;
   }, [settings]);

   useEffect(() => {
      if (startApplied.current || settings === null || !loaded) {
         return;
      }

      startApplied.current = true;

      if (settings.startPage === "lastGame") {
         setSelected(lastPlayedGame(games)?.path ?? null);
      }
   }, [settings, loaded, games]);

   const known = useMemo(() => new Set(games.map((game) => game.path)), [games]);
   const current = games.find((game) => game.path === selected) ?? null;

   const change = useCallback((next: SettingsValues) => {
      setSettings(next);
      void saveSettings(next).then(setSettings);
   }, []);

   if (settings === null || install === null) {
      return null;
   }

   if (install.origin === "diskImage") {
      return (
         <AppearanceProvider settings={settings} intelMac={intelMac}>
            <MotionConfig reducedMotion="user">
               <Installer status={install} />
            </MotionConfig>
         </AppearanceProvider>
      );
   }

   const pageKey = page === "settings" ? "settings" : current !== null ? `game:${current.path}` : "home";

   return (
      <AppearanceProvider settings={settings} intelMac={intelMac}>
         <MotionConfig reducedMotion={settings.animations === "reduced" ? "always" : "user"}>
            <Tooltip.Provider delayDuration={350}>
               <div className="shell">
                  {settings.onboarded ? <Backdrop /> : null}
                  <Sidebar
                     games={games}
                     query={query}
                     selected={current?.path ?? null}
                     page={page}
                     onQuery={setQuery}
                     onSelect={(path) => {
                        setPage("library");
                        setSelected(path);
                     }}
                     onSettings={() => setPage("settings")}
                     onAdd={() => setAdding(true)}
                  />
                  <main className="main">
                     <div className="main__drag" data-tauri-drag-region />
                     <WatchdogNotice />
                     <AnimatePresence mode="wait" initial={false}>
                        <motion.div
                           key={pageKey}
                           className="main__page"
                           initial={{ opacity: 0, y: 12, filter: "blur(4px)" }}
                           animate={{ opacity: 1, y: 0, filter: "blur(0px)" }}
                           exit={{ opacity: 0, y: -8, filter: "blur(4px)" }}
                           transition={{ duration: 0.2, ease: [0.22, 1, 0.36, 1] }}
                        >
                           {page === "settings" ? (
                              <Settings
                                 settings={settings}
                                 onChange={change}
                                 onFindGames={() => setAdding(true)}
                                 onRestartOnboarding={() => change({ ...settings, onboarded: false })}
                              />
                           ) : !loaded ? null : current !== null ? (
                              <GameView
                                 game={current}
                                 onChanged={() => void refresh()}
                                 onClosed={() => setSelected(null)}
                              />
                           ) : (
                              <Home
                                 games={games}
                                 query={query}
                                 showFeatured={settings.showFeatured}
                                 runtimeMissing={runtimeMissing}
                                 onOpen={(path) => setSelected(path)}
                                 onAdd={() => setAdding(true)}
                              />
                           )}
                        </motion.div>
                     </AnimatePresence>
                  </main>
                  {adding ? (
                     <AddGames
                        known={known}
                        onClose={() => setAdding(false)}
                        onAdded={(firstPath) => {
                           setAdding(false);
                           setPage("library");
                           void refresh().then(() => firstPath !== null && setSelected(firstPath));
                        }}
                     />
                  ) : null}
                  <AnimatePresence>
                     {!settings.onboarded ? (
                        <Onboarding
                           key="onboarding"
                           settings={settings}
                           known={known}
                           onChange={change}
                           onGamesAdded={() => void refresh()}
                           onDone={() => {
                              setPage("library");
                              change({ ...settings, onboarded: true });
                           }}
                        />
                     ) : null}
                  </AnimatePresence>
               </div>
            </Tooltip.Provider>
         </MotionConfig>
      </AppearanceProvider>
   );
}
