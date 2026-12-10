import { emit } from "@tauri-apps/api/event";
import { mockIPC, mockWindows } from "@tauri-apps/api/mocks";

import type {
   CatalogEffect,
   CatalogPack,
   CatalogPackState,
   Clip,
   ClipLibrary,
   Diagnostics,
   ExportChoice,
   ExportUpdate,
   Failure,
   GameFlags,
   GameLooks,
   ImportedPack,
   LookEffect,
   LookSetting,
   Overview,
   PresetList,
   RecentGame,
   RecentGames,
   RobloxCustomization,
   Session,
} from "./api";
import { CURSOR_PACKS } from "./cursors";
import { DEFAULT_FLAGS } from "./gameFlags";
import juaFont from "./assets/fonts/Jua-Latin.ttf";

// Development-only browser preview of every launcher state, without Tauri or
// Roblox. Run `npm run dev` and open http://localhost:1420/?preview=<name>,
// where <name> is a scenario below or a failure kind; "fresh" has no Roblox
// choices or clips yet, "norenderer" is a build without the clip renderer, "noquint" has
// presets that need qUINT, which isn't installed ("editedquint" has an edited copy of it), and
// "nomovies" has clips whose movies are gone, so the renderer opens them and shows no frame.
// Play walks through the launch phases. File pickers answer with made-up paths.
// A painted wallpaper and a CSS blur stand in for the native glass. Production
// builds never include this module.

const APP = "/Applications/Roblox.app";
const PID = 90239;
const BANNER = `PrismShade 0.1.0 revision=0371e2107c4a profile=strict loaded pid=${PID} loader=dyld-insert`;
const ROBLOX_OUTPUT =
   "==> Launching with DYLD_INSERT_LIBRARIES=/Users/you/Library/Application Support/PrismShade/Runtime/PrismShade.dylib\n" +
   "[FLog::Output] Settings Date header was Thu, 25 Sep 2026 19:55:57 GMT";

const FAILURES: Record<string, Failure> = {
   robloxMissing: { kind: "robloxMissing", searched: [APP, "/Users/you/Applications/Roblox.app"] },
   robloxRunning: { kind: "robloxRunning" },
   runtimeMissing: {
      kind: "runtimeMissing",
      path: "/Applications/PrismShade.app/Contents/Resources/runtime/PrismShade.dylib",
   },
   runtimeStageFailed: {
      kind: "runtimeStageFailed",
      detail: "/Users/you/Library/Application Support/PrismShade/Runtime/.PrismShade.dylib.partial: No space left on device",
   },
   loaderUnavailable: {
      kind: "loaderUnavailable",
      detail: "the loader could not be started: No such file or directory (os error 2)",
   },
   appManagementDenied: {
      kind: "appManagementDenied",
      app: APP,
      output: `==> Re-signing nested Mach-O (inside-out)\n    ${APP}/Contents/MacOS/libmimalloc.3.dylib\n${APP}/Contents/MacOS/libmimalloc.3.dylib: Operation not permitted`,
   },
   robloxNotWritable: {
      kind: "robloxNotWritable",
      app: APP,
      output: `mv: rename ${APP}/Contents/MacOS/ClientSettings: Permission denied`,
   },
   prepareFailed: {
      kind: "prepareFailed",
      output: `error: failed to sign nested binary ${APP}/Contents/MacOS/RobloxMenuBar.app/Contents/MacOS/RobloxMenuBar`,
   },
   prepareIncomplete: {
      kind: "prepareIncomplete",
      detail: "not prepared: RobloxPlayer carries its original hardened signature (client update?)",
   },
   launchFailed: { kind: "launchFailed", detail: "the loader could not be started: Resource temporarily unavailable" },
   closedDuringStartup: {
      kind: "closedDuringStartup",
      exit: "exit status: 0",
      runtimeLoaded: false,
      updated: true,
      logTail: ROBLOX_OUTPUT,
   },
   closedCrash: {
      kind: "closedDuringStartup",
      exit: "signal: 11 (SIGSEGV)",
      runtimeLoaded: true,
      updated: false,
      logTail: `${ROBLOX_OUTPUT}\n[PrismShade] ${BANNER}`,
   },
   runtimeNotLoaded: { kind: "runtimeNotLoaded", pid: PID, logTail: ROBLOX_OUTPUT },
   hookNotInstalled: { kind: "hookNotInstalled", pid: PID, banner: BANNER },
   architectureMismatch: { kind: "architectureMismatch", app: APP, roblox: ["x86_64"], runtime: ["arm64"] },
   robloxModsFailed: {
      kind: "robloxModsFailed",
      detail: "The password prompt was cancelled, so Roblox's settings file stayed as it was.",
   },
   updateFollowFailed: {
      kind: "updateFollowFailed",
      detail: "Roblox's updater was still running after 10 minutes.",
   },
   persistenceFailed: {
      kind: "persistenceFailed",
      output: "error: not enough room in the header for the load command: it needs 176 bytes and the file has 112",
   },
   robloxRestoreFailed: {
      kind: "robloxRestoreFailed",
      detail:
         "/Users/you/Library/Application Support/PrismShade/Roblox/Session/applied.json can't be understood: " +
         "EOF while parsing a value at line 12 column 0",
   },
};

const READY: Overview = {
   launcherVersion: "0.1.0",
   roblox: { app: APP, version: "0.740.0.7400927", writable: true, architectures: ["arm64"] },
   searched: [APP, "/Users/you/Applications/Roblox.app"],
   robloxRunning: false,
   preparation: { prepared: true, detail: "prepared: RobloxPlayer is ad-hoc signed without the hardened runtime" },
   runtime: {
      available: true,
      architectures: ["arm64"],
      path: "/Applications/PrismShade.app/Contents/Resources/runtime/PrismShade.dylib",
      manifest: {
         version: "0.1.0",
         revision: "0371e2107c4a",
         profile: "strict",
         sha256: "246ffc33818370e65152a5af9471ebfb7bf398902d178b2ff8f296cce09dea95",
      },
   },
   runtimeFitsRoblox: true,
   loader: "dyld-insert: re-signed client launched with DYLD_INSERT_LIBRARIES",
   globalLog: "/Users/you/Library/Logs/PrismShade/global.log",
   discordAvailable: true,
   persistence: { supported: true, wanted: false, active: false, detail: "persistent: off: RobloxPlayer does not load the runtime" },
   session: { phase: "idle" },
};

const PRESET_FOLDER = "/Users/you/Library/Application Support/PrismShade/reshade";

