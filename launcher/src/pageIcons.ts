import {
   Cursor,
   FilmStrip,
   GearSix,
   House,
   Keyboard,
   Lifebuoy,
   Palette,
   PuzzlePiece,
   SlidersHorizontal,
   Stack,
   TextAa,
   type Icon,
} from "@phosphor-icons/react";

// One flat icon per page, shared by the sidebar, the page headers and Home's tiles.
export const PAGE_ICONS = {
   home: House,
   presets: Stack,
   clips: FilmStrip,
   cursor: Cursor,
   font: TextAa,
   gameSettings: SlidersHorizontal,
   mods: PuzzlePiece,
   appearance: Palette,
   settings: GearSix,
   help: Lifebuoy,
   overlay: Keyboard,
} satisfies Record<string, Icon>;
