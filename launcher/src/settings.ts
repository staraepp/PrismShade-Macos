// Launcher-only look and behaviour, kept in the webview's local storage. The
// in-game overlay has its own themes; nothing here reaches it. Picked files
// (background, logo, font, cursor image) are kept by the launcher itself and
// arrive separately as data URLs; a background video file is played from where
// the launcher keeps it.

export type ThemeChoice = "dark" | "light" | "system";
export type FontChoice = "jua" | "system" | "custom";
export type SizeChoice = "smaller" | "default" | "larger";
export type BackgroundChoice = "aurora" | "glass" | "waves" | "solid" | "image" | "video";
export type VideoSource = "file" | "youtube";
export type CursorChoice = "system" | "plasma" | "moonlight" | "classic-blue" | "crosshair" | "custom";
export type CursorSize = "small" | "medium" | "large";
export type LogoChoice = "default" | "custom";

export interface LauncherSettings {
   theme: ThemeChoice;
   accent: string;
   font: FontChoice;
   size: SizeChoice;
   background: BackgroundChoice;
   // Which video the Video background plays: the picked file or a YouTube video.
   video: VideoSource;
   // The YouTube video's ID, empty when none was chosen, where it starts, in
   // seconds, and its title, as YouTube gave it when it was chosen.
   youtubeId: string;
   youtubeStart: number;
   youtubeTitle: string;
   cursor: CursorChoice;
   cursorSize: CursorSize;
   logo: LogoChoice;
   hideAfterPlay: boolean;
   showOnDiscord: boolean;
   // Background videos play muted unless this is on.
   videoSound: boolean;
}

export const ACCENTS = [
   { name: "Blue", hex: "#2a6de8" },
   { name: "Violet", hex: "#7657e0" },
   { name: "Green", hex: "#1a8058" },
   { name: "Red", hex: "#c4433a" },
   { name: "Amber", hex: "#c98512" },
   { name: "Pink", hex: "#b8408f" },
];

export const DEFAULT_SETTINGS: LauncherSettings = {
   theme: "dark",
   accent: ACCENTS[0].hex,
   font: "system",
   size: "default",
   background: "aurora",
   video: "file",
   youtubeId: "",
   youtubeStart: 0,
   youtubeTitle: "",
   cursor: "system",
   cursorSize: "medium",
   logo: "default",
   hideAfterPlay: true,
   showOnDiscord: false,
   videoSound: false,
};

export const SETTINGS_STORAGE_KEY = "prismshade.launcher.settings";

// Whether this window started with no saved settings, read before anything is saved. A first run
// gets the Aurora background, except on a low power Mac, which starts on Glass (ADR 0056).
export const startedFresh = readStartedFresh();

function readStartedFresh(): boolean {
   try {
      return localStorage.getItem(SETTINGS_STORAGE_KEY) === null;
   } catch {
      return false;
   }
}
// Version 2 made the system font the default; Jua stays one choice away.
const SETTINGS_VERSION = 2;
const HEX_COLOR = /^#[0-9a-f]{6}$/i;
const YOUTUBE_ID = /^[A-Za-z0-9_-]{11}$/;
const LONGEST_TITLE = 200;
// A day; YouTube's longest videos are shorter.
const LATEST_START_SECONDS = 86_400;
const DARK_TEXT = "#0f0f14";
const LIGHT_TEXT = "#ffffff";

function pick<T extends string>(value: unknown, allowed: readonly T[], fallback: T): T {
   return allowed.includes(value as T) ? (value as T) : fallback;
}

// Anything stored that isn't a settings object, such as `null` or a list,
// falls back to the defaults instead of stopping the launcher from starting.
export function loadSettings(): LauncherSettings {
   let stored: unknown = {};

   try {
      stored = JSON.parse(localStorage.getItem(SETTINGS_STORAGE_KEY) ?? "{}");
   } catch {
      stored = {};
   }

   const isObject = typeof stored === "object" && stored !== null && !Array.isArray(stored);

   return settingsFrom(isObject ? (stored as Partial<LauncherSettings> & { version?: number }) : {});
}

