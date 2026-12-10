import { convertFileSrc, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open } from "@tauri-apps/plugin-dialog";

export interface GameCard {
   path: string;
   name: string;
   icon: string | null;
   addedAt: number;
   lastPlayed: number | null;
   favorite: boolean;
   handoffEnv: string | null;
   running: boolean;
   missing: boolean;
}

export interface Candidate {
   path: string;
   name: string;
   icon: string | null;
}

export type SignatureKind = "adHoc" | "developerId" | "macAppStore" | "apple" | "other" | "unsigned";
export type GameVerdict = "ready" | "caution" | "blocked";
export type GameDelivery = "dyldInsert" | "debuggerAttach" | "resignThenInsert" | "resignThenAttach" | "unavailable";

export interface GameWarning {
   code: string;
   severity: "info" | "caution" | "blocked";
   message: string;
   requiresConfirmation: boolean;
}

export type GraphicsClue = "metal" | "openGl" | "moltenVk" | "translatedWindows";
export type StoreClue = "steam" | "eaApp" | "battleNet" | "epicOnlineServices";

export interface GameReport {
   name: string;
   bundleId: string | null;
   bundlePath: string;
   executable: string;
   architectures: string[];
   signature: {
      kind: SignatureKind;
      hardenedRuntime: boolean;
      teamIdentifier: string | null;
      authority: string | null;
   };
   clues: {
      graphics: GraphicsClue[];
      engines: string[];
      antiCheat: string[];
      stores: StoreClue[];
   };
   verdict: GameVerdict;
   delivery: GameDelivery;
   requiresConfirmation: boolean;
   warnings: GameWarning[];
}

export interface GamePrepare {
   success: boolean;
   needsConfirmation: boolean;
   output: string;
}

export interface GameRun {
   started: boolean;
   runtimeLoaded: boolean;
   pid: number | null;
   detail: string;
}

export function listGames(): Promise<GameCard[]> {
   return invoke<GameCard[]>("list_games");
}

export function scanForGames(): Promise<Candidate[]> {
   return invoke<Candidate[]>("scan_for_games");
}

export function addGames(paths: string[]): Promise<void> {
   return invoke("add_games", { paths });
}

export function removeGame(path: string): Promise<void> {
   return invoke("remove_game", { path });
}

export function setGameFavorite(path: string, favorite: boolean): Promise<void> {
   return invoke("set_game_favorite", { path, favorite });
}

export function setGameHandoff(path: string, handoffEnv: string | null): Promise<void> {
   return invoke("set_game_handoff", { path, handoffEnv });
}

// Reads a game's signature and bundle without starting it or changing anything.
export function inspectGame(path: string): Promise<GameReport> {
   return invoke<GameReport>("inspect_game", { path });
}

export interface BypassReason {
   reason: string;
   count: number;
}

// What the runtime wrote about the newest session of a game, from its journal.
export interface SessionSummary {
   file: string;
   started: string | null;
   endedCleanly: boolean;
   runtime: string | null;
   profile: string | null;
   gpu: string | null;
   drewAFrame: boolean;
   presents: number | null;
   gradedFrames: number | null;
   depthAttachment: string | null;
   depthResolve: string | null;
   depthClears: string | null;
   gpuWatchdog: string | null;
   bypassReasons: BypassReason[];
}

// The newest session journal of a game, or null when it has never run with PrismShade.
export function gameSession(path: string): Promise<SessionSummary | null> {
   return invoke<SessionSummary | null>("game_session", { path });
}

// Re-signs the game when its signature blocks loading. Nothing changes unless confirmedResign is true.
export function prepareGame(path: string, confirmedResign: boolean): Promise<GamePrepare> {
   return invoke<GamePrepare>("prepare_game", { path, confirmedResign });
}

// Starts the game with PrismShade's runtime and waits for the runtime's load banner.
export function launchGame(path: string): Promise<GameRun> {
   return invoke<GameRun>("launch_game", { path });
}

export function revealGame(path: string): Promise<void> {
   return invoke("reveal_game", { path });
}

export function openCommunity(): Promise<void> {
   return invoke("open_community");
}

export async function chooseGameApp(): Promise<string | null> {
   const picked = await open({
      title: "Choose a game",
      defaultPath: "/Applications",
      multiple: false,
      filters: [{ name: "Game", extensions: ["app"] }],
   });

   return typeof picked === "string" ? picked : null;
}

export type Accent = "blue" | "violet" | "teal" | "rose" | "amber";
export type TileSize = "small" | "medium" | "large";
export type Animations = "full" | "reduced";

export type StartPage = "library" | "lastGame";

export interface Settings {
   onboarded: boolean;
   accent: Accent;
   tileSize: TileSize;
   startPage: StartPage;
   showFeatured: boolean;
   showRunningDots: boolean;
   animatedBackground: boolean;
   animations: Animations;
   watchdog: boolean;
   scanFolders: string[];
}

export const WATCHDOG_EVENT = "prismshade:watchdog";

export interface WatchdogEvent {
   kind: "silent" | "quit";
   game: string;
   pid: number;
   message: string;
}

// Tells the interface what the watchdog did. Returns the function that stops listening.
export function onWatchdog(handler: (event: WatchdogEvent) => void): Promise<() => void> {
   return listen<WatchdogEvent>(WATCHDOG_EVENT, (event) => handler(event.payload));
}

export interface RuntimeSummary {
   available: boolean;
   version: string | null;
   revision: string | null;
   architectures: string[];
   staged: boolean;
}

export interface AppInfo {
   version: string;
   runtime: RuntimeSummary;
   dataFolder: string;
   logFile: string;
   architecture: string;
   intelMac: boolean;
}

export type Place = "data" | "log" | "runtime";
export type InstallOrigin = "diskImage" | "installed" | "elsewhere";

export interface InstallStatus {
   origin: InstallOrigin;
   version: string;
   installedVersion: string | null;
   installPath: string;
}

export interface Installed {
   path: string;
   runtimeVersion: string | null;
}

export const SETTINGS_CHANGED = "prismshade:settings-changed";

export function getSettings(): Promise<Settings> {
   return invoke<Settings>("get_settings");
}

// Returns what was stored, with missing or repeated folders dropped, and tells the rest of the app.
export async function saveSettings(settings: Settings): Promise<Settings> {
   const stored = await invoke<Settings>("save_settings", { settings });

   window.dispatchEvent(new CustomEvent<Settings>(SETTINGS_CHANGED, { detail: stored }));

   return stored;
}

export function appInfo(): Promise<AppInfo> {
   return invoke<AppInfo>("app_info");
}

export function openPlace(place: Place): Promise<void> {
   return invoke("open_place", { place });
}

export function installStatus(): Promise<InstallStatus> {
   return invoke<InstallStatus>("install_status");
}

// Copies this app to Applications and puts the runtime in place. Replaces an older install.
export function installApp(): Promise<Installed> {
   return invoke<Installed>("install_app");
}

// Opens the installed copy and quits this one.
export function openInstalled(): Promise<void> {
   return invoke("open_installed");
}

export async function chooseFolder(): Promise<string | null> {
   const picked = await open({ title: "Choose a folder to search for games", directory: true, multiple: false });

   return typeof picked === "string" ? picked : null;
}

export function iconUrl(icon: string | null): string | null {
   return icon === null ? null : convertFileSrc(icon);
}