const PRESETS: PresetList = {
   folder: PRESET_FOLDER,
   hasConfig: true,
   active: `${PRESET_FOLDER}/Glossy.ini`,
   presets: [
      {
         name: "Glossy",
         path: `${PRESET_FOLDER}/Glossy.ini`,
         effects: ["qUINT_SSR", "MXAO", "Bloom", "LumaSharpen", "Deband", "Vibrance"],
         missingEffects: [],
         active: true,
         modified: 1_760_000_000_000,
      },
      {
         name: "Soft morning",
         path: `${PRESET_FOLDER}/Soft morning.ini`,
         effects: ["Tonemap", "Bloom", "Vibrance", "RimLight"],
         missingEffects: ["Zeal_RimLight (1).fx"],
         active: false,
         modified: 1_760_000_100_000,
      },
      {
         name: "Potato",
         path: `${PRESET_FOLDER}/Potato.ini`,
         effects: ["LumaSharpen"],
         missingEffects: [],
         active: false,
         modified: 1_760_000_200_000,
      },
      {
         name: "ReShadePreset",
         path: `${PRESET_FOLDER}/ReShadePreset.ini`,
         effects: [],
         missingEffects: [],
         active: false,
         modified: 1_760_000_300_000,
      },
   ],
};

const DIAGNOSTICS: Diagnostics = {
   mac: {
      macosVersion: "27.0",
      macosBuild: "26A428",
      model: "Mac14,12",
      chip: "Apple M2 Pro",
      memoryBytes: 17179869184,
      architecture: "aarch64",
   },
   lastBanner: BANNER,
   lastGpu: "GPU name=\"Apple M2 Pro\" apple_family=1 unified_memory=1 low_power=0 removable=0 process=arm64",
   youtubeProblem: null,
   globalLogTail:
      "2026-09-25T19:55:52Z launcher Play\n" +
      "2026-09-25T19:55:52Z launcher   Roblox 0.740.0.7400927 at /Applications/Roblox.app\n" +
      "2026-09-25T19:55:52Z launcher   runtime ~/Library/Application Support/PrismShade/Runtime/PrismShade.dylib\n" +
      "2026-09-25T19:55:52Z launcher   loader status: prepared\n" +
      `2026-09-25T19:55:53Z launcher Launch\n2026-09-25T19:55:53Z launcher   Roblox pid ${PID}`,
   effects: {
      pid: PID,
      started: "2026-09-25T14:55:54-0500",
      frame: "1920x1018 RGB10A2",
      rendering: ["MXAO@qUINT_mxao.fx", "SSR@qUINT_ssr.fx"],
      failed: [],
      faults: [],
      wholeSession: true,
      logTail:
         `START pid=${PID} process=RobloxPlayer time=2026-09-25T14:55:54-0500\n` +
         "PRECOMPILE 1920x1018 RGB10A2\n" +
         "FRAME 1920x1018 RGB10A2\n" +
         "RENDERING MXAO@qUINT_mxao.fx, SSR@qUINT_ssr.fx",
   },
   sessions: [
      {
         file: "20260925T195554Z-RobloxPlayer-4821.log",
         started: "2026-09-25T19:55:54Z",
         endedCleanly: false,
         lastHeartbeat:
            "HEARTBEAT utc=2026-09-25T20:41:09Z footprint=2210MiB peak=2290MiB available=310MiB compressed=2100MiB swap=3400MiB pressure=warn thermal=nominal presents=151220 gpu_allocated=1620MiB gpu_budget=12124MiB fx_effects=543 fx_compiling=0 fx_failed=2",
         banner: null,
         gpu: null,
         tail: "+ 2715.001 heartbeat  HEARTBEAT utc=2026-09-25T20:41:09Z footprint=2210MiB\n+ 2715.510 memory     MEMORY pressure=critical",
      },
   ],
};

// A session where effects went wrong, for ?preview=effectproblems.
const EFFECT_PROBLEMS: Diagnostics = {
   ...DIAGNOSTICS,
   effects: {
      ...DIAGNOSTICS.effects!,
      rendering: ["MXAO@qUINT_mxao.fx"],
      failed: ["Zeal_RimLight.fx", "qUINT_ssr.fx"],
      faults: ["Turned off qUINT_ssr.fx: the GPU faulted after its settings changed (timeout)."],
   },
};

const CUSTOMIZED: RobloxCustomization = {
   cursor: "plasma",
   font: null,
   flags: { ...DEFAULT_FLAGS, graphicsQuality: 21, antiAliasing: 4, fullResolution: true, frameRateCap: 120 },
   mods: [
      { id: "1758830000000", name: "Classic oof", enabled: true, fileCount: 1 },
      { id: "1758830000001", name: "Old sky", enabled: false, fileCount: 6 },
   ],
   inUse: false,
};

const UNTOUCHED: RobloxCustomization = {
   cursor: null,
   font: null,
   flags: DEFAULT_FLAGS,
   mods: [],
   inUse: false,
};

const PICKED_FILES: Record<string, string> = {
   "Choose a font": "/System/Library/Fonts/Supplemental/Jua.ttf",
   "Choose a mod folder": "/Users/you/Desktop/Retro textures",
   "Choose a background picture": "/Users/you/Pictures/Sunset.png",
   "Choose a background video": "/Users/you/Movies/Loop.mp4",
   "Choose a logo": "/Users/you/Pictures/Logo.png",
   "Choose a cursor picture": "/Users/you/Pictures/Cursor.png",
   "Open a look": "/Users/you/Downloads/Sunset.prismshade-look",
   "Choose a ReShade preset": "/Users/you/Downloads/Crisp Daylight.ini",
   "Choose effects": "/Users/you/Downloads/Glow.fx",
   "Choose an effect pack folder": "/Users/you/Downloads/CShade-main",
};

const DAY = 86_400;

// Packs imported earlier, for the Settings page.
function previewPacks(): ImportedPack[] {
   const now = Math.floor(Date.now() / 1000);

   return [
      {
         folder: "CShade",
         label: "github.com/Jakwired/CShade",
         url: "https://github.com/Jakwired/CShade",
         importedAt: now - 2 * DAY,
         effects: 38,
      },
      { folder: "My effects", label: "Files from this Mac", url: null, importedAt: now - 9 * DAY, effects: 2 },
   ];
}

const QUINT_EFFECTS = [
   "qUINT_bloom.fx",
   "qUINT_deband.fx",
   "qUINT_dof.fx",
   "qUINT_lightroom.fx",
   "qUINT_mxao.fx",
   "qUINT_sharp.fx",
   "qUINT_ssr.fx",
];

// The qUINT card in Settings, in the state the scenario puts it in.
function previewQuint(state: CatalogPackState): CatalogPack {
   return {
      id: "quint",
      name: "qUINT",
      author: "Marty McFly",
      summary: "SSR reflections, MXAO ambient occlusion, depth of field, bloom, sharpening and more.",
      licence:
         "Copyright Pascal Gilcher / Marty McFly, all rights reserved. The author lists qUINT in ReShade's installer, so PrismShade gets it the same way, from the author's page, and never changes or re-hosts it.",
      sourceUrl: "https://github.com/martymcmodding/qUINT",
      effects: QUINT_EFFECTS,
      state,
      missingFiles: state === "missing" ? [...QUINT_EFFECTS, "qUINT_common.fxh"] : [],
      changedFiles: state === "changed" ? ["qUINT/qUINT_sharp.fx"] : [],
   };
}

