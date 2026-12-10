import { useEffect, useState } from "react";

// Whether a moving background may play: not while it is held still (Roblox
// runs), not while the window is hidden, and not under Reduce motion.
export function useBackgroundPlaying(still: boolean): boolean {
   const [hidden, setHidden] = useState(document.hidden);
   const [reducedMotion] = useState(() => window.matchMedia("(prefers-reduced-motion: reduce)"));
   const [reduced, setReduced] = useState(reducedMotion.matches);

   useEffect(() => {
      const visibilityChanged = () => setHidden(document.hidden);
      const motionChanged = () => setReduced(reducedMotion.matches);

      document.addEventListener("visibilitychange", visibilityChanged);
      reducedMotion.addEventListener("change", motionChanged);

      return () => {
         document.removeEventListener("visibilitychange", visibilityChanged);
         reducedMotion.removeEventListener("change", motionChanged);
      };
   }, [reducedMotion]);

   return !still && !hidden && !reduced;
}
