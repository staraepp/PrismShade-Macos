import { describe, expect, it } from "vitest";

import type { CatalogEffect, LookEffect } from "./api";
import { pickerChoices } from "./lookPicker";

function listed(technique: number, effect: number): LookEffect {
   return { technique, label: "", tooltip: "", file: "", effect, enabled: true, status: "ready", problem: null, settings: null };
}

const CATALOG: CatalogEffect[] = [
   {
      effect: 1,
      file: "UIMask.fx",
      status: "ready",
      problem: null,
      techniques: [
         { technique: 10, label: "UIMask_Top", enabled: true, blocked: "" },
         { technique: 11, label: "UIMask_Bottom", enabled: false, blocked: "" },
      ],
   },
   { effect: 2, file: "AdaptiveFog.fx", status: "skipped", problem: null, techniques: [] },
   { effect: 3, file: "Broken.fx", status: "failed", problem: "syntax error", techniques: [] },
   { effect: 4, file: "SnowScape.fx", status: "ready", problem: null, techniques: [{ technique: 40, label: "OS_SnowScape", enabled: false, blocked: "crashes the GPU" }] },
];

describe("pickerChoices", () => {
   it("lists a loaded effect's techniques one by one, leaving out those in the look", () => {
      const choices = pickerChoices(CATALOG, [listed(10, 1)], "");

      expect(choices.map((choice) => [choice.effect.file, choice.technique, choice.label])).toEqual([
         ["UIMask.fx", 11, "UIMask_Bottom"],
         ["AdaptiveFog.fx", null, ""],
         ["Broken.fx", null, ""],
         ["SnowScape.fx", 40, "OS_SnowScape"],
      ]);
   });

   it("drops a loaded effect whose every technique is in the look", () => {
      const choices = pickerChoices(CATALOG, [listed(10, 1), listed(11, 1)], "");

      expect(choices.some((choice) => choice.effect.file === "UIMask.fx")).toBe(false);
   });

   it("keeps a technique's blocked reason", () => {
      const snow = pickerChoices(CATALOG, [], "snow");

      expect(snow).toHaveLength(1);
      expect(snow[0].blocked).toBe("crashes the GPU");
   });

   it("matches every word of the search against the file and technique names", () => {
      expect(pickerChoices(CATALOG, [], "uimask bottom").map((choice) => choice.technique)).toEqual([11]);
      expect(pickerChoices(CATALOG, [], "fog").map((choice) => choice.effect.file)).toEqual(["AdaptiveFog.fx"]);
      expect(pickerChoices(CATALOG, [], "nothing here")).toEqual([]);
   });
});
