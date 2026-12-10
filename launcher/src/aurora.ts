// The colours and the pixel budget of the Aurora background, a slow grainy mesh drawn in the accent.
// Everything here is plain arithmetic so the tests can pin it down; the drawing is in
// components/AuroraBackground.tsx.

export interface Rgb {
   r: number;
   g: number;
   b: number;
}

// The four mesh colours, from the deepest to the richest.
export type AuroraPalette = readonly [string, string, string, string];

const HEX_COLOR = /^#[0-9a-f]{6}$/i;
const FALLBACK_ACCENT: Rgb = { r: 42, g: 109, b: 232 };
const BLACK: Rgb = { r: 0, g: 0, b: 0 };
const WHITE: Rgb = { r: 255, g: 255, b: 255 };

// How far each mesh colour sits from the accent, towards black on dark windows and white on light ones.
const DARK_STEPS = [0.84, 0.56, 0.16, 0.72] as const;
const LIGHT_STEPS = [0.9, 0.72, 0.45, 0.82] as const;

// Intel Macs share one chip between the CPU and the GPU, so they draw fewer pixels, more slowly.
const LOW_POWER_PIXEL_SHARE = 0.4;
const LOW_POWER_SPEED_SHARE = 0.6;

export function parseHex(hex: string): Rgb {
   if (!HEX_COLOR.test(hex)) {
      return FALLBACK_ACCENT;
   }

   const value = Number.parseInt(hex.slice(1), 16);

   return { r: (value >> 16) & 255, g: (value >> 8) & 255, b: value & 255 };
}

export function toHex({ r, g, b }: Rgb): string {
   const part = (channel: number) => Math.max(0, Math.min(255, Math.round(channel))).toString(16).padStart(2, "0");

   return `#${part(r)}${part(g)}${part(b)}`;
}

export function mixColours(from: Rgb, to: Rgb, amount: number): Rgb {
   return {
      r: from.r + (to.r - from.r) * amount,
      g: from.g + (to.g - from.g) * amount,
      b: from.b + (to.b - from.b) * amount,
   };
}

export function auroraPalette(accent: string, light: boolean): AuroraPalette {
   const base = parseHex(accent);
   const target = light ? WHITE : BLACK;
   const steps = light ? LIGHT_STEPS : DARK_STEPS;
   const colour = (index: number) => toHex(mixColours(base, target, steps[index]));

   return [colour(0), colour(1), colour(2), colour(3)];
}

// The most pixels a shader may draw per frame and how fast it moves on this machine.
export function shaderBudget(
   lowPower: boolean,
   pixels: number,
   speed: number,
): { maxPixelCount: number; speed: number } {
   return lowPower
      ? { maxPixelCount: Math.round(pixels * LOW_POWER_PIXEL_SHARE), speed: speed * LOW_POWER_SPEED_SHARE }
      : { maxPixelCount: pixels, speed };
}

let webGlAvailable: boolean | null = null;

// One throwaway context finds out whether shaders can run at all, so a Mac without WebGL gets the
// plain gradient instead of an empty box.
export function hasWebGl(): boolean {
   if (webGlAvailable === null) {
      try {
         const canvas = document.createElement("canvas");

         webGlAvailable = canvas.getContext("webgl2") !== null || canvas.getContext("webgl") !== null;
      } catch {
         webGlAvailable = false;
      }
   }

   return webGlAvailable;
}