// Without qUINT, the preset in use names two of its effects the Shaders folder lacks.
function presetsNeeding(list: PresetList, quint: CatalogPackState): PresetList {
   if (quint !== "missing") {
      return list;
   }

   return {
      ...list,
      presets: list.presets.map((preset) =>
         preset.name === "Glossy" ? { ...preset, missingEffects: ["qUINT_ssr.fx", "qUINT_mxao.fx"] } : preset,
      ),
   };
}

// Made-up art in place of Roblox's game thumbnails and avatar pictures.
function paintedArt(width: number, height: number, from: string, to: string, shapes: string): string {
   return (
      "data:image/svg+xml;base64," +
      btoa(
         `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}">` +
            `<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="${from}"/>` +
            `<stop offset="1" stop-color="${to}"/></linearGradient></defs>` +
            `<rect width="${width}" height="${height}" fill="url(#g)"/>${shapes}</svg>`,
      )
   );
}

const TILES =
   '<rect x="300" y="40" width="190" height="170" rx="18" fill="#9b3bd6"/>' +
   '<rect x="510" y="40" width="220" height="250" rx="18" fill="#5fd46a"/>' +
   '<rect x="300" y="230" width="190" height="180" rx="18" fill="#e0584c"/>' +
   '<rect x="510" y="310" width="220" height="110" rx="18" fill="#e6a63a"/>' +
   '<rect x="90" y="60" width="190" height="330" rx="18" fill="#2a8fd6"/>';

function previewGame(
   index: number,
   name: string,
   hoursAgo: number,
   playing: number,
   colors: [string, string],
): RecentGame {
   const universeId = 9_000_000 + index;

   return {
      universeId,
      placeId: 7_000_000 + index,
      jobId: `8d27399f-dc4a-48fe-818f-73dc911fc3f${index}`,
      lastPlayed: Math.floor(Date.now() / 1000) - hoursAgo * 3600,
      name,
      rootPlaceId: 7_000_000 + index,
      playing,
      iconUrl: paintedArt(150, 150, colors[0], colors[1], '<circle cx="75" cy="80" r="34" fill="#ffffff" opacity="0.8"/>'),
      artUrl: paintedArt(768, 432, colors[0], colors[1], TILES),
   };
}

const RECENT: RecentGames = {
   games: [
      previewGame(1, "Catalog Avatar Creator", 11, 57_512, ["#1d2a3a", "#0e1118"]),
      previewGame(2, "Work at a Pizza Place", 26, 8_214, ["#e0763c", "#8a2d1c"]),
      previewGame(3, "Theme Park Tycoon 2", 50, 4_617, ["#3cb6e0", "#1c4d8a"]),
      previewGame(4, "Natural Disaster Survival", 120, 12_903, ["#6bbf59", "#23592a"]),
      previewGame(5, "Build A Boat For Treasure", 300, 23_004, ["#e0c23c", "#8a651c"]),
   ],
   player: {
      userId: 1,
      name: "mark",
      displayName: "mark",
      avatarUrl: paintedArt(150, 150, "#f2b37a", "#c7743a", '<circle cx="75" cy="62" r="30" fill="#fff3e0"/><rect x="35" y="98" width="80" height="60" rx="30" fill="#fff3e0"/>'),
   },
};

// A setting for the editor's preview, filled in from its kind.
function mockSetting(variable: number, label: string, changes: Partial<LookSetting>): LookSetting {
   const value = changes.value ?? [0.5];

   return {
      variable,
      name: label.replace(/\s+/g, ""),
      label,
      tooltip: "",
      text: "",
      category: "",
      categoryToggle: false,
      categoryClosed: false,
      units: "",
      type: "float",
      control: "slider",
      value,
      default: value,
      editable: true,
      resettable: true,
      min: 0,
      max: 1,
      step: 0.01,
      items: [],
      ...changes,
   };
}

// The effects each preset's look lists in the editor's preview, with a setting of every
// kind the editor draws.
// The installed effects the "Add an effect" picker lists in the preview.
const CATALOG: CatalogEffect[] = [
   { effect: 1, file: "qUINT_ssr.fx", status: "ready", problem: null, techniques: [{ technique: 1, label: "Screen-Space Reflections", enabled: false, blocked: "" }] },
   { effect: 2, file: "qUINT_mxao.fx", status: "ready", problem: null, techniques: [{ technique: 2, label: "MXAO", enabled: false, blocked: "" }] },
   { effect: 3, file: "Vibrance.fx", status: "ready", problem: null, techniques: [{ technique: 3, label: "Vibrance", enabled: false, blocked: "" }] },
   { effect: 4, file: "Zeal_RimLight.fx", status: "skipped", problem: null, techniques: [] },
   { effect: 5, file: "AdaptiveFog.fx", status: "skipped", problem: null, techniques: [] },
   { effect: 6, file: "BloomingHDR.fx", status: "skipped", problem: null, techniques: [] },
   { effect: 7, file: "Deband.fx", status: "skipped", problem: null, techniques: [] },
   { effect: 8, file: "DisplayDepth.fx", status: "skipped", problem: null, techniques: [] },
   { effect: 9, file: "SnowScape.fx", status: "ready", problem: null, techniques: [{ technique: 9, label: "OS_SnowScape", enabled: false, blocked: "crashes this Mac's GPU driver" }] },
   { effect: 10, file: "Broken.fx", status: "failed", problem: "Broken.fx(12, 3): error X3000: syntax error", techniques: [] },
];

