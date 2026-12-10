import {
   ArrowClockwise,
   ArrowUpRight,
   CircleNotch,
   ClockCounterClockwise,
   Play,
   Power,
} from "@phosphor-icons/react";
import { useState, type ReactNode } from "react";

import {
   dismissFailure,
   openLink,
   play,
   quitRoblox,
   restartRoblox,
   setAsideRobloxChanges,
   showRoblox,
   type Join,
   type Overview,
   type PresetList,
   type RecentGame,
   type RecentGames,
   type RobloxCustomization,
   type Session,
} from "../api";
import FixCard from "../components/FixCard";
import PersistenceNotice from "../components/PersistenceNotice";
import Greeting from "../components/Greeting";
import HeroCard from "../components/HeroCard";
import JumpBackIn from "../components/JumpBackIn";
import Loadout, { type LoadoutItem } from "../components/Loadout";
import Magnetic from "../components/Magnetic";
import MissingEffectsCard from "../components/MissingEffectsCard";
import type { LogoMood } from "../components/LogoStage";
import type { PageId } from "../components/Sidebar";
import { cursorPack } from "../cursors";
import { presetNeed } from "../effectPacks";
import { describeFailure, type FailureAction } from "../failures";
import { PAGE_ICONS } from "../pageIcons";
import { joinGame, joinServer } from "../recentGames";
import { fontDisplayName, ROBLOX_FONT_FAMILY } from "../robloxFont";
import { needsSetUpAgain } from "../persistentMode";
import { isBusy, OVERLAY_KEY, visibleFailure, type StatusSummary } from "../status";
import { useEffectCatalog } from "../useEffectCatalog";

interface HomePageProps {
   overview: Overview | null;
   session: Session;
   summary: StatusSummary;
   presets: PresetList | null;
   roblox: RobloxCustomization | null;
   robloxFontReady: boolean;
   recent: RecentGames | null;
   refreshingGames: boolean;
   accent: string;
   logo: string | null;
   hideAfterPlay: boolean;
   showOnDiscord: boolean;
   onRefresh: () => Promise<void>;
   onRefreshGames: () => void;
   onOpen: (page: PageId) => void;
}

// The button that started the current attempt, which shows its progress.
type Action = "open" | "game" | "server" | "jump" | "show" | "restart" | "quit" | "check";

function logoMoodFor(isWorking: boolean, hasFailure: boolean, isPlaying: boolean): LogoMood {
   if (isWorking) {
      return "working";
   }

   if (hasFailure) {
      return "failed";
   }

   return isPlaying ? "playing" : "idle";
}

function loadoutItems(presets: PresetList | null, roblox: RobloxCustomization | null, robloxFontReady: boolean): LoadoutItem[] {
   const preset = presets?.presets.find((candidate) => candidate.active) ?? null;
   const pack = cursorPack(roblox?.cursor ?? null);
   const fontName = roblox?.font ? fontDisplayName(roblox.font) : null;
   const modsOn = roblox?.mods.filter((mod) => mod.enabled) ?? [];
   let modsLabel = "No mods";

   if (modsOn.length === 1) {
      modsLabel = modsOn[0].name;
   } else if (modsOn.length > 1) {
      modsLabel = `${modsOn.length} mods`;
   }

   return [
      { page: "presets", icon: PAGE_ICONS.presets, label: preset?.name ?? "Default graphics", isCustom: preset !== null },
      { page: "cursor", icon: PAGE_ICONS.cursor, label: pack?.name ?? "Default cursor", isCustom: pack !== null },
      {
         page: "font",
         icon: PAGE_ICONS.font,
         label: fontName ?? "Default font",
         isCustom: fontName !== null,
         labelFont: fontName !== null && robloxFontReady ? ROBLOX_FONT_FAMILY : undefined,
      },
      { page: "mods", icon: PAGE_ICONS.mods, label: modsLabel, isCustom: modsOn.length > 0 },
   ];
}

