import { useEffect, useState } from "react";

import { readRobloxFont } from "./api";
import { loadFontFace } from "./look";

// The font chosen for Roblox, loaded into the launcher so pages can show it.
export const ROBLOX_FONT_FAMILY = "PrismShade Roblox Font";

export function fontDisplayName(fileName: string): string {
   return fileName.replace(/\.(ttf|otf)$/i, "");
}

// Whether ROBLOX_FONT_FAMILY currently holds the chosen font. `revision`
// changes whenever a new file is chosen, even one with the same name.
export function useRobloxFontFace(font: string | null, revision: number): boolean {
   const [ready, setReady] = useState(false);

   useEffect(() => {
      let face: FontFace | null = null;
      let cancelled = false;

      setReady(false);

      if (font === null) {
         return undefined;
      }

      readRobloxFont()
         .then(async (dataUrl) => {
            if (dataUrl === null || cancelled) {
               return;
            }

            const loaded = await loadFontFace(ROBLOX_FONT_FAMILY, dataUrl);

            if (cancelled) {
               document.fonts.delete(loaded);
               return;
            }

            face = loaded;
            setReady(true);
         })
         .catch(() => setReady(false));

      return () => {
         cancelled = true;

         if (face !== null) {
            document.fonts.delete(face);
         }
      };
   }, [font, revision]);

   return ready;
}
