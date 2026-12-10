import { getCurrentWindow } from "@tauri-apps/api/window";

import type { AssetKind } from "./api";
import { cursorPack, PACK_SIZE } from "./cursors";
import { textOnAccent, type CursorSize, type LauncherSettings, type ThemeChoice } from "./settings";

// Applies the launcher settings and picked files to the document. Fonts are
// handed to FontFace as bytes because the window's content policy allows no
// data URLs for fonts.

// Picked files as data URLs, and the background video file as a URL the
// window can play.
export type LauncherAssets = Partial<Record<AssetKind, string>> & { videoFile?: string };

const CUSTOM_FONT_FAMILY = "PrismShade Custom";

// CSS pixels for the pointer. Pack artwork leaves room around its arrow, so it
// is drawn larger than a picked image of the same size setting.
const PACK_CURSOR_PIXELS: Record<CursorSize, number> = { small: 36, medium: 48, large: 64 };
const IMAGE_CURSOR_PIXELS: Record<CursorSize, number> = { small: 20, medium: 28, large: 40 };

const lightQuery = window.matchMedia("(prefers-color-scheme: light)");

let appliedWindowTheme: ThemeChoice | null = null;
let appliedFontUrl: string | null = null;
let appliedFontFace: FontFace | null = null;
let fontGeneration = 0;
let cursorGeneration = 0;

export function onSystemThemeChange(handler: () => void): () => void {
   lightQuery.addEventListener("change", handler);

   return () => lightQuery.removeEventListener("change", handler);
}

export function resolvedTheme(theme: ThemeChoice): "dark" | "light" {
   if (theme === "system") {
      return lightQuery.matches ? "light" : "dark";
   }

   return theme;
}

// Whether the Video background has something to play; without it the window
// shows Glass, as it does for a Picture background without a picture.
export function hasBackgroundVideo(settings: LauncherSettings, assets: LauncherAssets): boolean {
   return settings.video === "file" ? assets.videoFile !== undefined : settings.youtubeId !== "";
}

export function applyLook(settings: LauncherSettings, assets: LauncherAssets) {
   const root = document.documentElement;
   const hasBackgroundImage = settings.background === "image" && assets.background !== undefined;
   const hasCustomFont = settings.font === "custom" && assets.font !== undefined;
   const isMissingVideo = settings.background === "video" && !hasBackgroundVideo(settings, assets);
   let background = settings.background;

   if ((background === "image" && !hasBackgroundImage) || isMissingVideo) {
      background = "glass";
   }

   root.dataset.theme = resolvedTheme(settings.theme);
   root.dataset.background = background;
   root.dataset.video = settings.video;
   root.dataset.font = settings.font === "custom" && !hasCustomFont ? "jua" : settings.font;
   root.dataset.size = settings.size;
   root.style.setProperty("--accent", settings.accent);
   root.style.setProperty("--on-accent", textOnAccent(settings.accent));
   root.style.setProperty("--background-image", hasBackgroundImage ? `url("${assets.background}")` : "none");

   void applyWindowTheme(settings.theme);
   void applyFont(hasCustomFont ? assets.font! : null);
   void applyCursor(settings, assets);
}

// The native glass follows the window's appearance, so the window is told too.
async function applyWindowTheme(theme: ThemeChoice) {
   if (theme === appliedWindowTheme) {
      return;
   }

   appliedWindowTheme = theme;

   try {
      await getCurrentWindow().setTheme(theme === "system" ? null : theme);
   } catch {
      appliedWindowTheme = null;
   }
}

function bytesOf(dataUrl: string): ArrayBuffer {
   const encoded = dataUrl.slice(dataUrl.indexOf(",") + 1);
   const binary = atob(encoded);
   const bytes = new Uint8Array(binary.length);

   for (let index = 0; index < binary.length; index += 1) {
      bytes[index] = binary.charCodeAt(index);
   }

   return bytes.buffer;
}

async function loadedFontFace(family: string, dataUrl: string): Promise<FontFace> {
   const face = new FontFace(family, bytesOf(dataUrl));

   await face.load();

   return face;
}

export async function loadFontFace(family: string, dataUrl: string): Promise<FontFace> {
   const face = await loadedFontFace(family, dataUrl);

   document.fonts.add(face);

   return face;
}

// A font that finishes loading, or fails to, after a newer choice is dropped, as
// the cursor is.
async function applyFont(dataUrl: string | null) {
   if (dataUrl === appliedFontUrl) {
      return;
   }

   appliedFontUrl = dataUrl;

   const generation = ++fontGeneration;

   if (appliedFontFace !== null) {
      document.fonts.delete(appliedFontFace);
      appliedFontFace = null;
   }

   if (dataUrl === null) {
      return;
   }

   try {
      const face = await loadedFontFace(CUSTOM_FONT_FAMILY, dataUrl);

      if (generation === fontGeneration) {
         document.fonts.add(face);
         appliedFontFace = face;
      }
   } catch {
      if (generation === fontGeneration) {
         document.documentElement.dataset.font = "jua";
      }
   }
}

function loadImage(source: string): Promise<HTMLImageElement> {
   return new Promise((resolve, reject) => {
      const image = new Image();

      image.onload = () => resolve(image);
      image.onerror = () => reject(new Error("The cursor image couldn't be read."));
      image.src = source;
   });
}

const supportsImageSet = CSS.supports("cursor", 'image-set(url("a.png") 2x) 1 1, auto');

async function applyCursor(settings: LauncherSettings, assets: LauncherAssets) {
   const root = document.documentElement;
   const generation = ++cursorGeneration;
   const pack = cursorPack(settings.cursor);
   const source = settings.cursor === "custom" ? assets.cursor : pack?.preview;

   if (settings.cursor === "system" || source === undefined) {
      root.dataset.cursor = "system";
      return;
   }

   try {
      const image = await loadImage(source);
      const pixels = (pack ? PACK_CURSOR_PIXELS : IMAGE_CURSOR_PIXELS)[settings.cursorSize];
      const longestSide = Math.max(image.naturalWidth, image.naturalHeight, 1);
      const width = Math.max(1, Math.round((image.naturalWidth / longestSide) * pixels));
      const height = Math.max(1, Math.round((image.naturalHeight / longestSide) * pixels));
      const density = supportsImageSet ? 2 : 1;
      const canvas = document.createElement("canvas");

      canvas.width = width * density;
      canvas.height = height * density;
      canvas.getContext("2d")?.drawImage(image, 0, 0, canvas.width, canvas.height);

      const [tipX, tipY] = pack ? pack.hotspot : [0, 0];
      const hotspotX = Math.round((tipX / PACK_SIZE) * width);
      const hotspotY = Math.round((tipY / PACK_SIZE) * height);
      const url = `url("${canvas.toDataURL("image/png")}")`;
      const cursorImage = supportsImageSet ? `image-set(${url} 2x)` : url;

      if (generation !== cursorGeneration) {
         return;
      }

      root.style.setProperty("--launcher-cursor", `${cursorImage} ${hotspotX} ${hotspotY}, default`);
      root.dataset.cursor = "image";
   } catch {
      if (generation === cursorGeneration) {
         root.dataset.cursor = "system";
      }
   }
}
