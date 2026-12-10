import type { LookEffect } from "./api";

// The effects the clip editor's look panel lists. The list is asked for when a look is
// set and again after a change that moves states, and again while an effect loads.
// An effect added to the look is asked about again this many times, at the retry pace,
// before the listing stops waiting for it to load.
const ADDED_EFFECT_ASKS = 300;

export class LookListing {
   private open = true;
   // Effects added to the look whose techniques have not been listed yet, and how many
   // times each has been asked about.
   private added = new Map<number, number>();
   // Counts the looks listed. An answer only counts for the look it was asked about: one that
   // comes back after the look changed lists effects of the old look, whose numbers the
   // changes sent from the panel would then apply to the new one.
   private generation = 0;
   private timer: ReturnType<typeof setTimeout> | undefined;

   constructor(
      private readonly fetchList: () => Promise<LookEffect[]>,
      private readonly show: (effects: LookEffect[]) => void,
      private readonly fail: (reason: unknown) => void,
      private readonly retryMs: number,
   ) {}

   /** Lists the look now set. */
   restart(): void {
      this.open = true;
      this.generation += 1;
      this.added.clear();
      this.ask();
   }

   /** Keeps listing until effect `effect`, just added, is in the list. */
   expect(effect: number): void {
      this.added.set(effect, 0);
      this.ask();
   }

   /** Lists again. */
   ask(): void {
      clearTimeout(this.timer);

      const asked = this.generation;

      this.fetchList()
         .then((listed) => {
            if (!this.open || asked !== this.generation) {
               return;
            }

            this.show(listed);

            for (const [effect, asks] of this.added) {
               const arrived = listed.some((row) => row.effect === effect);

               if (arrived || asks >= ADDED_EFFECT_ASKS) {
                  this.added.delete(effect);
               } else {
                  this.added.set(effect, asks + 1);
               }
            }

            const loading = listed.some((effect) => effect.status === "loading") || this.added.size > 0;

            if (loading) {
               this.timer = setTimeout(() => this.ask(), this.retryMs);
            }
         })
         .catch((reason: unknown) => {
            if (this.open && asked === this.generation) {
               this.fail(reason);
            }
         });
   }

   /** Stops listing, as the panel closes. */
   close(): void {
      this.open = false;
      this.added.clear();
      clearTimeout(this.timer);
   }
}