function mockLookEffects(preset: string): LookEffect[] {
   const effect = (technique: number, label: string, file: string, changes: Partial<LookEffect>): LookEffect => ({
      technique,
      label,
      tooltip: "",
      file,
      effect: technique,
      enabled: true,
      status: "ready",
      problem: null,
      settings: [],
      ...changes,
   });
   const vibrance = effect(3, "Vibrance", "Vibrance.fx", {
      tooltip: "Saturates dull colours more than vivid ones.",
      settings: [
         mockSetting(0, "Vibrance", { value: [0.3], min: -1, max: 1, tooltip: "Negative values desaturate." }),
         mockSetting(1, "Balance", {
            value: [1, 1, 1],
            control: "slider",
            min: -10,
            max: 10,
            step: 0.1,
            tooltip: "How much each channel is saturated.",
         }),
      ],
   });
   const glossy = [
      effect(1, "Screen-Space Reflections", "qUINT_ssr.fx", {
         tooltip: "Reflections from what is on screen.",
         settings: [
            mockSetting(0, "Reflection intensity", { value: [0.8], category: "Reflections" }),
            mockSetting(1, "Surface roughness", { value: [0.25], category: "Reflections" }),
            mockSetting(2, "Fresnel", { value: [1], type: "bool", control: "checkbox", min: null, max: null, step: null, category: "Reflections" }),
            mockSetting(3, "Ray steps", { value: [24], type: "int", min: 8, max: 64, step: 1, category: "Quality", categoryClosed: true, units: " steps" }),
            mockSetting(4, "Filter", {
               value: [1],
               type: "int",
               control: "list",
               items: ["Off", "Soft", "Sharp"],
               min: null,
               max: null,
               step: 1,
               category: "Quality",
               categoryClosed: true,
            }),
         ],
      }),
      effect(2, "MXAO", "qUINT_mxao.fx", {
         status: "loading",
         settings: [
            mockSetting(0, "Show only AO", { value: [0], type: "bool", control: "checkbox", min: null, max: null, step: null, category: "Debug", categoryToggle: true }),
            mockSetting(1, "Intensity", { value: [1.4], max: 4, text: "Ambient occlusion darkens corners and contact points." }),
            mockSetting(2, "Radius", { value: [2.5], min: 0.5, max: 20, step: 0.1, units: " m" }),
         ],
      }),
      vibrance,
   ];
   const soft = [
      effect(4, "Tonemap", "Tonemap.fx", {
         settings: [
            mockSetting(0, "Exposure", { value: [0], min: -1, max: 1, step: 0.001 }),
            mockSetting(1, "Tint", { value: [1, 0.86, 0.72, 1], control: "color", min: null, max: null, step: null }),
            mockSetting(2, "Use bleach", { value: [0], type: "bool", control: "switch-list", min: null, max: null, step: null }),
         ],
      }),
      vibrance,
      effect(5, "Rim Light", "Zeal_RimLight.fx", {
         status: "failed",
         problem: "Zeal_RimLight.fx(42, 7): error X3004: undeclared identifier 'RimColour'",
         settings: null,
      }),
   ];
   const byPreset: Record<string, LookEffect[]> = { Glossy: glossy, "Soft morning": soft, Potato: [vibrance] };

   return structuredClone(byPreset[preset] ?? []);
}

// Stands in for each preset's look in the editor's preview, as a CSS filter.
const PREVIEW_GRADES: Record<string, string> = {
   Glossy: "saturate(1.6) contrast(1.18) brightness(1.05)",
   "Soft morning": "sepia(0.3) saturate(1.3) brightness(1.1) contrast(0.92)",
   Potato: "contrast(1.35) saturate(0.75)",
};

// A game scene for a clip's poster: sky, ground and blocks, drawn once per clip.
// With `frame`, a player crosses the scene, for the editor's preview, and with
// `grade`, a CSS filter stands in for a look.
function paintedFrame(
   sky: string,
   horizon: string,
   ground: string,
   seed: number,
   frame?: number,
   grade?: string,
): string {
   const canvas = document.createElement("canvas");
   canvas.width = 640;
   canvas.height = 360;

   const context = canvas.getContext("2d")!;
   const gradient = context.createLinearGradient(0, 0, 0, 240);
   gradient.addColorStop(0, sky);
   gradient.addColorStop(1, horizon);
   context.fillStyle = gradient;
   context.fillRect(0, 0, 640, 240);
   context.fillStyle = ground;
   context.fillRect(0, 232, 640, 128);

   for (let index = 0; index < 8; index++) {
      const x = (seed * 97 + index * 83) % 600;
      const height = 30 + ((seed * 53 + index * 71) % 140);
      const width = 34 + (index % 4) * 16;

      context.fillStyle = `rgba(20, 20, 30, ${0.18 + (index % 3) * 0.1})`;
      context.fillRect(x, 232 - height, width, height);
   }

   if (frame !== undefined) {
      const x = 20 + ((frame * 3) % 580);
      const hop = Math.abs(Math.sin(frame / 9)) * 18;

      context.fillStyle = "#e5483f";
      context.fillRect(x, 262 - hop, 26, 40);
      context.fillStyle = "#f6d2b0";
      context.fillRect(x + 4, 242 - hop, 18, 18);
   }

   if (grade === undefined) {
      return canvas.toDataURL("image/jpeg", 0.8);
   }

   const graded = document.createElement("canvas");
   graded.width = canvas.width;
   graded.height = canvas.height;

   const gradedContext = graded.getContext("2d")!;
   gradedContext.filter = grade;
   gradedContext.drawImage(canvas, 0, 0);

   return graded.toDataURL("image/jpeg", 0.8);
}

function previewClip(
   minutesAgo: number,
   seconds: number,
   game: string | null,
   gameIndex: number,
   changes: Partial<Clip>,
): Clip {
   const started = Math.floor(Date.now() / 1000) - minutesAgo * 60;
   const date = new Date(started * 1000);
   const pad = (value: number) => String(value).padStart(2, "0");
   const id =
      `Recording ${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} at ` +
      `${pad(date.getHours())}.${pad(date.getMinutes())}.${pad(date.getSeconds())}.prismclip`;

   return {
      id,
      started,
      durationMs: seconds * 1000,
      frames: seconds * 60,
      width: 1920,
      height: 1080,
      frameRateCap: 60,
      sizeBytes: seconds * 5_200_000,
      state: "complete",
      stopReason: "stopped from the overlay",
      sound: "recorded",
      soundProblem: "",
      game: game === null ? null : { placeId: 7_000_000 + gameIndex, universeId: 9_000_000 + gameIndex, name: game },
      ...changes,
   };
}

function previewClips(): Clip[] {
   return [
      previewClip(0.7, 0, "Natural Disaster Survival", 4, {
         state: "recording",
         sound: "pending",
         sizeBytes: 190_000_000,
      }),
      previewClip(18, 84, "Natural Disaster Survival", 4, {}),
      previewClip(26 * 60, 212, "Work at a Pizza Place", 2, {
         sound: "none",
         frameRateCap: 0,
         height: 1440,
         width: 2560,
      }),
      previewClip(3 * 24 * 60, 47, "Theme Park Tycoon 2", 3, { state: "interrupted", stopReason: "" }),
      previewClip(40 * 24 * 60, 9, null, 0, {
         state: "failed",
         stopReason: "the disk is full",
         sound: "missing",
         height: 720,
         width: 1280,
      }),
   ];
}

const CLIP_SCENES: [string, string, string][] = [
   ["#5aa0e6", "#cfe6f5", "#5d8f45"],
   ["#f0a35c", "#f7d9a8", "#8a5a3c"],
   ["#2b3a67", "#7a86b8", "#3b4d3a"],
   ["#7ecbd8", "#e8f4ef", "#c9b47a"],
];

// What "Open a look" finds in the preview: a light look with a picture.
const SHARED_LOOK = { theme: "light", accent: "#c98512", background: "image", logo: "default" };

const PICTURE =
   "data:image/svg+xml;base64," +
   btoa(
      '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">' +
         '<stop offset="0" stop-color="#ff9a62"/><stop offset="0.5" stop-color="#d4508f"/><stop offset="1" stop-color="#3b3fb6"/>' +
         '</linearGradient></defs><rect width="320" height="200" fill="url(#g)"/><circle cx="220" cy="120" r="46" fill="#ffd27a"/></svg>',
   );

// A few seconds of drifting colour, recorded in the browser, stand in for a
// picked background video.
let previewVideoUrl: Promise<string> | null = null;

