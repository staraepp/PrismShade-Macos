import { convertFileSrc, invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import { open, save } from "@tauri-apps/plugin-dialog";

import type { Look } from "./settings";

// Mirrors src-tauri/src/session.rs and src-tauri/src/commands.rs.

export type Failure =
   | { kind: "robloxMissing"; searched: string[] }
   | { kind: "robloxRunning" }
   | { kind: "runtimeMissing"; path: string }
   | { kind: "runtimeStageFailed"; detail: string }
   | { kind: "loaderUnavailable"; detail: string }
   | { kind: "appManagementDenied"; app: string; output: string }
   | { kind: "robloxNotWritable"; app: string; output: string }
   | { kind: "prepareFailed"; output: string }
   | { kind: "prepareIncomplete"; detail: string }
   | { kind: "launchFailed"; detail: string }
   | { kind: "closedDuringStartup"; exit: string; runtimeLoaded: boolean; updated: boolean; logTail: string }
   | { kind: "runtimeNotLoaded"; pid: number; logTail: string }
   | { kind: "hookNotInstalled"; pid: number; banner: string }
   | { kind: "robloxModsFailed"; detail: string }
   | { kind: "robloxRestoreFailed"; detail: string }
   | { kind: "architectureMismatch"; app: string; roblox: string[]; runtime: string[] }
   | { kind: "updateFollowFailed"; detail: string }
   | { kind: "persistenceFailed"; output: string };

export type Session =
   | { phase: "idle" }
   | { phase: "checking" }
   | { phase: "preparing" }
   | { phase: "launching" }
   | { phase: "waitingForRuntime"; pid: number }
   | { phase: "updatingRoblox" }
   | { phase: "running"; pid: number; banner: string; hooked: boolean }
   | { phase: "failed"; failure: Failure };

export interface RobloxInstall {
   app: string;
   version: string | null;
   writable: boolean;
   // Mach-O architectures of RobloxPlayer, such as "arm64" or "x86_64".
   architectures: string[];
}

export interface RuntimeManifest {
   version: string;
   revision: string;
   profile: string;
   sha256: string;
}

// Whether a Roblox opened any other way loads PrismShade (ADR 0058).
export interface Persistence {
   // The loader can keep PrismShade in a Roblox opened any other way.
   supported: boolean;
   // The devs turned it on.
   wanted: boolean;
   // A Roblox opened any other way loads PrismShade right now. An update ends it.
   active: boolean;
   detail: string;
}

export interface Overview {
   launcherVersion: string;
   roblox: RobloxInstall | null;
   searched: string[];
   robloxRunning: boolean;
   preparation: { prepared: boolean; detail: string } | null;
   runtime: { available: boolean; path: string; manifest: RuntimeManifest | null; architectures: string[] };
   // False when Roblox has no architecture the runtime is built for.
   runtimeFitsRoblox: boolean;
   loader: string | null;
   globalLog: string;
   session: Session;
   // Whether this build carries the Discord application Rich Presence needs.
   discordAvailable: boolean;
   persistence: Persistence;
}

export interface Preset {
   name: string;
   path: string;
   effects: string[];
   // Effect files the preset turns on that aren't in any searched folder.
   missingEffects: string[];
   active: boolean;
   // When the file last changed, in milliseconds since 1970.
   modified: number;
}

export interface PresetList {
   folder: string;
   hasConfig: boolean;
   active: string;
   presets: Preset[];
}

export interface MacInfo {
   macosVersion: string | null;
   macosBuild: string | null;
   model: string | null;
   chip: string | null;
   memoryBytes: number | null;
   architecture: string;
}

// The newest Roblox session in the effects runtime's log.
export interface EffectsSession {
   pid: number | null;
   started: string | null;
   frame: string | null;
   rendering: string[];
   failed: string[];
   faults: string[];
   logTail: string;
   // False when the session outgrew what is read, so loads and faults from its
   // start may be missing.
   wholeSession: boolean;
}

// One Roblox session's log from the runtime (ADR 0059). Session logs outlive a restart.
export interface SessionJournal {
   file: string;
   started: string | null;
   // False when the runtime never wrote its end line: Roblox crashed, was force-quit or the Mac
   // restarted.
   endedCleanly: boolean;
   lastHeartbeat: string | null;
   banner: string | null;
   gpu: string | null;
   tail: string;
}

export interface Diagnostics {
   mac: MacInfo;
   lastBanner: string | null;
   // The GPU and process architecture the runtime logged when it hooked Roblox.
   lastGpu: string | null;
   // The last thing that stopped the YouTube background from working, if anything.
   youtubeProblem: string | null;
   globalLogTail: string;
   effects: EffectsSession | null;
   // The newest Roblox sessions, newest first.
   sessions: SessionJournal[];
}

// What the window shows behind the interface: Liquid Glass on macOS 26 and
// later, the frosted sidebar material before that.
export type Material = "liquidGlass" | "frosted" | "none";

// Game settings: Roblox client flags on its allowlist, and values for the
// settings Roblox's own menu saves (frame rate through reduced motion).
// null or false leaves Roblox's own choice.
export interface GameFlags {
   graphicsQuality: number | null;
   antiAliasing: number | null;
   textureQuality: number | null;
   fullResolution: boolean;
   graySky: boolean;
   simpleUnions: boolean;
   freezeLighting: boolean;
   frameRateCap: number | null;
   mouseSensitivity: number | null;
   masterVolume: number | null;
   performanceStats: boolean;
   reducedMotion: boolean;
   rayTracedReflections: boolean;
}

export interface RobloxMod {
   id: string;
   name: string;
   enabled: boolean;
   fileCount: number;
}

// The Roblox pages' saved choices. They reach Roblox at the next Play and come
// off when Roblox closes; inUse means the last Play's changes are still in.
export interface RobloxCustomization {
   cursor: string | null;
   font: string | null;
   flags: GameFlags;
   mods: RobloxMod[];
   inUse: boolean;
}

export type AssetKind = "background" | "logo" | "font" | "cursor";

export const LOOK_EXTENSION = "prismshade-look";

// The background video file as the launcher keeps it.
export interface VideoFile {
   path: string;
   // When it was copied in, so a replacement loads again.
   modified: number;
}

// What WebKit plays on every Mac the launcher supports.
export const VIDEO_EXTENSIONS = ["mp4", "m4v", "mov", "webm"];

// A YouTube video as YouTube described it when its link was pasted.
export interface YoutubeVideo {
   id: string;
   // Where it starts, in seconds, from the link's t= or start=.
   start: number;
   title: string;
}

// What the YouTube player under the window should show.
export interface YoutubePlayerState {
   id: string;
   start: number;
   playing: boolean;
   sound: boolean;
}

export function youtubeThumbnail(id: string): string {
   return `https://i.ytimg.com/vi/${id}/mqdefault.jpg`;
}

// A look as its file carried it, and the pictures it brought, already stored.
export interface OpenedLook {
   look: Record<string, unknown>;
   assets: Partial<Record<AssetKind, string>>;
}

export type Link =
   | "robloxDownload"
   | "appManagementSettings"
   | "globalLog"
   | "sessionLog"
   | "sessionLogs"
   | "presetsFolder"
   | "shadersFolder"
   | "reshadeWebsite"
   | "discordInvite"
   | "modsFolder"
   | "recordingsFolder";

export function getOverview(): Promise<Overview> {
   return invoke<Overview>("get_overview");
}

// Where a Play goes. Without one Roblox opens its home page.
export interface Join {
   placeId: number;
   // A server of that place; without one Roblox picks a server.
   jobId?: string;
}

export interface Player {
   userId: number;
   name: string;
   displayName: string;
   avatarUrl: string | null;
}

// A game played on this Mac. The fields after `lastPlayed` come from Roblox's
// web APIs and are null when a lookup failed.
export interface RecentGame {
   universeId: number | null;
   // The place and server of the latest visit.
   placeId: number;
   jobId: string;
   // Seconds since 1970.
   lastPlayed: number;
   name: string | null;
   rootPlaceId: number | null;
   playing: number | null;
   iconUrl: string | null;
   artUrl: string | null;
}

export interface RecentGames {
   // Newest first.
   games: RecentGame[];
   player: Player | null;
}

export function play(hideAfterLaunch: boolean, showOnDiscord: boolean, join?: Join): Promise<void> {
   return invoke("play", { hideAfterLaunch, showOnDiscord, join: join ?? null });
}

export function restartRoblox(hideAfterLaunch: boolean, showOnDiscord: boolean): Promise<void> {
   return invoke("restart_roblox", { hideAfterLaunch, showOnDiscord });
}

// Changes Roblox's own files, so it rejects with a Failure, not a message, while Roblox is open.
export function setPersistentMode(enabled: boolean): Promise<Persistence> {
   return invoke("set_persistent_mode", { enabled });
}

export function showRoblox(): Promise<void> {
   return invoke("show_roblox");
}

// A preset chosen for a game (ADR 0065). The game is its universe; the place stands in when the
// universe is not known.
export interface GameLook {
   universeId: number | null;
   placeId: number;
   preset: string;
}

export interface GameLooks {
   looks: GameLook[];
}

export function getGameLooks(): Promise<GameLooks> {
   return invoke("get_game_looks");
}

// Chooses a preset for a game, or forgets its look with null.
export function setGameLook(universeId: number | null, placeId: number, preset: string | null): Promise<GameLooks> {
   return invoke("set_game_look", { universeId, placeId, preset });
}

export function getRecentGames(): Promise<RecentGames> {
   return invoke<RecentGames>("get_recent_games");
}

export function dismissFailure(): Promise<void> {
   return invoke("dismiss_failure");
}

export function setAsideRobloxChanges(): Promise<void> {
   return invoke("set_aside_roblox_changes");
}

export function quitRoblox(): Promise<void> {
   return invoke("quit_roblox");
}

export function openLink(link: Link): Promise<void> {
   return invoke("open_link", { link });
}

export function listPresets(): Promise<PresetList> {
   return invoke<PresetList>("list_presets");
}

export function choosePreset(path: string): Promise<void> {
   return invoke("use_preset", { path });
}

// Copies a ReShade preset into the presets folder and returns the copy's path.
export function addPreset(path: string): Promise<string> {
   return invoke<string>("add_preset", { path });
}

// A pack imported into the Shaders folder; folders placed by hand aren't listed.
export interface ImportedPack {
   folder: string;
   // Where it came from, such as "github.com/owner/repo".
   label: string;
   url: string | null;
   // Seconds since 1970.
   importedAt: number;
   effects: number;
}

export interface ImportedEffects {
   folder: string;
   effects: number;
   // An earlier import of the same source was replaced.
   updated: boolean;
}

export function listEffectPacks(): Promise<ImportedPack[]> {
   return invoke<ImportedPack[]>("list_effect_packs");
}

export function importEffectsFromLink(link: string): Promise<ImportedEffects> {
   return invoke<ImportedEffects>("import_effects_from_link", { link });
}

// .fx and .fxh files, one .zip, or one folder.
export function importEffectsFromFiles(paths: string[]): Promise<ImportedEffects> {
   return invoke<ImportedEffects>("import_effects_from_files", { paths });
}

export function removeEffectPack(folder: string): Promise<void> {
   return invoke("remove_effect_pack", { folder });
}

// "missing": none of its effects are in the Shaders folder; "partial": some are;
// "changed": all are, and a copy differs from the author's release; "ready": all
// are, as released.
export type CatalogPackState = "missing" | "partial" | "changed" | "ready";

// An effect pack PrismShade gets from its author's GitHub in one click.
export interface CatalogPack {
   id: string;
   name: string;
   author: string;
   summary: string;
   licence: string;
   sourceUrl: string;
   // The .fx files it brings, as presets name them.
   effects: string[];
   state: CatalogPackState;
   // File names found nowhere in the Shaders folder.
   missingFiles: string[];
   // Copies that differ from the release, as paths inside the Shaders folder.
   changedFiles: string[];
}

export function listEffectCatalog(): Promise<CatalogPack[]> {
   return invoke<CatalogPack[]>("list_effect_catalog");
}

// Installs a catalog pack, or puts it back as released; an edited copy is kept in the backups first.
export function installCatalogPack(id: string): Promise<ImportedEffects> {
   return invoke<ImportedEffects>("install_catalog_pack", { id });
}

export function openEffectSource(id: string): Promise<void> {
   return invoke("open_effect_source", { id });
}

export function getDiagnostics(): Promise<Diagnostics> {
   return invoke<Diagnostics>("get_diagnostics");
}

// The same text with what identifies the person at this Mac taken out, for text that is copied
// or shared.
export function cleanText(text: string): Promise<string> {
   return invoke<string>("clean_text", { text });
}

export function copyText(text: string): Promise<void> {
   return invoke("copy_text", { text });
}

export function quitLauncher(): Promise<void> {
   return invoke("quit_launcher");
}

export function windowMaterial(): Promise<Material> {
   return invoke<Material>("window_material");
}

export function isIntelMac(): Promise<boolean> {
   return invoke<boolean>("is_intel_mac");
}

export function getRobloxCustomization(): Promise<RobloxCustomization> {
   return invoke<RobloxCustomization>("get_roblox_customization");
}

export function setRobloxCursor(cursor: string | null): Promise<void> {
   return invoke("set_roblox_cursor", { cursor });
}

export function setRobloxFont(path: string | null): Promise<void> {
   return invoke("set_roblox_font", { path });
}

export function readRobloxFont(): Promise<string | null> {
   return invoke<string | null>("read_roblox_font");
}

export function setGameFlags(flags: GameFlags): Promise<void> {
   return invoke("set_game_flags", { flags });
}

export function addRobloxMod(path: string): Promise<void> {
   return invoke("add_roblox_mod", { path });
}

export function setRobloxModEnabled(id: string, enabled: boolean): Promise<void> {
   return invoke("set_roblox_mod_enabled", { id, enabled });
}

export function removeRobloxMod(id: string): Promise<void> {
   return invoke("remove_roblox_mod", { id });
}

export function importLauncherAsset(kind: AssetKind, path: string): Promise<string> {
   return invoke<string>("import_launcher_asset", { kind, path });
}

export function readLauncherAsset(kind: AssetKind): Promise<string | null> {
   return invoke<string | null>("read_launcher_asset", { kind });
}

export function clearLauncherAsset(kind: AssetKind): Promise<void> {
   return invoke("clear_launcher_asset", { kind });
}

export function importBackgroundVideo(path: string): Promise<VideoFile> {
   return invoke<VideoFile>("import_background_video", { path });
}

export function readBackgroundVideo(): Promise<VideoFile | null> {
   return invoke<VideoFile | null>("background_video");
}

// Checks a pasted link with YouTube, which says whether the video exists and
// may play outside YouTube.
export function lookUpYoutubeVideo(link: string): Promise<YoutubeVideo> {
   return invoke<YoutubeVideo>("look_up_youtube_video", { link });
}

export function setYoutubeBackground(state: YoutubePlayerState | null): Promise<void> {
   return invoke("set_youtube_background", { state });
}

// Why the YouTube background isn't playing, in words, or null while it is or
// when nothing is known.
export function youtubePlayerProblem(): Promise<string | null> {
   return invoke<string | null>("youtube_player_problem");
}

// Zips the session log, the global log with a snapshot of this Mac and the report, and recent Roblox
// logs and crash and panic reports into the file chosen in the Save panel. Nothing that identifies
// the person is kept: their name, home folder, host name, email and network addresses, Roblox
// account and login tickets and tokens are removed.
export function saveDiagnosticBundle(destination: string, report: string): Promise<void> {
   return invoke("save_diagnostic_bundle", { destination, report });
}

// The asset protocol ignores the query, which only makes a replaced video load again.
export function videoFileUrl(video: VideoFile): string {
   return `${convertFileSrc(video.path)}?v=${video.modified}`;
}

export async function chooseFile(title: string, extensions: string[], defaultPath?: string): Promise<string | null> {
   const picked = await open({ title, defaultPath, multiple: false, filters: [{ name: title, extensions }] });

   return typeof picked === "string" ? picked : null;
}

export async function chooseSaveFile(title: string, defaultPath: string, extensions: string[]): Promise<string | null> {
   const picked = await save({ title, defaultPath, filters: [{ name: title, extensions }] });

   return picked ?? null;
}

export function exportLook(path: string, look: Look): Promise<void> {
   return invoke("export_look", { path, look });
}

export function openLook(path: string): Promise<OpenedLook> {
   return invoke<OpenedLook>("open_look", { path });
}

export async function chooseEffectFiles(): Promise<string[]> {
   const picked = await open({
      title: "Choose effects",
      multiple: true,
      filters: [{ name: "Effects", extensions: ["fx", "fxh", "zip"] }],
   });

   if (Array.isArray(picked)) {
      return picked;
   }

   return typeof picked === "string" ? [picked] : [];
}

export async function chooseFolder(title: string): Promise<string | null> {
   const picked = await open({ title, directory: true, multiple: false });

   return typeof picked === "string" ? picked : null;
}

export function onSession(handler: (session: Session) => void): Promise<UnlistenFn> {
   return listen<Session>("session", (event) => handler(event.payload));
}

export type ClipState = "complete" | "failed" | "recording" | "interrupted";

// "none": game sound was not asked for; "pending": asked for, none written yet;
// "partial": it stopped early, and what came before plays.
export type ClipSound = "none" | "recorded" | "pending" | "partial" | "missing";

export interface ClipGame {
   placeId: number;
   universeId: number | null;
   name: string | null;
}

export interface Clip {
   // The clip folder's name, which the other clip commands take.
   id: string;
   // When the recording started, in seconds since 1970.
   started: number;
   durationMs: number;
   frames: number;
   width: number;
   height: number;
   frameRateCap: number;
   sizeBytes: number;
   state: ClipState;
   stopReason: string;
   sound: ClipSound;
   // Why partial sound stopped; empty otherwise.
   soundProblem: string;
   game: ClipGame | null;
}

export interface ClipLibrary {
   folder: string;
   // Newest first.
   clips: Clip[];
   rendererAvailable: boolean;
}

export function listClips(): Promise<ClipLibrary> {
   return invoke<ClipLibrary>("list_clips");
}

// Asks Roblox for the names of games clips were recorded in and keeps them with the clips.
export function nameClipGames(): Promise<void> {
   return invoke<void>("name_clip_games");
}

// A data URL of one recorded frame, made once and cached.
export function clipPoster(id: string): Promise<string> {
   return invoke<string>("clip_poster", { id });
}

// A recording as the editor's preview sees it.
export interface ClipTimeline {
   frames: number;
   width: number;
   height: number;
   // Each recorded frame's time in milliseconds from the first.
   times: number[];
   // Numbers each opening; closing names the one it closes.
   session: number;
   // The clip keeps a look of its own from an earlier edit.
   savedLook: boolean;
}

// Opens clip `id` in the editor's preview; one clip is open at a time.
export function openClipPreview(id: string): Promise<ClipTimeline> {
   return invoke<ClipTimeline>("open_clip_preview", { id });
}

// How far the look has come on a frame.
export interface LookProgress {
   // False while effects compile or wait to draw their first frame; the frame
   // comes back without them meanwhile.
   ready: boolean;
   // Effect files the look turns on that did not build.
   failed: string[];
   // Why effects that built did not draw, or the GPU fault that stopped them.
   notice: string | null;
}

export interface PreviewFrame {
   // A JPEG data URL.
   picture: string;
   // The same frame as recorded, when it was asked for beside the look.
   before: string | null;
   look: LookProgress | null;
}

// Frame `index` of the open clip, at most `height` rows: through the look with
// `look`, and with the frame as recorded too with `before`.
export function clipPreviewFrame(index: number, height: number, look: boolean, before: boolean): Promise<PreviewFrame> {
   return invoke<PreviewFrame>("clip_preview_frame", { index, height, look, before });
}

// Puts the preview's frames through the preset at `preset`, or none.
export function setClipLook(preset: string | null): Promise<void> {
   return invoke("set_clip_look", { preset });
}

// Puts the preview's frames through the look the clip keeps.
export function applySavedClipLook(): Promise<void> {
   return invoke("use_saved_clip_look");
}

export type LookControl = "slider" | "number" | "list" | "checkbox" | "switch-list" | "color";

// One setting of an effect, with what the editor needs to draw it, as the
// overlay's simple view draws it.
export interface LookSetting {
   variable: number;
   name: string;
   label: string;
   tooltip: string;
   // Text the effect shows above the setting.
   text: string;
   category: string;
   // A switch that shows or hides the rest of its category.
   categoryToggle: boolean;
   categoryClosed: boolean;
   units: string;
   type: "float" | "int" | "uint" | "bool";
   control: LookControl;
   value: number[];
   default: number[];
   editable: boolean;
   resettable: boolean;
   min: number | null;
   max: number | null;
   step: number | null;
   items: string[];
}

// A technique the look uses. Its effect's settings come with the first of its
// techniques only.
export interface LookEffect {
   technique: number;
   label: string;
   tooltip: string;
   // The effect file, such as "Vibrance.fx".
   file: string;
   effect: number;
   enabled: boolean;
   status: "ready" | "loading" | "failed";
   // Why the effect failed to load.
   problem: string | null;
   settings: LookSetting[] | null;
}

export function clipLookSettings(): Promise<LookEffect[]> {
   return invoke<LookEffect[]>("clip_look_settings");
}

// A technique of an installed effect, as the "Add an effect" picker lists it.
export interface CatalogTechnique {
   technique: number;
   label: string;
   enabled: boolean;
   // Why the technique can't be turned on, or empty.
   blocked: string;
}

// An installed effect, loaded or not. "skipped" means not loaded yet: the renderer loads
// only the look's effects until one is added.
export interface CatalogEffect {
   effect: number;
   file: string;
   status: "ready" | "loading" | "failed" | "skipped";
   problem: string | null;
   techniques: CatalogTechnique[];
}

export function clipLookCatalog(): Promise<CatalogEffect[]> {
   return invoke<CatalogEffect[]>("clip_look_catalog");
}

// Turns on installed effect `effect` in the look, loading it first if needed; its
// techniques join the look's list once it has loaded.
export function addClipEffect(effect: number): Promise<void> {
   return invoke("add_clip_effect", { effect });
}

// Gives the clip an empty look of its own and puts the frames through it.
export function startEmptyClipLook(): Promise<void> {
   return invoke("start_empty_clip_look");
}

export function setClipTechnique(technique: number, enabled: boolean): Promise<void> {
   return invoke("set_clip_technique", { technique, enabled });
}

// Sets a setting of the look's `effect`, or resets it without `value`; without
// `variable`, the whole effect.
export function changeClipSetting(effect: number, variable: number | null, value: number[] | null): Promise<void> {
   return invoke("change_clip_setting", { effect, variable, value });
}

// Keeps the look, with its changes, in the open clip.
export function saveClipLook(): Promise<void> {
   return invoke("save_clip_look");
}

// Removes the look the open clip keeps.
export function forgetClipLook(): Promise<void> {
   return invoke("forget_clip_look");
}

// Writes the look as a new preset called `name` beside the active one and
// returns its path.
export function saveClipLookAsPreset(name: string): Promise<string> {
   return invoke<string>("save_clip_look_as_preset", { name });
}

export type ExportCodec = "h264" | "hevc";

// What the editor asks of an export; the clip and its look are the preview's.
export interface ExportChoice {
   // The clip's name in the editor, which names the video.
   title: string;
   // The first and last recorded frames kept, both included.
   first: number;
   last: number;
   // Rows, when fewer than the recording's; null keeps them.
   height: number | null;
   // Frames a second, when not the recording's cap.
   fps: number | null;
   codec: ExportCodec;
   sound: boolean;
}

export type ExportProgress =
   | { phase: "preparing" }
   | { phase: "writing"; written: number; frames: number }
   | { phase: "done"; seconds: number; notes: string[] }
   | { phase: "failed"; reason: string }
   | { phase: "cancelled" };

export interface ExportUpdate {
   id: number;
   // The recording's folder name, as clips are named.
   clip: string;
   video: string;
   progress: ExportProgress;
}

// Starts exporting the open clip into ~/Movies/PrismShade/Exports; its steps
// arrive through onClipExport.
export function startClipExport(choice: ExportChoice): Promise<ExportUpdate> {
   return invoke<ExportUpdate>("start_clip_export", { choice });
}

// Stops export `id`, which removes what it wrote.
export function cancelClipExport(id: number): Promise<void> {
   return invoke("cancel_clip_export", { id });
}

// The newest export's last update, running or ended, if any.
export function clipExportStatus(): Promise<ExportUpdate | null> {
   return invoke<ExportUpdate | null>("clip_export_status");
}

export function onClipExport(handler: (update: ExportUpdate) => void): Promise<UnlistenFn> {
   return listen<ExportUpdate>("clip-export", (event) => handler(event.payload));
}

// Shows an export in the Finder with `reveal`, or opens it.
export function showExport(video: string, reveal: boolean): Promise<void> {
   return invoke("show_export", { video, reveal });
}

// Closes the preview `session` opened, unless a newer opening replaced it.
export function closeClipPreview(session: number): Promise<void> {
   return invoke("close_clip_preview", { session });
}

export function revealClip(id: string): Promise<void> {
   return invoke("reveal_clip", { id });
}

export function trashClip(id: string): Promise<void> {
   return invoke("trash_clip", { id });
}

// Called when a clip starts or stops recording.
export function onClipsChanged(handler: () => void): Promise<UnlistenFn> {
   return listen("clips-changed", () => handler());
}
