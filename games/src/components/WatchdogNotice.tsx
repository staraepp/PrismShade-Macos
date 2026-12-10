import { Warning, X } from "@phosphor-icons/react";
import { AnimatePresence, motion } from "motion/react";
import { useEffect, useState } from "react";

import { onWatchdog, type WatchdogEvent } from "../api";

export function WatchdogNotice() {
   const [event, setEvent] = useState<WatchdogEvent | null>(null);

   useEffect(() => {
      let stop: (() => void) | null = null;
      let cancelled = false;

      void onWatchdog(setEvent)
         .then((unlisten) => {
            if (cancelled) {
               unlisten();
            } else {
               stop = unlisten;
            }
         })
         .catch(() => undefined);

      return () => {
         cancelled = true;
         stop?.();
      };
   }, []);

   return (
      <AnimatePresence>
         {event !== null ? (
            <motion.aside
               key={`${event.pid}-${event.kind}`}
               className={`watchdog watchdog--${event.kind}`}
               role="alert"
               initial={{ opacity: 0, y: -14, scale: 0.97 }}
               animate={{ opacity: 1, y: 0, scale: 1 }}
               exit={{ opacity: 0, y: -10, scale: 0.98 }}
               transition={{ type: "spring", stiffness: 420, damping: 34 }}
            >
               <Warning size={18} weight="fill" aria-hidden="true" className="watchdog__icon" />
               <div className="watchdog__body">
                  <h2 className="watchdog__title">{event.kind === "quit" ? `${event.game} was quit` : `${event.game} is not drawing`}</h2>
                  <p className="watchdog__text">{event.message}</p>
               </div>
               <button type="button" className="icon-button" aria-label="Dismiss" onClick={() => setEvent(null)}>
                  <X size={16} aria-hidden="true" />
               </button>
            </motion.aside>
         ) : null}
      </AnimatePresence>
   );
}
