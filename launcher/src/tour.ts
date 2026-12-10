import type { PageId } from "./components/Sidebar";
import { SETTINGS_STORAGE_KEY } from "./settings";
import { OVERLAY_KEY } from "./status";

// The first-run tour: a short walk through the screens a new person uses, with the
// real interface lit up behind each card. Everything here is pure, so the order,
// the wording, the once-only rule and the card placement can be tested without a
// window.

export interface TourStep {
   id: string;
   // The data-tour value of the element to light up; null centres the card with nothing lit.
   target: string | null;
   // The page the step needs. The tour opens it before it looks for the target.
   page: PageId;
   title: string;
   text: string;
   // A key shown large beside the text, for the step that teaches a shortcut.
   key?: string;
}

export interface Box {
   x: number;
   y: number;
   width: number;
   height: number;
}

export interface Size {
   width: number;
   height: number;
}

export type Side = "right" | "below" | "above" | "left" | "centre";

export interface Placement {
   x: number;
   y: number;
   side: Side;
}

export const TOUR_STEPS: readonly TourStep[] = [
   {
      id: "welcome",
      target: null,
      page: "home",
      title: "Welcome to PrismShade",
      text:
         "PrismShade adds effects like reflections, soft shadows and color grading to Roblox on your Mac. " +
         "This tour takes about a minute. You can leave it at any time and replay it from Help.",
   },
   {
      id: "play",
      target: "play",
      page: "home",
      title: "Open Roblox from here",
      text:
         "This starts Roblox with PrismShade inside. The first time, and after each Roblox update, PrismShade " +
         "spends a few seconds getting Roblox ready. Roblox opened any other way starts as usual, without effects.",
   },
   {
      id: "presets",
      target: "nav-presets",
      page: "presets",
      title: "Pick a look",
      text:
         "A preset is a saved look: which effects are on and how each one is set. Choose the one Roblox starts " +
         "with, and add presets you download. Switching here pauses while Roblox is open.",
   },
   {
      id: "overlay",
      target: null,
      page: "presets",
      title: "Change things while you play",
      text:
         `Press ${OVERLAY_KEY} in Roblox to open the overlay. Turn effects on and off, tune them and save presets ` +
         "without leaving the game. If frames get slow, its Statistics tab shows which effect costs the most.",
      key: OVERLAY_KEY,
   },
   {
      id: "roblox",
      target: "section-roblox",
      page: "cursor",
      title: "Customize Roblox itself",
      text:
         "Cursor, Font, Game settings and Mods change how Roblox looks and runs. PrismShade applies them when you " +
         "press Play and takes them out when Roblox closes, so Roblox opened any other way looks as it came.",
   },
   {
      id: "appearance",
      target: "nav-appearance",
      page: "appearance",
      title: "Make PrismShade yours",
      text: "Appearance changes this app only: theme, accent color, font, background and logo. It never changes Roblox or the overlay.",
   },
   {
      id: "help",
      target: "nav-help",
      page: "help",
      title: "Help is one click away",
      text:
         "Questions answers common problems, and Diagnostics gathers a report for the devs if something looks wrong. " +
         "Replay this tour from Help whenever you like. That is all: press Open Roblox on Home to try it.",
   },
];

export const TOUR_STORAGE_KEY = "prismshade.launcher.tour";

// What the stored record says about the tour: a record of one that was started and not finished
// means it opens again, and anything else, including a record that cannot be read, means it is
// over, so a damaged record can never make it open on every launch.
function tourUnfinished(record: string): boolean {
   try {
      const parsed: unknown = JSON.parse(record);

      return typeof parsed === "object" && parsed !== null && "done" in parsed && parsed.done === false;
   } catch {
      return false;
   }
}

