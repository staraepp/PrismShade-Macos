import type { CatalogPack, ImportedEffects, PresetList } from "./api";

export function effectCount(effects: number): string {
   return effects === 1 ? "1 effect" : `${effects} effects`;
}

export function importedMessage({ folder, effects, updated }: ImportedEffects): string {
   const done = updated ? "Updated" : "Imported";

   return `${done} ${folder}, ${effectCount(effects)}. They show in the overlay the next time Roblox opens, or after Reload on its Home.`;
}

// The packs that bring effects a preset names but the Shaders folder lacks.
export function packsForMissingEffects(catalog: CatalogPack[], missing: string[]): CatalogPack[] {
   return catalog.filter(
      (pack) => pack.state !== "ready" && pack.state !== "changed" && missing.some((file) => pack.effects.includes(file)),
   );
}

export interface PresetNeed {
   packs: CatalogPack[];
   // The presets that name effects the packs bring.
   presetNames: string[];
   // The preset in use is one of them.
   activeNeedsThem: boolean;
}

// What the catalog could fetch for the presets, or null when nothing is missing that it has.
export function presetNeed(catalog: CatalogPack[], presets: PresetList | null, scope: "active" | "all"): PresetNeed | null {
   if (presets === null) {
      return null;
   }

   const considered = presets.presets.filter((preset) => scope === "all" || preset.active);
   const missing = considered.flatMap((preset) => preset.missingEffects);
   const packs = packsForMissingEffects(catalog, missing);

   if (packs.length === 0) {
      return null;
   }

   const bringsMissing = (preset: { missingEffects: string[] }) =>
      packs.some((pack) => preset.missingEffects.some((file) => pack.effects.includes(file)));
   const needing = considered.filter(bringsMissing);

   return {
      packs,
      presetNames: needing.map((preset) => preset.name),
      activeNeedsThem: needing.some((preset) => preset.active),
   };
}

export function packNames(packs: CatalogPack[]): string {
   const names = packs.map((pack) => pack.name);

   return names.length <= 2 ? names.join(" and ") : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}

// What the card says about a pack, beyond its summary.
export function catalogStateNote(pack: CatalogPack): string | null {
   switch (pack.state) {
      case "missing":
         return null;
      case "partial":
         return `Some files are missing: ${pack.missingFiles.join(", ")}.`;
      case "changed": {
         const count = pack.changedFiles.length === 1 ? "1 file differs" : `${pack.changedFiles.length} files differ`;

         return `${count} from the release: ${pack.changedFiles.join(", ")}. Repair keeps your copy in Backups.`;
      }
      case "ready":
         // The Installed tag says it.
         return null;
   }
}

// The button a pack's row offers, or null when nothing is left to do.
export function catalogActionLabel(pack: CatalogPack): string | null {
   switch (pack.state) {
      case "missing":
         return `Get ${pack.name}`;
      case "partial":
         return `Finish ${pack.name}`;
      case "changed":
         return "Repair";
      case "ready":
         return null;
   }
}

// The title of the prompt for effects a preset needs.
export function needTitle(need: PresetNeed, scope: "active" | "all"): string {
   const names = packNames(need.packs);

   if (scope === "active") {
      return `Your preset needs ${names}`;
   }

   return need.presetNames.length === 1 ? `${need.presetNames[0]} needs ${names}` : `Some presets need ${names}`;
}
