import classicBlue from "../src-tauri/resources/cursors/classic-blue/textures/Cursors/KeyboardMouse/ArrowCursor.png";
import crosshair from "../src-tauri/resources/cursors/crosshair/textures/Cursors/KeyboardMouse/ArrowCursor.png";
import moonlight from "../src-tauri/resources/cursors/moonlight/textures/Cursors/KeyboardMouse/ArrowCursor.png";
import plasma from "../src-tauri/resources/cursors/plasma/textures/Cursors/KeyboardMouse/ArrowCursor.png";

// The bundled cursor packs from `branding/generate-cursor-presets.swift`. The
// ids match `CURSOR_PRESETS` in src-tauri/src/roblox_settings.rs.

export interface CursorPack {
   id: string;
   name: string;
   description: string;
   preview: string;
   // Where the pointer's tip sits in the 64-pixel artwork.
   hotspot: [number, number];
}

export const PACK_SIZE = 64;

export const CURSOR_PACKS: CursorPack[] = [
   { id: "plasma", name: "Plasma", description: "Dark arrow with a blue glow", preview: plasma, hotspot: [14, 14] },
   {
      id: "moonlight",
      name: "Moonlight",
      description: "Light arrow for bright games",
      preview: moonlight,
      hotspot: [14, 14],
   },
   {
      id: "classic-blue",
      name: "Classic Blue",
      description: "White arrow, blue outline",
      preview: classicBlue,
      hotspot: [14, 14],
   },
   { id: "crosshair", name: "Crosshair", description: "A ring for every pointer", preview: crosshair, hotspot: [32, 32] },
];

const PACK_FILES = import.meta.glob<string>("../src-tauri/resources/cursors/*/textures/Cursors/**/*.png", {
   eager: true,
   import: "default",
});

// The pointers a pack replaces, in the order a player meets them.
const PACK_PARTS = [
   { name: "Pointer", file: "KeyboardMouse/ArrowCursor.png" },
   { name: "Far away", file: "KeyboardMouse/ArrowFarCursor.png" },
   { name: "Text", file: "KeyboardMouse/IBeamCursor.png" },
   { name: "Turn camera", file: "mouseIconCameraOrbit.png" },
   { name: "Move camera", file: "mouseIconCameraTrack.png" },
   { name: "Zoom", file: "mouseIconCameraZoom.png" },
];

export interface PackPart {
   name: string;
   image: string;
}

export function packParts(id: string): PackPart[] {
   return PACK_PARTS.flatMap(({ name, file }) => {
      const image = PACK_FILES[`../src-tauri/resources/cursors/${id}/textures/Cursors/${file}`];

      return image ? [{ name, image }] : [];
   });
}

export function cursorPack(id: string | null): CursorPack | null {
   return CURSOR_PACKS.find((pack) => pack.id === id) ?? null;
}