// The tour opens by itself on the first launch of a new install, and again on each launch until
// it was finished or skipped, since the launcher saves its settings on the first launch and a
// person who quit halfway should not lose it. Someone who already has launcher settings but no
// tour record used an earlier version, so they get no surprise window; Help replays it for them.
// A window whose storage refuses to answer cannot remember anything, so it never opens by itself
// rather than on every launch.
export function shouldStartTour(): boolean {
   try {
      const record = localStorage.getItem(TOUR_STORAGE_KEY);

      if (record !== null) {
         return tourUnfinished(record);
      }

      return localStorage.getItem(SETTINGS_STORAGE_KEY) === null;
   } catch {
      return false;
   }
}

// Remembers that the tour was offered, so it opens again if the app quits before it ends. A
// record that already exists, finished or not, is left as it is. False when the write is refused.
export function markTourStarted(): boolean {
   try {
      if (localStorage.getItem(TOUR_STORAGE_KEY) === null) {
         localStorage.setItem(TOUR_STORAGE_KEY, JSON.stringify({ version: 1, done: false }));
      }

      return true;
   } catch {
      return false;
   }
}

// Remembers that the tour was finished or skipped. False when the write is refused.
export function markTourShown(): boolean {
   try {
      localStorage.setItem(TOUR_STORAGE_KEY, JSON.stringify({ version: 1, done: true }));

      return true;
   } catch {
      return false;
   }
}

// The lit box: the element's box grown by `padding`, kept inside the window.
export function paddedBox(rect: Box, padding: number, viewport: Size): Box {
   const left = Math.max(0, rect.x - padding);
   const top = Math.max(0, rect.y - padding);
   const right = Math.min(viewport.width, rect.x + rect.width + padding);
   const bottom = Math.min(viewport.height, rect.y + rect.height + padding);

   return { x: left, y: top, width: Math.max(0, right - left), height: Math.max(0, bottom - top) };
}

function clamp(value: number, low: number, high: number): number {
   return Math.min(Math.max(value, low), Math.max(low, high));
}

// Puts the card beside the lit box on the first side where all of it fits, reading order
// first: right, below, above, left. With no box, or no room anywhere, it sits in the middle.
export function placeCard(target: Box | null, card: Size, viewport: Size, gap = 16, margin = 16): Placement {
   const centred: Placement = {
      x: Math.round((viewport.width - card.width) / 2),
      y: Math.round((viewport.height - card.height) / 2),
      side: "centre",
   };

   if (target === null) {
      return centred;
   }

   const alignedY = clamp(target.y + target.height / 2 - card.height / 2, margin, viewport.height - card.height - margin);
   const alignedX = clamp(target.x + target.width / 2 - card.width / 2, margin, viewport.width - card.width - margin);

   const rightX = target.x + target.width + gap;
   const belowY = target.y + target.height + gap;
   const aboveY = target.y - gap - card.height;
   const leftX = target.x - gap - card.width;

   const fitsRight = rightX + card.width + margin <= viewport.width;
   const fitsBelow = belowY + card.height + margin <= viewport.height;
   const fitsAbove = aboveY >= margin;
   const fitsLeft = leftX >= margin;

   if (fitsRight) {
      return { x: Math.round(rightX), y: Math.round(alignedY), side: "right" };
   }

   if (fitsBelow) {
      return { x: Math.round(alignedX), y: Math.round(belowY), side: "below" };
   }

   if (fitsAbove) {
      return { x: Math.round(alignedX), y: Math.round(aboveY), side: "above" };
   }

   if (fitsLeft) {
      return { x: Math.round(leftX), y: Math.round(alignedY), side: "left" };
   }

   return centred;
}

// What a key press does to the tour: the step to show, "leave", or null for any other key.
// Enter and Space stay with the focused button, so pressing Enter on Skip is not also a Next.
export function stepAfterKey(key: string, index: number, count: number): number | "leave" | null {
   if (key === "Escape") {
      return "leave";
   }

   if (key === "ArrowRight") {
      return index >= count - 1 ? "leave" : index + 1;
   }

   if (key === "ArrowLeft") {
      return Math.max(0, index - 1);
   }

   return null;
}
