import { lazy, Suspense, useCallback, useEffect, useRef, useState } from "react";

import {
   choosePreset,
   getOverview,
   getRecentGames,
   getRobloxCustomization,
   isIntelMac,
   listPresets,
   onSession,
   readBackgroundVideo,
   readLauncherAsset,
   videoFileUrl,
   windowMaterial,
   type AssetKind,
   type Material,
   type Overview,
   type PresetList,
   type RecentGames,
   type RobloxCustomization,
   type Session,
   type VideoFile,
} from "./api";
import Sidebar, { type PageId } from "./components/Sidebar";
import Tour from "./components/Tour";
import TitleBar from "./components/TitleBar";
import VideoBackground from "./components/VideoBackground";
import YoutubeBackground from "./components/YoutubeBackground";
import WavesBackground from "./components/WavesBackground";
import { applyLook, onSystemThemeChange, resolvedTheme, type LauncherAssets } from "./look";
import AppearancePage from "./pages/AppearancePage";
import ClipsPage from "./pages/ClipsPage";
import CursorPage from "./pages/CursorPage";
import FontPage from "./pages/FontPage";
import GameSettingsPage from "./pages/GameSettingsPage";
import HelpPage from "./pages/HelpPage";
import HomePage from "./pages/HomePage";
import ModsPage from "./pages/ModsPage";
import PresetsPage from "./pages/PresetsPage";
import SettingsPage from "./pages/SettingsPage";
import { cachedRecentGames, cacheRecentGames } from "./recentGames";
import { useRobloxFontFace } from "./robloxFont";
import { DEFAULT_SETTINGS, loadSettings, saveSettings, startedFresh, type LauncherSettings } from "./settings";
import { isBusy, summarize } from "./status";
import { markTourShown, markTourStarted, shouldStartTour } from "./tour";

// The shader library is a sizeable part of the interface's code, so the window paints before it loads.
const AuroraBackground = lazy(() => import("./components/AuroraBackground"));

const ASSET_KINDS: AssetKind[] = ["background", "logo", "font", "cursor"];
// Focusing the window reads the game history again at most this often; it
// asks Roblox's web APIs about the games.
const GAMES_REFRESH_INTERVAL_MS = 60_000;

function isSettled(session: Session): boolean {
   const isHooked = session.phase === "running" && session.hooked;

   return session.phase === "idle" || session.phase === "failed" || isHooked;
}

