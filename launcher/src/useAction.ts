import { useState } from "react";

// Runs one change at a time for a page and keeps its error, so every page
// reports failures the same way.
export function useAction() {
   const [pending, setPending] = useState<string | null>(null);
   const [error, setError] = useState<string | null>(null);

   async function run(key: string, action: () => Promise<void>) {
      setPending(key);
      setError(null);

      try {
         await action();
      } catch (reason) {
         setError(String(reason));
      } finally {
         setPending(null);
      }
   }

   return { run, pending, error };
}
