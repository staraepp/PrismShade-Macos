import { PendingSave } from "./pendingSave";

// The clip preview the Clips page has open, and the save its look waits on.
// However the editor is left, by its Back button or by leaving the page, a
// waiting look is saved before the preview closes. Only the newest opening
// owns the preview: one that finishes after a newer opening, or after the page
// has gone, is closed by its own session, which leaves a newer one open.
export class PreviewOwner {
   readonly lookSave = new PendingSave();
   private session: number | null = null;
   private openings = 0;

   constructor(private readonly closeSession: (session: number) => Promise<void>) {}

   /** The preview `opening` resolves to, or null when it no longer has an owner. */
   async open<T extends { session: number }>(opening: Promise<T>): Promise<T | null> {
      const asked = ++this.openings;
      const timeline = await opening;

      if (asked !== this.openings) {
         void this.closeSession(timeline.session);

         return null;
      }

      this.session = timeline.session;

      return timeline;
   }

   release(): Promise<void> {
      const session = this.session;

      this.session = null;
      this.openings += 1;

      const saved = this.lookSave.flush();

      return session === null ? saved : saved.finally(() => this.closeSession(session));
   }
}
