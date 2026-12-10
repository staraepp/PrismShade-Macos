import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Tauri loads the dev server on a fixed port, different from the Roblox launcher's, and the
// production build from out/, beside the other build products.
export default defineConfig({
   plugins: [react()],
   clearScreen: false,
   server: {
      port: 1421,
      strictPort: true,
   },
   build: {
      outDir: "../out/games/dist",
      emptyOutDir: true,
      target: "safari17",
   },
});
