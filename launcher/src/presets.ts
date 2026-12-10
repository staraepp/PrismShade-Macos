const LISTED_EFFECTS = 3;

export function effectSummary(effects: string[]): string {
   if (effects.length === 0) {
      return "No effects turned on.";
   }

   const count = effects.length === 1 ? "1 effect" : `${effects.length} effects`;
   const listed = effects.slice(0, LISTED_EFFECTS).join(", ");
   const remaining = effects.length - LISTED_EFFECTS;
   const more = remaining > 0 ? ` and ${remaining} more` : "";

   return `${count}: ${listed}${more}`;
}

export function missingEffectsNote(files: string[]): string {
   const names = files.join(", ");
   const pronoun = files.length === 1 ? "it" : "them";

   return `Can't find ${names}. Put ${pronoun} in the Shaders folder to turn ${pronoun} on.`;
}
