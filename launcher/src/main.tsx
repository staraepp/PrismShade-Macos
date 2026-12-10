import { LazyMotion, MotionConfig } from "motion/react";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";

import App from "./App";
import { applyLook } from "./look";
import { loadSettings } from "./settings";
import "./styles.css";

// The animation features arrive after the first render, so the window paints without them.
const loadMotionFeatures = () => import("./motionFeatures").then((module) => module.default);

async function start() {
   const isBrowserPreview = import.meta.env.DEV && !("__TAURI_INTERNALS__" in window);

   if (isBrowserPreview) {
      const { installPreview } = await import("./devPreview");
      installPreview(new URLSearchParams(window.location.search).get("preview") ?? "ready");
   }

   applyLook(loadSettings(), {});

   createRoot(document.getElementById("root")!).render(
      <StrictMode>
         <MotionConfig reducedMotion="user">
            <LazyMotion features={loadMotionFeatures} strict>
               <App />
            </LazyMotion>
         </MotionConfig>
      </StrictMode>,
   );
}

void start();
