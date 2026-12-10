import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { DEFAULT_SETTINGS, type LauncherSettings } from "./settings";

vi.mock("@tauri-apps/api/window", () => ({
   getCurrentWindow: () => ({ setTheme: async () => undefined }),
}));

const FONT_A = "data:font/ttf;base64,QUFB";
const FONT_B = "data:font/ttf;base64,QkJC";
const CUSTOM_FONT: LauncherSettings = { ...DEFAULT_SETTINGS, font: "custom", cursor: "system" };
const SYSTEM_FONT: LauncherSettings = { ...DEFAULT_SETTINGS, font: "system", cursor: "system" };

// A FontFace whose load finishes when the test says, named by its bytes.
class HeldFontFace {
   static held = new Map<string, { finish: () => void; fail: () => void }>();

   readonly name: string;
   private readonly loaded: Promise<void>;

   constructor(_family: string, bytes: ArrayBuffer) {
      this.name = new TextDecoder().decode(bytes);
      this.loaded = new Promise((resolve, reject) => {
         HeldFontFace.held.set(this.name, { finish: resolve, fail: () => reject(new Error("bad font")) });
      });
   }

   load(): Promise<void> {
      return this.loaded;
   }
}

async function settle() {
   for (let turn = 0; turn < 5; turn += 1) {
      await Promise.resolve();
   }
}

describe("applyLook fonts", () => {
   const fonts = new Set<HeldFontFace>();
   const root = { dataset: {} as Record<string, string>, style: { setProperty: () => undefined } };

   beforeEach(() => {
      vi.resetModules();
      fonts.clear();
      root.dataset = {};
      HeldFontFace.held.clear();
      vi.stubGlobal("window", {
         matchMedia: () => ({ matches: false, addEventListener: () => undefined, removeEventListener: () => undefined }),
      });
      vi.stubGlobal("CSS", { supports: () => true });
      vi.stubGlobal("document", { documentElement: root, fonts });
      vi.stubGlobal("FontFace", HeldFontFace);
   });

   afterEach(() => vi.unstubAllGlobals());

   it("keeps the newest font when an older one finishes loading after it", async () => {
      const { applyLook } = await import("./look");

      applyLook(CUSTOM_FONT, { font: FONT_A });
      applyLook(CUSTOM_FONT, { font: FONT_B });
      HeldFontFace.held.get("BBB")!.finish();
      await settle();
      HeldFontFace.held.get("AAA")!.finish();
      await settle();

      expect([...fonts].map((face) => face.name)).toEqual(["BBB"]);
   });

   it("adds no font that finishes loading after the custom font was turned off", async () => {
      const { applyLook } = await import("./look");

      applyLook(CUSTOM_FONT, { font: FONT_A });
      applyLook(SYSTEM_FONT, {});
      HeldFontFace.held.get("AAA")!.finish();
      await settle();

      expect(fonts.size).toBe(0);
      expect(root.dataset.font).toBe("system");
   });

   it("lets an older font that fails to load leave the newer choice alone", async () => {
      const { applyLook } = await import("./look");

      applyLook(CUSTOM_FONT, { font: FONT_A });
      applyLook(CUSTOM_FONT, { font: FONT_B });
      HeldFontFace.held.get("BBB")!.finish();
      HeldFontFace.held.get("AAA")!.fail();
      await settle();

      expect(root.dataset.font).toBe("custom");
      expect([...fonts].map((face) => face.name)).toEqual(["BBB"]);
   });
});
