import { useState } from "react";

import { setPersistentMode, type Failure } from "./api";
import { asFailure } from "./persistentMode";

// Turns persistent mode on or off, which takes a few seconds, and keeps the failure to show. The
// overview is read again afterwards, whatever happened, so the page shows what is true.
export function usePersistentMode(onChanged: () => Promise<void>) {
   const [pending, setPending] = useState(false);
   const [failure, setFailure] = useState<Failure | null>(null);

   async function change(enabled: boolean) {
      setPending(true);
      setFailure(null);

      try {
         await setPersistentMode(enabled);
      } catch (reason) {
         setFailure(asFailure(reason));
      } finally {
         setPending(false);
      }

      await onChanged();
   }

   return { pending, failure, change };
}