export default function HomePage(props: HomePageProps) {
   const {
      overview,
      session,
      summary,
      presets,
      roblox,
      robloxFontReady,
      recent,
      refreshingGames,
      accent,
      logo,
      hideAfterPlay,
      showOnDiscord,
      onRefresh,
      onRefreshGames,
      onOpen,
   } = props;
   const [actionError, setActionError] = useState<string | null>(null);
   const [working, setWorking] = useState<Action | null>(null);
   const [pressed, setPressed] = useState<Action | null>(null);
   const [isPointerOnOpen, setPointerOnOpen] = useState(false);
   const failure = visibleFailure(overview, session);
   const persistenceLost = failure === null && needsSetUpAgain(overview, session);
   const catalog = useEffectCatalog(presets);
   // Home has room for one of the two: while the preset needs a pack, its card stands where
   // the recent games are, which come back once the pack is in.
   const needsPack = presetNeed(catalog, presets, "active") !== null;

   const busy = isBusy(session);
   const robloxOpen = overview?.robloxRunning === true || session.phase === "running";
   const isRunnable = overview?.roblox != null && overview.runtime.available && overview.runtimeFitsRoblox;
   const canPlay = !busy && isRunnable && !robloxOpen && working === null;
   const isPlaying = session.phase === "running" && session.hooked;
   const games = recent?.games ?? [];
   const lastGame = games[0] ?? null;
   const lastServer = lastGame ? joinServer(lastGame) : null;
   // Disabled buttons get no pointer events, so a hover only counts while Open Roblox can be pressed.
   const openHovered = isPointerOnOpen && canPlay;
   const logoMood = logoMoodFor(busy, failure !== null, isPlaying);
   const greetingSubtitle = isPlaying ? `Roblox is running. Press ${OVERLAY_KEY} in game for your effects.` : summary.subtitle;

   async function attempt(action: Action, work: () => Promise<void>) {
      setActionError(null);
      setWorking(action);
      setPressed(action);

      try {
         await work();
      } catch (error) {
         setActionError(String(error));
      } finally {
         setWorking(null);
      }
   }

   // Spins while its own work runs, or while the Play it started is under way.
   function isSpinning(action: Action): boolean {
      return working === action || (busy && pressed === action);
   }

   function playTo(action: Action, join?: Join) {
      void attempt(action, () => play(hideAfterPlay, showOnDiscord, join));
   }

   async function checkAgain() {
      await dismissFailure();
      await onRefresh();
   }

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
            await setAsideRobloxChanges();
            await checkAgain();
            return;
      }
   }

   function quietButton(action: Action, icon: ReactNode, label: string, disabled: boolean, onPress: () => void) {
      return (
         <button type="button" className="button-raised-quiet" disabled={disabled} onClick={onPress}>
            {isSpinning(action) ? <CircleNotch className="spin" size={18} weight="bold" aria-hidden /> : icon}
            {label}
         </button>
      );
   }

   const openRoblox = robloxOpen
      ? () => void attempt("show", showRoblox)
      : () => playTo("open");
   const isOpenStarting = busy && pressed === "open";

   let secondary: ReactNode = null;

   if (robloxOpen) {
      secondary = (
         <>
            {quietButton("restart", <ArrowClockwise size={18} weight="bold" aria-hidden />, "Restart", busy || working !== null, () =>
               void attempt("restart", () => restartRoblox(hideAfterPlay, showOnDiscord)),
            )}
            {quietButton("quit", <Power size={18} weight="bold" aria-hidden />, "Quit Roblox", busy || working !== null, () =>
               void attempt("quit", async () => {
                  await quitRoblox();
                  await checkAgain();
               }),
            )}
         </>
      );
   } else if (failure !== null) {
      secondary = quietButton("check", <ArrowClockwise size={18} weight="bold" aria-hidden />, "Check again", busy, () =>
         void attempt("check", checkAgain),
      );
   } else if (lastGame !== null) {
      secondary = (
         <>
            {quietButton("game", <Play size={18} weight="fill" aria-hidden />, "Join last game", !canPlay, () =>
               playTo("game", joinGame(lastGame)),
            )}
            {quietButton(
               "server",
               <ClockCounterClockwise size={18} weight="bold" aria-hidden />,
               "Rejoin last server",
               !canPlay || lastServer === null,
               () => playTo("server", lastServer ?? undefined),
            )}
         </>
      );
   }

   return (
      <div className="page page-home">
         <Greeting player={recent?.player ?? null} subtitle={greetingSubtitle} />

         <HeroCard
            game={lastGame}
            summary={summary}
            robloxOpen={robloxOpen}
            session={session}
            accent={accent}
            logo={logo}
            logoMood={logoMood}
            playHovered={openHovered}
            stagePaused={robloxOpen && !busy}
         >
            <Magnetic>
               <button
                  type="button"
                  className="button-raised"
                  data-tour="play"
                  disabled={robloxOpen ? working !== null : !canPlay}
                  onClick={openRoblox}
                  onPointerEnter={() => setPointerOnOpen(true)}
                  onPointerLeave={() => setPointerOnOpen(false)}
               >
                  <span className="button-raised-icon">
                     {isSpinning("open") || isSpinning("show") ? (
                        <CircleNotch className="spin" size={18} weight="bold" aria-hidden />
                     ) : (
                        <ArrowUpRight size={18} weight="bold" aria-hidden />
                     )}
                  </span>
                  {isOpenStarting ? "Starting" : "Open Roblox"}
               </button>
            </Magnetic>

            {secondary}
         </HeroCard>

         {actionError && <p className="action-error">{actionError}</p>}

         {failure && <FixCard copy={describeFailure(failure)} onAction={runFix} />}

         {failure === null && (
            <MissingEffectsCard presets={presets} catalog={catalog} scope="active" onInstalled={onRefresh} />
         )}

         {failure === null && !needsPack && (
            <JumpBackIn
               games={games.slice(1)}
               canJoin={canPlay}
               refreshing={refreshingGames}
               onJoin={(game: RecentGame) => playTo("jump", joinGame(game))}
               onRefresh={onRefreshGames}
            />
         )}

         {persistenceLost && <PersistenceNotice onChanged={onRefresh} />}

         {failure === null && !persistenceLost && (
            <Loadout items={loadoutItems(presets, roblox, robloxFontReady)} onOpen={onOpen} />
         )}
      </div>
   );
}
