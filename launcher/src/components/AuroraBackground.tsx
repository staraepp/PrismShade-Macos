import { MeshGradient } from "@paper-design/shaders-react";
import { useMemo, type CSSProperties } from "react";

import { auroraPalette, hasWebGl, shaderBudget } from "../aurora";
import { useBackgroundPlaying } from "../useBackgroundPlaying";

// A slow mesh of the accent's own shades with film grain on top. It holds one still frame while
// Roblox runs, while the window is hidden and under Reduce motion, so the game keeps the GPU, and
// it draws at a capped size, smaller on low power Macs (ADR 0056).

const MAX_PIXELS = 900_000;
const SPEED = 0.1;

interface AuroraBackgroundProps {
   accent: string;
   light: boolean;
   // Intel Macs draw fewer pixels, more slowly.
   lowPower: boolean;
   // Holds the mesh where it is and stops moving it.
   still: boolean;
}

export default function AuroraBackground({ accent, light, lowPower, still }: AuroraBackgroundProps) {
   const playing = useBackgroundPlaying(still);
   const palette = useMemo(() => auroraPalette(accent, light), [accent, light]);
   const budget = shaderBudget(lowPower, MAX_PIXELS, SPEED);
   const drawn = hasWebGl();
   const fallback = {
      "--aurora-deep": palette[0],
      "--aurora-mid": palette[1],
      "--aurora-rich": palette[2],
   } as CSSProperties;

   return (
      <div className="aurora-backdrop" aria-hidden data-drawn={drawn} style={fallback}>
         {drawn ? (
            <MeshGradient
               className="aurora-shader"
               colors={[...palette]}
               distortion={0.9}
               swirl={0.45}
               grainMixer={0.3}
               grainOverlay={0.14}
               speed={playing ? budget.speed : 0}
               maxPixelCount={budget.maxPixelCount}
            />
         ) : null}
         <div className="aurora-veil" />
      </div>
   );
}