// Every value is checked, so stored settings or a shared look can't set
// anything the interface doesn't offer.
function settingsFrom(stored: Partial<LauncherSettings> & { version?: number }): LauncherSettings {
   const accent = typeof stored.accent === "string" && HEX_COLOR.test(stored.accent) ? stored.accent : null;
   const youtubeId = typeof stored.youtubeId === "string" && YOUTUBE_ID.test(stored.youtubeId) ? stored.youtubeId : "";
   const hasYoutubeStart =
      typeof stored.youtubeStart === "number" &&
      Number.isInteger(stored.youtubeStart) &&
      stored.youtubeStart >= 0 &&
      stored.youtubeStart <= LATEST_START_SECONDS;
   const youtubeTitle = typeof stored.youtubeTitle === "string" ? stored.youtubeTitle.trim().slice(0, LONGEST_TITLE) : "";
   const isBeforeSystemFont = (stored.version ?? 1) < 2 && stored.font === "jua";

   if (isBeforeSystemFont) {
      stored.font = DEFAULT_SETTINGS.font;
   }

   return {
      theme: pick(stored.theme, ["dark", "light", "system"], DEFAULT_SETTINGS.theme),
      accent: accent ?? DEFAULT_SETTINGS.accent,
      font: pick(stored.font, ["jua", "system", "custom"], DEFAULT_SETTINGS.font),
      size: pick(stored.size, ["smaller", "default", "larger"], DEFAULT_SETTINGS.size),
      background: pick(stored.background, ["aurora", "glass", "waves", "solid", "image", "video"], DEFAULT_SETTINGS.background),
      video: pick(stored.video, ["file", "youtube"], DEFAULT_SETTINGS.video),
      youtubeId,
      youtubeStart: youtubeId !== "" && hasYoutubeStart ? (stored.youtubeStart as number) : 0,
      youtubeTitle: youtubeId !== "" ? youtubeTitle : "",
      cursor: pick(
         stored.cursor,
         ["system", "plasma", "moonlight", "classic-blue", "crosshair", "custom"],
         DEFAULT_SETTINGS.cursor,
      ),
      cursorSize: pick(stored.cursorSize, ["small", "medium", "large"], DEFAULT_SETTINGS.cursorSize),
      logo: pick(stored.logo, ["default", "custom"], DEFAULT_SETTINGS.logo),
      hideAfterPlay: typeof stored.hideAfterPlay === "boolean" ? stored.hideAfterPlay : DEFAULT_SETTINGS.hideAfterPlay,
      showOnDiscord: typeof stored.showOnDiscord === "boolean" ? stored.showOnDiscord : DEFAULT_SETTINGS.showOnDiscord,
      videoSound: typeof stored.videoSound === "boolean" ? stored.videoSound : DEFAULT_SETTINGS.videoSound,
   };
}

// The Appearance choices. Behaviour settings such as hiding after Play, or a
// video's sound, are not part of the look.
const LOOK_KEYS = [
   "theme",
   "accent",
   "font",
   "size",
   "background",
   "video",
   "youtubeId",
   "youtubeStart",
   "youtubeTitle",
   "cursor",
   "cursorSize",
   "logo",
] as const;

export type Look = Pick<LauncherSettings, (typeof LOOK_KEYS)[number]>;

export function lookOf(settings: LauncherSettings): Look {
   const { theme, accent, font, size, background, video, youtubeId, youtubeStart, youtubeTitle, cursor, cursorSize, logo } =
      settings;

   return { theme, accent, font, size, background, video, youtubeId, youtubeStart, youtubeTitle, cursor, cursorSize, logo };
}

export function isSameLook(first: LauncherSettings, second: LauncherSettings): boolean {
   return LOOK_KEYS.every((key) => first[key] === second[key]);
}

// A shared look never carries a font or video file, so a custom font goes out
// as SF Pro and a video file as the default background. A YouTube video, only
// a link, goes along when it is the background, and not otherwise.
export function shareableLook(settings: LauncherSettings): Look {
   const look = lookOf(settings);
   const playsVideoFile = look.background === "video" && look.video === "file";
   const playsYoutube = look.background === "video" && look.video === "youtube";
   const { video, youtubeId, youtubeStart, youtubeTitle } = playsYoutube ? look : DEFAULT_SETTINGS;

   return {
      ...look,
      font: look.font === "custom" ? "system" : look.font,
      background: playsVideoFile ? DEFAULT_SETTINGS.background : look.background,
      video,
      youtubeId,
      youtubeStart,
      youtubeTitle,
   };
}

export function lookFrom(value: Record<string, unknown>): Look {
   return shareableLook(settingsFrom({ ...(value as Partial<LauncherSettings>), version: SETTINGS_VERSION }));
}

export const SETTINGS_UNSAVED =
   "These choices apply now, but PrismShade couldn't save them, so they reset when it restarts.";

// Whether the settings were stored. The window's storage can refuse a write, as
// when it is full; the choices still apply until PrismShade quits.
export function saveSettings(settings: LauncherSettings): boolean {
   try {
      localStorage.setItem(SETTINGS_STORAGE_KEY, JSON.stringify({ ...settings, version: SETTINGS_VERSION }));

      return true;
   } catch {
      return false;
   }
}

function channel(hex: string, offset: number): number {
   const value = Number.parseInt(hex.slice(offset, offset + 2), 16) / 255;

   return value <= 0.03928 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
}

function luminance(hex: string): number {
   return 0.2126 * channel(hex, 1) + 0.7152 * channel(hex, 3) + 0.0722 * channel(hex, 5);
}

// Text on the accent: whichever of white or near-black reads better.
export function textOnAccent(accent: string): string {
   const accentLuminance = luminance(accent);
   const contrastWithLight = 1.05 / (accentLuminance + 0.05);
   const contrastWithDark = (accentLuminance + 0.05) / (luminance(DARK_TEXT) + 0.05);

   return contrastWithLight >= contrastWithDark ? LIGHT_TEXT : DARK_TEXT;
}
