// Settings saved one change at a time. Each change builds on the last one asked
// for, not on what was last read back from disk: a read-back that arrives while
// a later save still waits describes an older state, so it is taken only once
// every save has finished, saved or not.
export class LatestChanges<T extends object> {
   private wanted: T;
   private waiting = 0;

   constructor(initial: T) {
      this.wanted = initial;
   }

   get value(): T {
      return this.wanted;
   }

   /** Records a change and returns the whole value to save. */
   ask(changes: Partial<T>): T {
      this.wanted = { ...this.wanted, ...changes };
      this.waiting += 1;

      return this.wanted;
   }

   /** One save finished; true once none is waiting. */
   finished(): boolean {
      this.waiting = Math.max(0, this.waiting - 1);

      return this.waiting === 0;
   }

   /** Takes a value read back from disk unless a save is waiting. */
   read(value: T): boolean {
      if (this.waiting > 0) {
         return false;
      }

      this.wanted = value;

      return true;
   }
}
