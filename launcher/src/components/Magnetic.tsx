import * as m from "motion/react-m";
import type { ReactNode } from "react";

import { useMagnet } from "../pointerMotion";

// Leans its button a few pixels towards the pointer while it is near. The padding in .magnetic
// widens the area that notices the pointer without moving the layout.
export default function Magnetic({ children }: { children: ReactNode }) {
   const { style, handlers } = useMagnet();

   return (
      <m.span className="magnetic" style={style} {...handlers}>
         {children}
      </m.span>
   );
}
