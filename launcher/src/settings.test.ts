import { afterEach, describe, expect, it, vi } from "vitest";

import { DEFAULT_SETTINGS, loadSettings, saveSettings } from "./settings";

describe("saveSettings", () => {
   afterEach(() => vi.unstubAllGlobals());

   it("reports a write the storage refuses instead of throwing", () => {
      vi.stubGlobal("localStorage", {
         getItem: () => null,
         setItem: () => {
            throw new DOMException("The quota has been exceeded.", "QuotaExceededError");
         },
      });

      expect(saveSettings(DEFAULT_SETTINGS)).toBe(false);
   });

   it("reports a write that went through, which loads back", () => {
      const stored = new Map<string, string>();

      vi.stubGlobal("localStorage", {
         getItem: (key: string) => stored.get(key) ?? null,
         setItem: (key: string, value: string) => void stored.set(key, value),
      });

      expect(saveSettings({ ...DEFAULT_SETTINGS, accent: "#c98512" })).toBe(true);
      expect(loadSettings().accent).toBe("#c98512");
   });
});

describe("the Aurora background", () => {
   afterEach(() => vi.unstubAllGlobals());

   function storeSettings(stored: unknown) {
      vi.stubGlobal("localStorage", {
         getItem: () => JSON.stringify(stored),
         setItem: () => undefined,
      });
   }

   it("is what a first run starts with", () => {
      expect(DEFAULT_SETTINGS.background).toBe("aurora");
   });

   it("loads back when it was saved", () => {
      storeSettings({ background: "aurora", version: 2 });

      expect(loadSettings().background).toBe("aurora");
   });

   it("leaves a saved Glass choice alone", () => {
      storeSettings({ background: "glass", version: 2 });

      expect(loadSettings().background).toBe("glass");
   });

   it("falls back to the default for a background the launcher does not offer", () => {
      storeSettings({ background: "fireworks", version: 2 });

      expect(loadSettings().background).toBe(DEFAULT_SETTINGS.background);
   });
});
