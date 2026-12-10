import type { GameFlags } from "./api";

// Roblox's quality levels behind the in-game graphics slider.
export const GRAPHICS_QUALITY_LEVELS = { lowest: 1, highest: 21 };

// Frame rate caps Roblox supports; it resets caps above 240.
export const FRAME_RATE_CAPS = [30, 60, 120, 240];

// Roblox's own defaults, used when a setting is first turned on.
export const DEFAULT_MOUSE_SENSITIVITY = 1;
export const DEFAULT_MASTER_VOLUME = 1;

export const DEFAULT_FLAGS: GameFlags = {
   graphicsQuality: null,
   antiAliasing: null,
   textureQuality: null,
   fullResolution: false,
   graySky: false,
   simpleUnions: false,
   freezeLighting: false,
   frameRateCap: null,
   mouseSensitivity: null,
   masterVolume: null,
   performanceStats: false,
   reducedMotion: false,
   rayTracedReflections: false,
};

export function changedFlagCount(flags: GameFlags): number {
   const changes = [
      flags.graphicsQuality !== null,
      flags.antiAliasing !== null,
      flags.textureQuality !== null,
      flags.fullResolution,
      flags.graySky,
      flags.simpleUnions,
      flags.freezeLighting,
      flags.frameRateCap !== null,
      flags.mouseSensitivity !== null,
      flags.masterVolume !== null,
      flags.performanceStats,
      flags.reducedMotion,
      flags.rayTracedReflections,
   ];

   return changes.filter(Boolean).length;
}
