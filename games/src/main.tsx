import { StrictMode } from "react";
import { createRoot } from "react-dom/client";

import App from "./App";
import "@fontsource-variable/geist";
import "@fontsource-variable/geist-mono";
import "./styles.css";

async function start() {
   const isBrowserPreview = import.meta.env.DEV && !("__TAURI_INTERNALS__" in window);

   let demo: React.ReactNode = null;

   if (isBrowserPreview) {
      const { installPreview } = await import("./devPreview");
      const { DemoBar } = await import("./DemoBar");

      installPreview(new URLSearchParams(window.location.search).get("preview") ?? "library");
      demo = <DemoBar />;
   }

   createRoot(document.getElementById("root")!).render(
      <StrictMode>
         <App />
         {demo}
      </StrictMode>,
   );
}

void start();
