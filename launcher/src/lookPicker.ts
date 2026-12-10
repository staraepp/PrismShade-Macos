import type { CatalogEffect, LookEffect } from "./api";

// What one row of the picker adds: a technique of an effect the renderer has loaded, or
// a whole effect it has not, as the overlay's Add popup lists techniques.
export interface PickerChoice {
   effect: CatalogEffect;
   technique: number | null;
   label: string;
   blocked: string;
}

// Techniques already in the look are left out; an effect that loaded with none left to
// add has no row. One not loaded yet is one row, by file.
export function pickerChoices(catalog: CatalogEffect[], listed: LookEffect[], filter: string): PickerChoice[] {
   const inLook = new Set(listed.map((row) => row.technique));
   const choices: PickerChoice[] = [];

   for (const effect of catalog) {
      const loaded = effect.status === "ready" || effect.techniques.length > 0;

      if (!loaded) {
         choices.push({ effect, technique: null, label: "", blocked: "" });
         continue;
      }

      for (const technique of effect.techniques) {
         if (!inLook.has(technique.technique)) {
            choices.push({ effect, technique: technique.technique, label: technique.label, blocked: technique.blocked });
         }
      }
   }

   return choices.filter((choice) => matchesFilter(choice, filter));
}

export function matchesFilter(choice: PickerChoice, filter: string): boolean {
   const words = filter.trim().toLowerCase().split(/\s+/).filter((word) => word !== "");
   const text = `${choice.effect.file} ${choice.label}`.toLowerCase();

   return words.every((word) => text.includes(word));
}
