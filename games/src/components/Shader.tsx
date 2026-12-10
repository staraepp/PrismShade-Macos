import { GrainGradient, MeshGradient } from "@paper-design/shaders-react";

import { hasWebGl, PALETTES, shaderBudget, useAppearance, useWindowVisible } from "../appearance";
import { toCss, type Rgb } from "../colour";

const BACKDROP_SPEED = 0.1;
const AURORA_SPEED = 0.35;

// The ambient background behind the whole app: a slow mesh of the accent's deep blues.
export function Backdrop() {
   const { accent, animated, backdrop, light } = useAppearance();
   const budget = shaderBudget(light, 900_000, BACKDROP_SPEED);
   const visible = useWindowVisible();
   const drawn = backdrop && hasWebGl();

   return (
      <div className="backdrop" aria-hidden="true" data-drawn={drawn}>
         {drawn ? (
            <MeshGradient
               className="backdrop__shader"
               colors={[...PALETTES[accent]]}
               distortion={0.9}
               swirl={0.45}
               grainMixer={0.25}
               grainOverlay={0.12}
               speed={animated && visible ? budget.speed : 0}
               maxPixelCount={budget.maxPixelCount}
            />
         ) : null}
         <div className="backdrop__veil" />
      </div>
   );
}

function shade({ r, g, b }: Rgb, amount: number): string {
   const scale = (channel: number) => Math.max(0, Math.min(255, Math.round(channel * amount)));

   return `rgb(${scale(r)}, ${scale(g)}, ${scale(b)})`;
}

interface AuroraProps {
   colour: Rgb;
   className?: string;
   // A calmer variant for smaller surfaces.
   quiet?: boolean;
}

// Grainy flowing light in a game's own colour, for banners and page headers.
export function Aurora({ colour, className, quiet = false }: AuroraProps) {
   const { animated, light } = useAppearance();
   const budget = shaderBudget(light, 700_000, AURORA_SPEED);
   const visible = useWindowVisible();

   if (!hasWebGl()) {
      return <div className={`aurora aurora--static ${className ?? ""}`} style={{ background: toCss(colour, 0.35) }} />;
   }

   return (
      <GrainGradient
         className={`aurora ${className ?? ""}`}
         colorBack={shade(colour, 0.14)}
         colors={[shade(colour, 0.65), shade(colour, 1.05), shade(colour, 1.5)]}
         softness={1}
         intensity={quiet ? 0.55 : 0.75}
         noise={0.18}
         shape="wave"
         speed={animated && visible ? budget.speed : 0}
         scale={1.25}
         maxPixelCount={budget.maxPixelCount}
      />
   );
}

// The bold shader panel on the left of the installer and the welcome tour.
export function Panel() {
   const { accent, animated, light } = useAppearance();
   const budget = shaderBudget(light, 600_000, 0.25);
   const visible = useWindowVisible();
   const [, deep, mid] = PALETTES[accent];

   if (!hasWebGl()) {
      return <div className="panel panel--static" aria-hidden="true" />;
   }

   return (
      <GrainGradient
         className="panel"
         aria-hidden="true"
         colorBack={deep}
         colors={[deep, mid, mid]}
         softness={1}
         intensity={0.9}
         noise={0.16}
         shape="wave"
         speed={animated && visible ? budget.speed : 0}
         scale={0.9}
         maxPixelCount={budget.maxPixelCount}
      />
   );
}
