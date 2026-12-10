import { mockIPC, mockWindows } from "@tauri-apps/api/mocks";

import type { AppInfo, Candidate, GameCard, GameReport, GamePrepare, GameRun, InstallStatus, Settings } from "./api";

function icon(background: string, accent: string, glyph: string): string {
   const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="256" height="256" viewBox="0 0 256 256">
      <rect width="256" height="256" rx="56" fill="${background}"/>
      <circle cx="128" cy="128" r="74" fill="${accent}"/>
      <text x="128" y="156" font-size="96" font-family="Helvetica" font-weight="700" text-anchor="middle" fill="${background}">${glyph}</text>
   </svg>`;

   return `data:image/svg+xml;utf8,${encodeURIComponent(svg)}`;
}

const NOW = Math.floor(Date.now() / 1000);

function card(name: string, extra: Partial<GameCard>): GameCard {
   return {
      path: `/Applications/${name}.app`,
      name,
      icon: null,
      addedAt: NOW - 86_400 * 9,
      lastPlayed: null,
      favorite: false,
      handoffEnv: null,
      running: false,
      missing: false,
      ...extra,
   };
}

function seedGames(): GameCard[] {
   return [
      card("The Sims 4", {
         icon: icon("#2e8b57", "#9be15d", "S"),
         lastPlayed: NOW - 3600 * 5,
         favorite: true,
         handoffEnv: "EALaunchCode",
      }),
      card("Portal 2", { icon: icon("#1b3a5c", "#ff9a1f", "P"), lastPlayed: NOW - 86_400 * 3 }),
      card("Hades", { icon: icon("#5a1018", "#ffb347", "H"), lastPlayed: NOW - 60 * 12, running: true, favorite: true }),
      card("Civilization VI", { icon: icon("#1d2b53", "#e4c05a", "C"), lastPlayed: NOW - 86_400 * 20 }),
      card("Stray", { icon: icon("#3b2a57", "#ff7ac3", "S") }),
      card("Baldur's Gate 3", { icon: icon("#2b2118", "#c9a15a", "B") }),
      card("Old Demo", { missing: true }),
      card("Mac Native Racer", { icon: icon("#0f4c5c", "#6ee7d6", "R"), lastPlayed: NOW - 3600 * 30 }),
   ];
}

function report(game: GameCard): GameReport {
   const base: GameReport = {
      name: game.name,
      bundleId: "com.example.game",
      bundlePath: game.path,
      executable: `${game.path}/Contents/MacOS/${game.name}`,
      architectures: ["arm64"],
      signature: { kind: "developerId", hardenedRuntime: true, teamIdentifier: "ABCDE12345", authority: "Developer ID" },
      clues: { graphics: ["metal"], engines: ["Unity"], antiCheat: [], stores: [] },
      verdict: "caution",
      delivery: "resignThenInsert",
      requiresConfirmation: true,
      warnings: [
         {
            code: "hardened-runtime",
            severity: "caution",
            message: "The game uses the hardened runtime, which stops libraries being inserted. It has to be re-signed first.",
            requiresConfirmation: true,
         },
      ],
   };

   switch (game.name) {
      case "The Sims 4":
         return {
            ...base,
            signature: { kind: "adHoc", hardenedRuntime: false, teamIdentifier: null, authority: null },
            clues: { graphics: ["metal"], engines: [], antiCheat: [], stores: ["eaApp"] },
            verdict: "ready",
            delivery: "debuggerAttach",
            requiresConfirmation: false,
            warnings: [
               {
                  code: "store-handover",
                  severity: "info",
                  message: "The EA app starts the game with a launch code, so PrismShade attaches after the game opens.",
                  requiresConfirmation: false,
               },
            ],
         };
      case "Portal 2":
         return {
            ...base,
            clues: { graphics: ["openGl"], engines: ["Source"], antiCheat: [], stores: ["steam"] },
            verdict: "ready",
            delivery: "dyldInsert",
            requiresConfirmation: false,
            warnings: [],
         };
      case "Stray":
         return {
            ...base,
            signature: { kind: "macAppStore", hardenedRuntime: true, teamIdentifier: null, authority: null },
            verdict: "blocked",
            delivery: "unavailable",
            requiresConfirmation: false,
            warnings: [
               {
                  code: "mac-app-store",
                  severity: "blocked",
                  message: "Mac App Store apps are sandboxed and cannot be changed. PrismShade will not touch this game.",
                  requiresConfirmation: false,
               },
            ],
         };
      default:
         return base;
   }
}

const CANDIDATES: Candidate[] = [
   { path: "/Applications/Dave the Diver.app", name: "Dave the Diver", icon: icon("#0d3b66", "#f4d35e", "D") },
   { path: "/Users/Shared/Epic Games/Fortnite/Fortnite.app", name: "Fortnite", icon: icon("#2a1b6e", "#4bd1ff", "F") },
   { path: "/Applications/Dota 2.app", name: "Dota 2", icon: null },
];

const INSTALLER_SCENARIOS: Record<string, string | null> = {
   installer: null,
   "installer-update": "0.0.9",
   "installer-reinstall": "0.1.0",
};

export function installPreview(name: string) {
   const freshStart = name === "empty" || name === "onboarding";
   const installerVersion = INSTALLER_SCENARIOS[name];
   const isInstaller = name in INSTALLER_SCENARIOS;
   let games = freshStart || isInstaller ? [] : seedGames();
   let settings: Settings = {
      onboarded: name !== "onboarding" && !isInstaller,
      accent: "blue",
      tileSize: "medium",
      startPage: "library",
      showFeatured: true,
      showRunningDots: true,
      animatedBackground: true,
      watchdog: true,
      animations: "full",
      scanFolders: [],
   };
   const status: InstallStatus = {
      origin: isInstaller ? "diskImage" : "installed",
      version: "0.1.0",
      installedVersion: installerVersion ?? null,
      installPath: "/Applications/PrismShade Games.app",
   };
   const info: AppInfo = {
      version: "0.1.0",
      runtime: {
         available: name !== "noruntime",
         version: "0.1.0",
         revision: "4552edc",
         architectures: ["arm64", "x86_64"],
         staged: true,
      },
      dataFolder: "/Users/you/Library/Application Support/PrismShade Games",
      logFile: "/Users/you/Library/Logs/PrismShade/global.log",
      architecture: "aarch64",
      intelMac: new URLSearchParams(window.location.search).has("intel"),
   };

   mockWindows("main");

   // Icons in the preview are data URIs, which the asset protocol would otherwise rewrite.
   const internals = (window as unknown as { __TAURI_INTERNALS__: { convertFileSrc: (path: string) => string } })
      .__TAURI_INTERNALS__;
   internals.convertFileSrc = (path) => path;

   const find = (path: unknown) => games.find((game) => game.path === path);

   mockIPC(
      async (command, payload) => {
         const args = (payload ?? {}) as Record<string, unknown>;

         switch (command) {
            case "list_games":
               return games;
            case "scan_for_games":
               return CANDIDATES;
            case "add_games": {
               const paths = args.paths as string[];

               for (const path of paths) {
                  const known = CANDIDATES.find((candidate) => candidate.path === path);

                  games = [...games, card(known?.name ?? "Chosen Game", { path, icon: known?.icon ?? null })];
               }

               return null;
            }
            case "remove_game":
               games = games.filter((game) => game.path !== args.path);
               return null;
            case "set_game_favorite":
               games = games.map((game) => (game.path === args.path ? { ...game, favorite: args.favorite as boolean } : game));
               return null;
            case "set_game_handoff":
               games = games.map((game) => (game.path === args.path ? { ...game, handoffEnv: args.handoffEnv as string | null } : game));
               return null;
            case "game_session": {
               const game = find(args.path);

               if (game === undefined || game.name === "Stray") {
                  return null;
               }

               return {
                  file: "20261010T155709Z-Game-73212.log",
                  started: "2026-10-10T15:57:09Z",
                  endedCleanly: !game.running,
                  runtime: null,
                  profile: "generic process=Game depth=standard (not measured)",
                  gpu: "Apple M2 Pro",
                  drewAFrame: true,
                  presents: 63800,
                  gradedFrames: game.name === "Portal 2" ? 0 : 63790,
                  depthAttachment: game.name === "Portal 2" ? null : "fmt=252 1920x1018 samples=1 usage=0x5 load=2 store=1 clear=0.000",
                  depthResolve: null,
                  depthClears: "reversed(zero=90,one=0,other=0)",
                  gpuWatchdog: null,
                  bypassReasons: [{ reason: "enabled effects are still compiling or failed", count: 2 }],
               };
            }
            case "inspect_game": {
               const game = find(args.path);

               await new Promise((resolve) => setTimeout(resolve, 250));

               if (game === undefined) {
                  throw new Error("the game is not in the library");
               }

               return report(game);
            }
            case "prepare_game": {
               await new Promise((resolve) => setTimeout(resolve, 900));

               const prepared: GamePrepare = { success: true, needsConfirmation: false, output: "" };

               return prepared;
            }
            case "launch_game": {
               await new Promise((resolve) => setTimeout(resolve, 1600));

               const run: GameRun = {
                  started: true,
                  runtimeLoaded: true,
                  pid: 4242,
                  detail: "The runtime is loaded into the game.",
               };

               games = games.map((game) => (game.path === args.path ? { ...game, running: true, lastPlayed: NOW } : game));

               return run;
            }
            case "reveal_game":
               return null;
            case "open_community":
               return null;
            case "get_settings":
               return settings;
            case "save_settings": {
               settings = args.settings as Settings;
               return settings;
            }
            case "app_info":
               return info;
            case "open_place":
               return null;
            case "install_status":
               return status;
            case "install_app": {
               await new Promise((resolve) => setTimeout(resolve, 1800));

               return { path: status.installPath, runtimeVersion: "0.1.0" };
            }
            case "open_installed":
               window.location.search = "?preview=library";
               return null;
            case "plugin:dialog|open":
               return "/Applications/Chosen Game.app";
            default:
               throw new Error(`the preview has no command ${command}`);
         }
      },
      { shouldMockEvents: true },
   );
}