export default function App() {
   const [page, setPage] = useState<PageId>("home");
   const [overview, setOverview] = useState<Overview | null>(null);
   const [overviewError, setOverviewError] = useState<string | null>(null);
   const [session, setSession] = useState<Session>({ phase: "idle" });
   const [youtubeProblem, setYoutubeProblem] = useState<string | null>(null);
   const [presets, setPresets] = useState<PresetList | null>(null);
   const [roblox, setRoblox] = useState<RobloxCustomization | null>(null);
   const [recent, setRecent] = useState<RecentGames | null>(cachedRecentGames);
   const [refreshingGames, setRefreshingGames] = useState(false);
   const gamesReadAt = useRef(0);
   const [fontRevision, setFontRevision] = useState(0);
   const [settings, setSettings] = useState<LauncherSettings>(loadSettings);
   const [settingsUnsaved, setSettingsUnsaved] = useState(false);
   const [assets, setAssets] = useState<LauncherAssets>({});
   const [material, setMaterial] = useState<Material>("none");
   // Whether this is an Intel Mac, which draws shaders smaller and slower; null until it is known.
   const [lowPower, setLowPower] = useState<boolean | null>(null);
   const [systemThemeTick, setSystemThemeTick] = useState(0);
   const [touring, setTouring] = useState(shouldStartTour);

   const robloxFontReady = useRobloxFontFace(roblox?.font ?? null, fontRevision);

   useEffect(() => {
      windowMaterial()
         .then(setMaterial)
         .catch(() => setMaterial("none"));

      void Promise.all(
         ASSET_KINDS.map(async (kind) => [kind, await readLauncherAsset(kind).catch(() => null)] as const),
      ).then((entries) => {
         const loaded: LauncherAssets = {};

         for (const [kind, dataUrl] of entries) {
            if (dataUrl !== null) {
               loaded[kind] = dataUrl;
            }
         }

         setAssets((current) => ({ ...current, ...loaded }));
      });

      readBackgroundVideo()
         .then((video) => video !== null && setAssets((current) => ({ ...current, videoFile: videoFileUrl(video) })))
         .catch(() => undefined);

      return onSystemThemeChange(() => setSystemThemeTick((tick) => tick + 1));
   }, []);

   useEffect(() => {
      document.documentElement.dataset.material = material;
   }, [material]);

   // Remembered as soon as the tour opens, so one the app quit during opens again next launch.
   useEffect(() => {
      if (touring) {
         markTourStarted();
      }
   }, [touring]);

   useEffect(() => {
      isIntelMac()
         .then(setLowPower)
         .catch(() => setLowPower(false));
   }, []);

   // A first run on an Intel Mac starts on Glass instead of the moving background; the Appearance
   // page turns Aurora back on.
   useEffect(() => {
      if (lowPower === true && startedFresh) {
         setSettings((current) => (current.background === DEFAULT_SETTINGS.background ? { ...current, background: "glass" } : current));
      }
   }, [lowPower]);

   useEffect(() => {
      applyLook(settings, assets);
   }, [settings, assets, systemThemeTick]);

   useEffect(() => {
      setSettingsUnsaved(!saveSettings(settings));
   }, [settings]);

   const refreshPresets = useCallback(async () => {
      try {
         setPresets(await listPresets());
      } catch {
         setPresets(null);
      }
   }, []);

   const refreshRoblox = useCallback(async () => {
      try {
         setRoblox(await getRobloxCustomization());
      } catch {
         setRoblox(null);
      }
   }, []);

   const refreshGames = useCallback(async (force = true) => {
      const isRecent = Date.now() - gamesReadAt.current < GAMES_REFRESH_INTERVAL_MS;

      if (isRecent && !force) {
         return;
      }

      gamesReadAt.current = Date.now();
      setRefreshingGames(true);

      try {
         const next = await getRecentGames();

         setRecent(next);
         cacheRecentGames(next);
      } catch {
         // The games shown stay as they were.
      } finally {
         setRefreshingGames(false);
      }
   }, []);

   const refresh = useCallback(
      async (adoptSession = false, forceGames = false) => {
         void refreshPresets();
         void refreshRoblox();
         void refreshGames(forceGames);

         try {
            const next = await getOverview();

            setOverview(next);
            setOverviewError(null);

            if (adoptSession) {
               setSession(next.session);
            }
         } catch (error) {
            setOverviewError(String(error));
         }
      },
      [refreshPresets, refreshRoblox, refreshGames],
   );

   useEffect(() => {
      const stopListening = onSession((next) => setSession(next));
      const refreshOnFocus = () => void refresh();

      void refresh(true, true);
      window.addEventListener("focus", refreshOnFocus);

      return () => {
         window.removeEventListener("focus", refreshOnFocus);
         void stopListening.then((stop) => stop());
      };
   }, [refresh]);

   // A finished or failed Play attempt may have changed Roblox itself, and a
   // finished game adds to the history.
   const settledPhase = isSettled(session) ? session.phase : null;

   useEffect(() => {
      if (settledPhase !== null) {
         void refresh(false, true);
      }
   }, [settledPhase, refresh]);

   const leaveTour = useCallback(() => {
      markTourShown();
      setTouring(false);
      setPage("home");
   }, []);

   const changeSettings = (changes: Partial<LauncherSettings>) => setSettings((current) => ({ ...current, ...changes }));
   const changeAsset = (kind: AssetKind, dataUrl: string) => setAssets((current) => ({ ...current, [kind]: dataUrl }));
   const changeVideo = (video: VideoFile) => setAssets((current) => ({ ...current, videoFile: videoFileUrl(video) }));

   const switchPreset = async (path: string) => {
      await choosePreset(path);
      await refreshPresets();
   };

   const robloxFontChanged = async (fontChanged: boolean) => {
      await refreshRoblox();

      if (fontChanged) {
         setFontRevision((revision) => revision + 1);
      }
   };

   const summary = summarize(overview, overviewError, session);
   const robloxOpen = overview?.robloxRunning === true || session.phase === "running";
   const presetsLocked = robloxOpen || isBusy(session);
   const logo = settings.logo === "custom" ? (assets.logo ?? null) : null;
   // Moving backgrounds stop while Roblox runs, so the game keeps the GPU.
   const backgroundStill = robloxOpen && !isBusy(session);
   const playsVideoFile = settings.background === "video" && settings.video === "file";
   const playsYoutube = settings.background === "video" && settings.video === "youtube" && settings.youtubeId !== "";

   return (
      <div className="app">
         {settings.background === "aurora" && lowPower !== null && (
            <Suspense fallback={null}>
               <AuroraBackground
                  accent={settings.accent}
                  light={resolvedTheme(settings.theme) === "light"}
                  lowPower={lowPower}
                  still={backgroundStill}
               />
            </Suspense>
         )}
         {settings.background === "waves" && (
            <WavesBackground
               accent={settings.accent}
               light={resolvedTheme(settings.theme) === "light"}
               still={backgroundStill}
            />
         )}
         {playsVideoFile && assets.videoFile !== undefined && (
            <VideoBackground src={assets.videoFile} sound={settings.videoSound} still={backgroundStill} />
         )}
         {playsYoutube && (
            <YoutubeBackground
               id={settings.youtubeId}
               start={settings.youtubeStart}
               sound={settings.videoSound}
               still={backgroundStill}
               onProblem={setYoutubeProblem}
            />
         )}

         <TitleBar status={summary.brief} tone={summary.tone} />

         <div className="app-body">
            <Sidebar page={page} logo={logo} onSelect={setPage} />

            <main className="content">
               {page === "home" && (
                  <HomePage
                     overview={overview}
                     session={session}
                     summary={summary}
                     presets={presets}
                     roblox={roblox}
                     robloxFontReady={robloxFontReady}
                     recent={recent}
                     refreshingGames={refreshingGames}
                     accent={settings.accent}
                     logo={logo}
                     hideAfterPlay={settings.hideAfterPlay}
                     showOnDiscord={settings.showOnDiscord}
                     onRefresh={() => refresh()}
                     onRefreshGames={() => void refreshGames()}
                     onOpen={setPage}
                  />
               )}
               {page === "presets" && (
                  <PresetsPage
                     presets={presets}
                     locked={presetsLocked}
                     onChoose={switchPreset}
                     onAdded={refreshPresets}
                  />
               )}
               {page === "clips" && <ClipsPage />}
               {page === "cursor" && <CursorPage roblox={roblox} robloxOpen={robloxOpen} onChanged={refreshRoblox} />}
               {page === "font" && (
                  <FontPage roblox={roblox} robloxOpen={robloxOpen} fontReady={robloxFontReady} onChanged={robloxFontChanged} />
               )}
               {page === "gameSettings" && (
                  <GameSettingsPage roblox={roblox} robloxOpen={robloxOpen} onChanged={refreshRoblox} />
               )}
               {page === "mods" && <ModsPage roblox={roblox} robloxOpen={robloxOpen} onChanged={refreshRoblox} />}
               {page === "appearance" && (
                  <AppearancePage
                     settings={settings}
                     unsaved={settingsUnsaved}
                     assets={assets}
                     material={material}
                     youtubeProblem={youtubeProblem}
                     onChange={changeSettings}
                     onAsset={changeAsset}
                     onVideo={changeVideo}
                  />
               )}
               {page === "settings" && (
                  <SettingsPage
                     settings={settings}
                     unsaved={settingsUnsaved}
                     discordAvailable={overview?.discordAvailable ?? false}
                     persistence={overview?.persistence ?? null}
                     robloxBusy={presetsLocked}
                     onPersistenceChanged={() => refresh()}
                     onChange={changeSettings}
                     onReset={() => setSettings(lowPower === true ? { ...DEFAULT_SETTINGS, background: "glass" } : DEFAULT_SETTINGS)}
                  />
               )}
               {page === "help" && (
                  <HelpPage overview={overview} presets={presets} onReplayTour={() => setTouring(true)} />
               )}
            </main>
         </div>

         {touring && <Tour onShow={setPage} onLeave={leaveTour} />}
      </div>
   );
}
