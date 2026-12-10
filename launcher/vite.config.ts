import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Tauri loads the dev server on a fixed port and the production build from
// out/, beside the other build products.
export default defineConfig({
   plugins: [react()],
   clearScreen: false,
   server: {
      port: 1420,
      strictPort: true,
   },
   build: {
      outDir: "../out/launcher/dist",
      emptyOutDir: true,
      target: "safari17",
   },
});