function recordPreviewVideo(): Promise<string> {
   previewVideoUrl ??= new Promise((resolve) => {
      const canvas = document.createElement("canvas");
      canvas.width = 640;
      canvas.height = 360;
      const context = canvas.getContext("2d")!;
      const recorder = new MediaRecorder(canvas.captureStream(30), { mimeType: "video/webm" });
      const chunks: Blob[] = [];
      const start = performance.now();

      recorder.ondataavailable = (event) => chunks.push(event.data);
      recorder.onstop = () => resolve(URL.createObjectURL(new Blob(chunks, { type: "video/webm" })));

      const draw = (now: number) => {
         const seconds = (now - start) / 1000;
         const gradient = context.createLinearGradient(0, 0, 640, 360);
         gradient.addColorStop(0, `hsl(${(seconds * 50) % 360} 70% 42%)`);
         gradient.addColorStop(1, `hsl(${(seconds * 50 + 150) % 360} 70% 28%)`);
         context.fillStyle = gradient;
         context.fillRect(0, 0, 640, 360);

         for (let index = 0; index < 5; index++) {
            context.beginPath();
            context.arc(320 + Math.sin(seconds * 1.3 + index) * 250, 180 + Math.cos(seconds + index * 2) * 130, 36 + index * 12, 0, Math.PI * 2);
            context.fillStyle = `hsl(${(index * 70 + seconds * 40) % 360} 80% 62% / 0.55)`;
            context.fill();
         }

         if (now - start < 3000) {
            requestAnimationFrame(draw);
         } else {
            recorder.stop();
         }
      };

      recorder.start();
      requestAnimationFrame(draw);
   });

   return previewVideoUrl;
}

// The app's YouTube player is a native view under the page; the preview,
// served over http, can put YouTube's own player behind the page instead.
function showPreviewYoutube(state: { id: string; start: number; playing: boolean; sound: boolean } | null) {
   let frame = document.getElementById("preview-youtube") as HTMLIFrameElement | null;

   if (state === null) {
      frame?.remove();
      return;
   }

   const source = `https://www.youtube-nocookie.com/embed/${state.id}?autoplay=1&mute=1&controls=0&playsinline=1&enablejsapi=1&loop=1&playlist=${state.id}&start=${state.start}`;

   if (frame === null || frame.dataset.source !== source) {
      frame?.remove();
      frame = document.createElement("iframe");
      frame.id = "preview-youtube";
      frame.dataset.source = source;
      frame.src = source;
      frame.allow = "autoplay; encrypted-media";
      frame.style.cssText =
         "position:fixed;left:50%;top:50%;width:max(100vw,177.78vh);height:max(100vh,56.25vw);transform:translate(-50%,-50%);border:0;z-index:-1;pointer-events:none";
      document.body.prepend(frame);
   }

   const command = (func: string) => frame!.contentWindow?.postMessage(JSON.stringify({ event: "command", func, args: [] }), "*");

   command(state.playing ? "playVideo" : "pauseVideo");
   command(state.playing && state.sound ? "unMute" : "mute");
}

async function fontDataUrl(): Promise<string> {
   const bytes = new Uint8Array(await (await fetch(juaFont)).arrayBuffer());
   let binary = "";

   for (const byte of bytes) {
      binary += String.fromCharCode(byte);
   }

   return `data:font/ttf;base64,${btoa(binary)}`;
}

const PREVIEW_GLASS = `
html[data-material="frosted"][data-background="glass"] body {
   background: radial-gradient(circle at 20% 15%, #f2a65a, transparent 45%),
      radial-gradient(circle at 80% 30%, #5a7df2, transparent 50%),
      radial-gradient(circle at 50% 95%, #2bb5a0, transparent 55%), #1d2240;
}

html[data-material="frosted"][data-background="glass"] .app::before {
   content: "";
   position: fixed;
   inset: 0;
   background: rgba(28, 28, 34, 0.55);
   backdrop-filter: blur(60px) saturate(1.6);
}

html[data-theme="light"][data-material="frosted"][data-background="glass"] .app::before {
   background: rgba(246, 246, 250, 0.62);
}
`;

function scenario(name: string): Overview {
   const failure = FAILURES[name];

   switch (name) {
      case "missing":
         return { ...READY, roblox: null, preparation: null };
      case "open":
         return { ...READY, robloxRunning: true };
      case "unprepared":
         return { ...READY, preparation: { prepared: false, detail: "not prepared" } };
      case "readonly":
         return {
            ...READY,
            roblox: { ...READY.roblox!, writable: false },
            preparation: { prepared: false, detail: "not prepared" },
         };
      case "intel":
         return { ...READY, roblox: { ...READY.roblox!, architectures: ["x86_64"] }, runtimeFitsRoblox: false };
      case "noruntime":
         return { ...READY, runtime: { ...READY.runtime, available: false, manifest: null } };
      case "preparing":
         return { ...READY, session: { phase: "preparing" } };
      case "loading":
         return { ...READY, session: { phase: "waitingForRuntime", pid: PID } };
      case "updating":
         return { ...READY, session: { phase: "updatingRoblox" } };
      case "persistent":
         return { ...READY, persistence: { ...READY.persistence, wanted: true, active: true } };
      case "persistentlost":
         return { ...READY, persistence: { ...READY.persistence, wanted: true, active: false } };
      case "persistentunsupported":
         return { ...READY, persistence: { supported: false, wanted: false, active: false, detail: "unsupported" } };
      case "playing":
         return { ...READY, robloxRunning: true, session: { phase: "running", pid: PID, banner: BANNER, hooked: true } };
      default:
         return failure ? { ...READY, session: { phase: "failed", failure } } : READY;
   }
}

