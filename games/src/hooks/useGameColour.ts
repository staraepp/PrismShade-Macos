import { useEffect, useState } from "react";

import { colourFromName, colourOfImage, type Rgb } from "../colour";

// The colour a game's tile and banner are tinted with: its icon's dominant colour once read, the
// name-derived colour before that and for games without an icon.
export function useGameColour(name: string, iconSource: string | null): Rgb {
   const [fromIcon, setFromIcon] = useState<{ source: string; colour: Rgb } | null>(null);

   useEffect(() => {
      if (iconSource === null) {
         return;
      }

      let current = true;

      void colourOfImage(iconSource).then((colour) => {
         if (current) {
            setFromIcon({ source: iconSource, colour });
         }
      });

      return () => {
         current = false;
      };
   }, [iconSource]);

   return fromIcon !== null && fromIcon.source === iconSource ? fromIcon.colour : colourFromName(name);
}
