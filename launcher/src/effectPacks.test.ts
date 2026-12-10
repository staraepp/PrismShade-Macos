import { describe, expect, it } from "vitest";

import type { CatalogPack, PresetList } from "./api";
import { catalogActionLabel, catalogStateNote, needTitle, packNames, packsForMissingEffects, presetNeed } from "./effectPacks";

function pack(changes: Partial<CatalogPack> = {}): CatalogPack {
   return {
      id: "quint",
      name: "qUINT",
      author: "Marty McFly",
      summary: "Reflections and occlusion.",
      licence: "All rights reserved.",
      sourceUrl: "https://github.com/martymcmodding/qUINT",
      effects: ["qUINT_ssr.fx", "qUINT_mxao.fx"],
      state: "missing",
      missingFiles: ["qUINT_ssr.fx", "qUINT_mxao.fx"],
      changedFiles: [],
      ...changes,
   };
}

function presets(active: string[], other: string[]): PresetList {
   return {
      folder: "/presets",
      hasConfig: true,
      active: "/presets/Active.ini",
      presets: [
         { name: "Active", path: "/presets/Active.ini", effects: [], missingEffects: active, active: true, modified: 0 },
         { name: "Other", path: "/presets/Other.ini", effects: [], missingEffects: other, active: false, modified: 0 },
      ],
   };
}

describe("packsForMissingEffects", () => {
   it("finds the pack that brings a missing effect", () => {
      expect(packsForMissingEffects([pack()], ["qUINT_ssr.fx"]).map((found) => found.id)).toEqual(["quint"]);
   });

   it("ignores effects no pack brings", () => {
      expect(packsForMissingEffects([pack()], ["Zeal_RimLight (1).fx"])).toEqual([]);
   });

   it("leaves out a pack that is already installed, even when its files differ", () => {
      for (const state of ["ready", "changed"] as const) {
         expect(packsForMissingEffects([pack({ state })], ["qUINT_ssr.fx"])).toEqual([]);
      }
   });

   it("keeps a half-installed pack", () => {
      expect(packsForMissingEffects([pack({ state: "partial" })], ["qUINT_mxao.fx"])).toHaveLength(1);
   });
});

describe("presetNeed", () => {
   it("is null before presets load, or when nothing is missing", () => {
      expect(presetNeed([pack()], null, "all")).toBeNull();
      expect(presetNeed([pack()], presets([], []), "all")).toBeNull();
   });

   it("looks only at the preset in use for the Home card", () => {
      expect(presetNeed([pack()], presets([], ["qUINT_ssr.fx"]), "active")).toBeNull();

      const need = presetNeed([pack()], presets(["qUINT_ssr.fx"], []), "active");

      expect(need?.presetNames).toEqual(["Active"]);
      expect(need?.activeNeedsThem).toBe(true);
   });

   it("lists every preset that needs the pack on the Presets page", () => {
      const need = presetNeed([pack()], presets([], ["qUINT_mxao.fx"]), "all");

      expect(need?.presetNames).toEqual(["Other"]);
      expect(need?.activeNeedsThem).toBe(false);
   });
});

describe("packNames", () => {
   it("joins names the way a sentence does", () => {
      const named = (name: string) => pack({ name });

      expect(packNames([named("qUINT")])).toBe("qUINT");
      expect(packNames([named("qUINT"), named("iMMERSE")])).toBe("qUINT and iMMERSE");
      expect(packNames([named("A"), named("B"), named("C")])).toBe("A, B and C");
   });
});

describe("catalog wording", () => {
   it("names the action for each state", () => {
      expect(catalogActionLabel(pack({ state: "missing" }))).toBe("Get qUINT");
      expect(catalogActionLabel(pack({ state: "partial" }))).toBe("Finish qUINT");
      expect(catalogActionLabel(pack({ state: "changed" }))).toBe("Repair");
      expect(catalogActionLabel(pack({ state: "ready" }))).toBeNull();
   });

   it("says which files are missing or differ, and that a repair keeps the copy", () => {
      expect(catalogStateNote(pack({ state: "partial", missingFiles: ["qUINT_common.fxh"] }))).toContain("qUINT_common.fxh");

      const changed = catalogStateNote(pack({ state: "changed", changedFiles: ["qUINT/qUINT_sharp.fx"] }));

      expect(changed).toContain("1 file differs");
      expect(changed).toContain("qUINT/qUINT_sharp.fx");
      expect(changed).toContain("Backups");
   });

   it("has nothing to add for a pack that is not installed, or one installed as released", () => {
      expect(catalogStateNote(pack())).toBeNull();
      expect(catalogStateNote(pack({ state: "ready" }))).toBeNull();
   });
});

describe("needTitle", () => {
   it("speaks of the preset in use on Home and names presets on the Presets page", () => {
      const catalog = [pack()];
      const active = presetNeed(catalog, presets(["qUINT_ssr.fx"], []), "active");
      const other = presetNeed(catalog, presets([], ["qUINT_mxao.fx"]), "all");
      const both = presetNeed(catalog, presets(["qUINT_ssr.fx"], ["qUINT_mxao.fx"]), "all");

      expect(needTitle(active!, "active")).toBe("Your preset needs qUINT");
      expect(needTitle(other!, "all")).toBe("Other needs qUINT");
      expect(needTitle(both!, "all")).toBe("Some presets need qUINT");
   });
});