export function installPreview(name: string) {
   let overview = scenario(name);
   let presets: PresetList = name === "nopresets" ? { ...PRESETS, hasConfig: false, presets: [] } : PRESETS;
   let gameLooks: GameLooks = {
      looks: [{ universeId: RECENT.games[1].universeId, placeId: RECENT.games[1].placeId, preset: PRESETS.presets[1].path }],
   };
   let roblox: RobloxCustomization = name === "fresh" || name === "nopresets" ? UNTOUCHED : CUSTOMIZED;
   let packs: ImportedPack[] = name === "fresh" ? [] : previewPacks();
   let quint: CatalogPackState = name === "noquint" ? "missing" : name === "editedquint" ? "changed" : "ready";
   let clips: Clip[] = name === "fresh" ? [] : previewClips();
   let previewSession = 0;
   let previewScene = 0;
   let previewLook: string | null = null;
   // A look's effects compile for a moment after it is chosen, as in the renderer.
   let previewLookReadyAt = 0;
   let previewEffects: LookEffect[] = [];
   // The look each clip keeps, by clip id; the second clip kept one from an earlier edit.
   const keptLooks = new Map<string, string>([[clips[1]?.id ?? "", "Glossy"]]);
   let previewClipId = "";
   // The export running or last ended. It writes its frames over a few seconds, and
   // through Potato stops partway with a GPU limit, as a heavy effect can.
   let previewExport: ExportUpdate | null = null;
   let previewExportTimer = 0;
   let previewExportId = 0;
   const exportedVideos = new Set<string>();
   const publishExport = (update: ExportUpdate) => {
      previewExport = update;
      void emit("clip-export", update);
   };
   const exportRunning = () =>
      previewExport !== null && (previewExport.progress.phase === "preparing" || previewExport.progress.phase === "writing");
   // Vibrance's setting and switch tint the painted frame, so changes show.
   const previewGrade = () => {
      const vibrance = previewEffects.find((row) => row.file === "Vibrance.fx");
      const amount = vibrance?.enabled ? (vibrance.settings?.[0]?.value[0] ?? 0) : 0;
      const base = PREVIEW_GRADES[previewLook ?? ""] ?? "saturate(1.3)";

      return `${base} saturate(${Math.max(0, 1 + amount * 1.5)})`;
   };
   // The newest finished clip's game is named only once Roblox answers, and then kept.
   let gamesNamed = false;
   const clipLibrary = (): ClipLibrary => ({
      folder: "/Users/you/Movies/PrismShade/Recordings",
      clips: clips.map((clip, index) =>
         gamesNamed || index !== 1 || clip.game === null ? clip : { ...clip, game: { ...clip.game, name: null } },
      ),
      rendererAvailable: name !== "norenderer",
   });
   const assets: Record<string, string> = {};
   const style = document.createElement("style");

   style.textContent = PREVIEW_GLASS;
   document.head.append(style);

   const publish = (session: Session) => {
      overview = { ...overview, session };
      void emit("session", session);
   };

   const walkThroughPlay = async () => {
      const phases: Session[] = [
         { phase: "checking" },
         { phase: "preparing" },
         { phase: "launching" },
         { phase: "waitingForRuntime", pid: PID },
         { phase: "running", pid: PID, banner: BANNER, hooked: false },
         { phase: "running", pid: PID, banner: BANNER, hooked: true },
      ];

      for (const phase of phases) {
         publish(phase);
         await new Promise((resolve) => setTimeout(resolve, 900));
      }
   };

   mockWindows("main");

   // The launcher adds a query to the file's URL, which a blob URL can't take;
   // after "#" it is ignored.
   let recordedVideo = "";
   let previewYoutubeId: string | null = null;
   const internals = (window as unknown as { __TAURI_INTERNALS__: { convertFileSrc: (path: string) => string } })
      .__TAURI_INTERNALS__;
   internals.convertFileSrc = () => `${recordedVideo}#`;
   let hasVideo = name !== "fresh";

   mockIPC(
      async (command, payload) => {
         const args = (payload ?? {}) as Record<string, unknown>;

         switch (command) {
            case "get_overview":
               return overview;
            case "play":
            case "restart_roblox":
               void walkThroughPlay();
               return null;
            case "show_roblox":
               return null;
            case "get_game_looks":
               return gameLooks;
            case "set_game_look": {
               const { universeId, placeId, preset } = args as {
                  universeId: number | null;
                  placeId: number;
                  preset: string | null;
               };
               const others = gameLooks.looks.filter((look) => {
                  const bothKnowUniverse = look.universeId !== null && universeId !== null;

                  return bothKnowUniverse ? look.universeId !== universeId : look.placeId !== placeId;
               });

               gameLooks = { looks: preset === null ? others : [...others, { universeId, placeId, preset }] };
               return gameLooks;
            }
            case "get_recent_games":
               return name === "fresh" ? { games: [], player: null } : RECENT;
            case "dismiss_failure":
               if (overview.session.phase === "failed") {
                  publish({ phase: "idle" });
               }
               return null;
            case "set_aside_roblox_changes":
               publish({ phase: "idle" });
               return null;
            case "quit_roblox":
               overview = { ...overview, robloxRunning: false };
               return null;
            case "set_persistent_mode": {
               if (name === "persistfail") {
                  throw FAILURES.persistenceFailed;
               }

               if (overview.robloxRunning) {
                  throw FAILURES.robloxRunning;
               }

               const enabled = args.enabled === true;

               await new Promise((resolve) => setTimeout(resolve, 900));
               overview = { ...overview, persistence: { ...overview.persistence, wanted: enabled, active: enabled } };

               return overview.persistence;
            }
            case "list_presets":
               return presetsNeeding(presets, quint);
            case "add_preset": {
               const fileName = String(args.path).split("/").pop()!;
               const path = `${presets.folder}/${fileName}`;
               const name = fileName.replace(/\.[^.]+$/, "");

               presets = {
                  ...presets,
                  presets: [
                     ...presets.presets.filter((preset) => preset.path !== path),
                     { name, path, effects: ["SMAA", "Clarity"], missingEffects: [], active: false, modified: Date.now() },
                  ].sort((first, second) => first.name.localeCompare(second.name)),
               };
               return path;
            }
            case "use_preset":
               presets = {
                  ...presets,
                  active: String(args.path),
                  presets: presets.presets.map((preset) => ({ ...preset, active: preset.path === args.path })),
               };
               return null;
            case "get_diagnostics":
               if (name === "fresh") {
                  return { ...DIAGNOSTICS, effects: null };
               }

               return name === "effectproblems" ? EFFECT_PROBLEMS : DIAGNOSTICS;
            case "window_material":
               return "frosted";
            case "is_intel_mac":
               // ?lowpower previews the lighter shader tier of an Intel Mac.
               return new URLSearchParams(window.location.search).has("lowpower");
            case "get_roblox_customization":
               return roblox;
            case "set_roblox_cursor":
               roblox = { ...roblox, cursor: (args.cursor as string | null) ?? null };
               return null;
            case "set_roblox_font": {
               const path = (args.path as string | null) ?? null;
               roblox = { ...roblox, font: path === null ? null : path.split("/").pop()! };
               return null;
            }
            case "read_roblox_font":
               return roblox.font === null ? null : await fontDataUrl();
            case "set_game_flags":
               roblox = { ...roblox, flags: args.flags as GameFlags };
               return null;
            case "add_roblox_mod": {
               const name = String(args.path).split("/").pop()!;
               roblox = { ...roblox, mods: [...roblox.mods, { id: String(Date.now()), name, enabled: true, fileCount: 12 }] };
               return null;
            }
            case "set_roblox_mod_enabled":
               roblox = {
                  ...roblox,
                  mods: roblox.mods.map((mod) => (mod.id === args.id ? { ...mod, enabled: Boolean(args.enabled) } : mod)),
               };
               return null;
            case "remove_roblox_mod":
               roblox = { ...roblox, mods: roblox.mods.filter((mod) => mod.id !== args.id) };
               return null;
            case "import_launcher_asset": {
               const kind = String(args.kind);
               const pictures: Record<string, string> = { cursor: CURSOR_PACKS[1].preview, logo: CURSOR_PACKS[0].preview };
               assets[kind] = kind === "font" ? await fontDataUrl() : (pictures[kind] ?? PICTURE);
               return assets[kind];
            }
            case "read_launcher_asset":
               return assets[String(args.kind)] ?? null;
            case "background_video":
               recordedVideo = await recordPreviewVideo();
               return hasVideo ? { path: "/Users/you/Library/Application Support/PrismShade/Launcher/video.mp4", modified: 1 } : null;
            case "look_up_youtube_video": {
               await new Promise((resolve) => window.setTimeout(resolve, 700));

               const link = String(args.link);
               const id = /(?:v=|youtu\.be\/|embed\/|shorts\/)([A-Za-z0-9_-]{11})/.exec(link)?.[1] ?? null;

               if (link.includes("private")) {
                  throw "YouTube can't find that video. It may be private or removed.";
               }

               if (id === null) {
                  throw "Paste a link to a YouTube video, such as youtube.com/watch?v=… or youtu.be/….";
               }

               return { id, start: 0, title: "Lo-fi beats to play Roblox to" };
            }
            case "youtube_player_problem":
               // The link youtu.be/blocked-vid shows a player problem in the preview.
               return previewYoutubeId === "blocked-vid"
                  ? "YouTube refused to play inside PrismShade (error 153). A VPN, proxy or content blocker that hides where the request comes from can cause this."
                  : null;
            case "set_youtube_background": {
               const state = (args.state ?? null) as Parameters<typeof showPreviewYoutube>[0];

               previewYoutubeId = state?.id ?? null;
               showPreviewYoutube(state);
               return null;
            }
            case "import_background_video":
               recordedVideo = await recordPreviewVideo();
               hasVideo = true;
               return { path: "/Users/you/Library/Application Support/PrismShade/Launcher/video.mp4", modified: Date.now() };
            case "clear_launcher_asset":
               delete assets[String(args.kind)];
               return null;
            case "list_effect_packs":
               return packs;
            case "list_effect_catalog":
               return [previewQuint(quint)];
            case "install_catalog_pack": {
               await new Promise((resolve) => window.setTimeout(resolve, 1200));

               if (args.id !== "quint") {
                  throw `PrismShade has no pack called ${String(args.id)}.`;
               }

               const replaced = quint !== "missing";
               const pack = {
                  folder: "qUINT",
                  label: "github.com/martymcmodding/qUINT",
                  url: "https://github.com/martymcmodding/qUINT",
                  importedAt: Math.floor(Date.now() / 1000),
                  effects: QUINT_EFFECTS.length,
               };

               quint = "ready";
               packs = [pack, ...packs.filter((existing) => existing.folder !== pack.folder)];
               return { folder: "qUINT", effects: QUINT_EFFECTS.length, updated: replaced };
            }
            case "open_effect_source":
               return null;
            case "import_effects_from_link": {
               await new Promise((resolve) => window.setTimeout(resolve, 1200));

               const link = String(args.link);

               if (!link.includes("github.com")) {
                  throw "Paste a link to a GitHub repo, a folder in one, or an .fx file.";
               }

               const folder = link.replace(/\/+$/, "").split("/").pop()!.replace(/\.git$/, "");
               const pack = { folder, label: link.replace(/^https?:\/\//, ""), url: link, importedAt: Math.floor(Date.now() / 1000), effects: 9 };

               packs = [pack, ...packs.filter((existing) => existing.folder !== folder)];
               return { folder, effects: 9, updated: false };
            }
            case "import_effects_from_files":
               await new Promise((resolve) => window.setTimeout(resolve, 600));
               return { folder: "My effects", effects: 3, updated: true };
            case "remove_effect_pack":
               packs = packs.filter((pack) => pack.folder !== args.folder);
               return null;
            case "plugin:dialog|open": {
               const options = (args.options ?? {}) as { title?: string };
               return PICKED_FILES[options.title ?? ""] ?? null;
            }
            case "clean_text":
               return String(args.text ?? "");
            case "save_diagnostic_bundle":
               await new Promise((resolve) => window.setTimeout(resolve, 500));
               return null;
            case "plugin:dialog|save": {
               const options = (args.options ?? {}) as { defaultPath?: string };
               return `/Users/you/Desktop/${options.defaultPath ?? "look"}`;
            }
            case "list_clips":
               return clipLibrary();
            case "name_clip_games":
               await new Promise((resolve) => window.setTimeout(resolve, 800));
               gamesNamed = true;
               return null;
            case "clip_poster": {
               await new Promise((resolve) => window.setTimeout(resolve, 250));

               const index = clips.findIndex((clip) => clip.id === args.id);

               if (index < 0 || clips[index].state === "failed" || name === "norenderer") {
                  throw "PrismShade's clip renderer is missing from this build";
               }

               const [sky, horizon, ground] = CLIP_SCENES[index % CLIP_SCENES.length];
               return paintedFrame(sky, horizon, ground, index + 1);
            }
            case "open_clip_preview": {
               await new Promise((resolve) => window.setTimeout(resolve, 350));
               previewLook = null;

               const index = clips.findIndex((clip) => clip.id === args.id);
               const clip = clips[index];

               if (clip === undefined || clip.state === "failed" || name === "norenderer") {
                  throw "PrismShade's clip renderer is missing from this build";
               }

               const frames = Math.max(1, Math.round((clip.durationMs / 1000) * 60));
               previewSession += 1;
               previewScene = index;
               previewClipId = clip.id;

               return {
                  frames,
                  width: clip.width,
                  height: clip.height,
                  times: Array.from({ length: frames }, (_, frame) => Math.round((frame * 100000) / 60) / 100),
                  session: previewSession,
                  savedLook: keptLooks.has(clip.id),
               };
            }
            case "clip_preview_frame": {
               // About what the renderer takes for a 360-row frame on the development Mac,
               // as recorded and through a look.
               const throughLook = args.look === true;
               await new Promise((resolve) => window.setTimeout(resolve, throughLook ? 24 : 38));

               if (name === "nomovies") {
                  throw `frame ${Number(args.index)} can't be shown: The operation could not be completed`;
               }

               const [sky, horizon, ground] = CLIP_SCENES[previewScene % CLIP_SCENES.length];
               const index = Number(args.index);
               const recorded = paintedFrame(sky, horizon, ground, previewScene + 1, index);

               if (!throughLook) {
                  return { picture: recorded, before: null, look: null };
               }

               if (previewLook === null) {
                  throw "no look is set";
               }

               const ready = Date.now() >= previewLookReadyAt;
               const grade = previewGrade();
               const soft = previewLook === "Soft morning";

               return {
                  picture: ready ? paintedFrame(sky, horizon, ground, previewScene + 1, index, grade) : recorded,
                  before: args.before === true ? recorded : null,
                  look: {
                     ready,
                     failed: ready && soft ? ["Zeal_RimLight.fx"] : [],
                     notice: null,
                  },
               };
            }
            case "set_clip_look": {
               await new Promise((resolve) => window.setTimeout(resolve, 120));

               const preset = presets.presets.find((candidate) => candidate.path === args.preset);
               previewLook = preset?.name ?? null;
               previewLookReadyAt = Date.now() + 700;
               previewEffects = mockLookEffects(previewLook ?? "");
               return null;
            }
            case "use_saved_clip_look": {
               await new Promise((resolve) => window.setTimeout(resolve, 120));

               previewLook = keptLooks.get(previewClipId) ?? null;
               previewLookReadyAt = Date.now() + 700;
               previewEffects = mockLookEffects(previewLook ?? "");
               return null;
            }
            case "start_empty_clip_look": {
               await new Promise((resolve) => window.setTimeout(resolve, 120));

               previewLook = "";
               keptLooks.set(previewClipId, "");
               previewLookReadyAt = Date.now();
               previewEffects = [];
               return null;
            }
            case "clip_look_catalog": {
               await new Promise((resolve) => window.setTimeout(resolve, 150));

               const inLook = new Set(previewEffects.map((row) => row.effect));
               return CATALOG.filter((effect) => !inLook.has(effect.effect)).map((effect) => structuredClone(effect));
            }
            case "add_clip_effect": {
               const effect = CATALOG.find((candidate) => candidate.effect === args.effect);

               if (effect === undefined) {
                  throw new Error(`there is no effect ${String(args.effect)}`);
               }

               // Lists the effect as loading, and ready a moment later, as the renderer does.
               window.setTimeout(() => {
                  previewEffects = [
                     ...previewEffects,
                     ...mockLookEffects("").filter((row) => row.effect === effect.effect),
                     ...(mockLookEffects("").some((row) => row.effect === effect.effect)
                        ? []
                        : [
                             {
                                technique: effect.effect,
                                label: effect.techniques[0]?.label ?? effect.file,
                                tooltip: "",
                                file: effect.file,
                                effect: effect.effect,
                                enabled: true,
                                status: "ready" as const,
                                problem: null,
                                settings: [],
                             },
                          ]),
                  ];
               }, 900);
               return null;
            }
            case "clip_look_settings": {
               await new Promise((resolve) => window.setTimeout(resolve, 60));

               // MXAO loads a moment after the rest.
               const loaded = Date.now() >= previewLookReadyAt + 900;
               previewEffects = previewEffects.map((row) =>
                  row.status === "loading" && loaded ? { ...row, status: "ready" } : row,
               );
               return structuredClone(previewEffects);
            }
            case "set_clip_technique":
               previewEffects = previewEffects.map((row) =>
                  row.technique === args.technique ? { ...row, enabled: Boolean(args.enabled) } : row,
               );
               return null;
            case "change_clip_setting": {
               await new Promise((resolve) => window.setTimeout(resolve, 20));

               const value = args.value as number[] | null;
               previewEffects = previewEffects.map((row) =>
                  row.effect !== args.effect || row.settings === null
                     ? row
                     : {
                          ...row,
                          settings: row.settings.map((setting) =>
                             args.variable !== null && setting.variable !== args.variable
                                ? setting
                                : { ...setting, value: value ?? setting.default },
                          ),
                       },
               );
               return null;
            }
            case "save_clip_look":
               if (previewLook !== null) {
                  keptLooks.set(previewClipId, previewLook);
               }
               return null;
            case "forget_clip_look":
               keptLooks.delete(previewClipId);
               return null;
            case "save_clip_look_as_preset": {
               await new Promise((resolve) => window.setTimeout(resolve, 200));

               const name = String(args.name).trim();
               const taken = presets.presets.some((preset) => preset.name.toLowerCase() === name.toLowerCase());

               if (name === "" || taken) {
                  throw `A preset named ${name} is already in the presets folder.`;
               }

               const path = `${presets.folder}/${name}.ini`;
               presets = {
                  ...presets,
                  presets: [
                     ...presets.presets,
                     {
                        name,
                        path,
                        effects: previewEffects.map((row) => row.label),
                        missingEffects: [],
                        active: false,
                        modified: Date.now(),
                     },
                  ].sort((first, second) => first.name.localeCompare(second.name)),
               };
               return path;
            }
            case "start_clip_export": {
               await new Promise((resolve) => window.setTimeout(resolve, 80));

               if (exportRunning()) {
                  throw "An export is already running; it can be cancelled from its clip's Export panel.";
               }

               const choice = args.choice as ExportChoice;
               const recorded = previewClipId.replace(/^Recording /, "").replace(/\.prismclip$/, "");
               const base = `${choice.title} ${recorded}`;
               let name = base;

               for (let number = 2; exportedVideos.has(name); number++) {
                  name = `${base} ${number}`;
               }

               const frames = Math.max(1, Math.round(((choice.last - choice.first + 1) * (choice.fps ?? 60)) / 60));
               const failsAt = previewLook === "Potato" ? Math.round(frames * 0.4) : null;
               const started: ExportUpdate = {
                  id: ++previewExportId,
                  clip: previewClipId,
                  video: `/Users/you/Movies/PrismShade/Exports/${name}.mp4`,
                  progress: { phase: "preparing" },
               };
               const startedAt = Date.now();
               let written = 0;

               const tick = () => {
                  if (previewExport?.id !== started.id) {
                     return;
                  }

                  written = Math.min(frames, written + Math.ceil(frames / 24));

                  if (failsAt !== null && written >= failsAt) {
                     publishExport({
                        ...started,
                        progress: {
                           phase: "failed",
                           reason: `stopped at frame ${failsAt}: not every effect drew: MXAO.fx went over the GPU time limit`,
                        },
                     });
                     return;
                  }

                  publishExport({ ...started, progress: { phase: "writing", written, frames } });

                  if (written < frames) {
                     previewExportTimer = window.setTimeout(tick, 250);
                     return;
                  }

                  exportedVideos.add(name);
                  publishExport({
                     ...started,
                     progress: {
                        phase: "done",
                        seconds: (Date.now() - startedAt) / 1000,
                        notes:
                           previewLook === "Soft morning"
                              ? ["the preset uses effects that are not installed; the export leaves them out"]
                              : [],
                     },
                  });
               };

               publishExport(started);
               previewExportTimer = window.setTimeout(tick, 900);
               return started;
            }
            case "cancel_clip_export": {
               const running = previewExport;

               if (running !== null && exportRunning() && running.id === args.id) {
                  window.clearTimeout(previewExportTimer);
                  publishExport({ ...running, progress: { phase: "cancelled" } });
               }
               return null;
            }
            case "clip_export_status":
               return previewExport;
            case "show_export":
               return null;
            case "close_clip_preview":
               return null;
            case "reveal_clip":
               return null;
            case "trash_clip":
               clips = clips.filter((clip) => clip.id !== args.id);
               return null;
            case "export_look":
               return null;
            case "open_look":
               assets.background = PICTURE;
               return { look: SHARED_LOOK, assets: { background: PICTURE } };
            default:
               return null;
         }
      },
      { shouldMockEvents: true },
   );
}
