// A save that waits until changes pause. Leaving the editor saves a waiting
// change at once, before its preview closes, so the change is neither lost nor
// sent after the preview has gone.
export class PendingSave {
   private timer: ReturnType<typeof setTimeout> | undefined;
   private action: (() => Promise<void>) | null = null;

   get waiting(): boolean {
      return this.action !== null;
   }

   /** Runs `action` once `delayMs` pass without another change. */
   schedule(action: () => Promise<void>, delayMs: number): void {
      this.cancel();
      this.action = action;
      this.timer = setTimeout(() => void this.flush(), delayMs);
   }

   /** Runs a waiting save now. */
   flush(): Promise<void> {
      const action = this.action;

      this.cancel();

      return action === null ? Promise.resolve() : action();
   }

   cancel(): void {
      clearTimeout(this.timer);
      this.timer = undefined;
      this.action = null;
   }
}
