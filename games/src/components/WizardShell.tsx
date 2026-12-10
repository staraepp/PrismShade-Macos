import { Check } from "@phosphor-icons/react";
import { AnimatePresence, motion } from "motion/react";
import { useId } from "react";

import { Logo } from "./Logo";
import { Panel } from "./Shader";

interface WizardShellProps {
   steps: readonly string[];
   step: number;
   // Changes whenever the content on the right should transition, even within one step.
   contentKey: string;
   label: string;
   overlay?: boolean;
   children: React.ReactNode;
}

const SPRING = { type: "spring", stiffness: 520, damping: 40 } as const;

export function WizardShell({ steps, step, contentKey, label, overlay = false, children }: WizardShellProps) {
   const marker = useId();

   return (
      <div className={`wizard${overlay ? " wizard--overlay" : ""}`} role={overlay ? "dialog" : undefined} aria-modal={overlay || undefined} aria-label={label}>
         <div className="wizard__drag" data-tauri-drag-region />
         <aside className="wizard__side">
            <Panel />
            <div className="wizard__brand">
               <motion.div initial={{ opacity: 0, scale: 0.8, rotate: -13 }} animate={{ opacity: 1, scale: 1, rotate: 0 }} transition={{ type: "spring", stiffness: 180, damping: 18 }}>
                  <Logo size={60} />
               </motion.div>
               <p className="wizard__name">PrismShade</p>
               <p className="wizard__product">Games</p>
            </div>
            <ol className="steps" aria-label="Progress">
               {steps.map((name, index) => (
                  <li key={name} className={`steps__item${index === step ? " steps__item--on" : index < step ? " steps__item--done" : ""}`} aria-current={index === step ? "step" : undefined}>
                     <span className="steps__mark" aria-hidden="true">
                        {index === step ? <motion.span className="steps__ring" layoutId={marker} transition={SPRING} /> : null}
                        <AnimatePresence mode="wait" initial={false}>
                           <motion.span
                              key={index < step ? "done" : "num"}
                              className="steps__glyph"
                              initial={{ opacity: 0, scale: 0.5 }}
                              animate={{ opacity: 1, scale: 1 }}
                              exit={{ opacity: 0, scale: 0.5 }}
                              transition={{ duration: 0.14 }}
                           >
                              {index < step ? <Check size={11} weight="bold" /> : index + 1}
                           </motion.span>
                        </AnimatePresence>
                     </span>
                     {name}
                  </li>
               ))}
            </ol>
         </aside>
         <section className="wizard__main">
            <AnimatePresence mode="wait" initial={false}>
               <motion.div
                  key={contentKey}
                  className="wizard__content"
                  initial={{ opacity: 0, x: 28, filter: "blur(6px)" }}
                  animate={{ opacity: 1, x: 0, filter: "blur(0px)" }}
                  exit={{ opacity: 0, x: -28, filter: "blur(6px)" }}
                  transition={{ duration: 0.24, ease: [0.22, 1, 0.36, 1] }}
               >
                  {children}
               </motion.div>
            </AnimatePresence>
         </section>
      </div>
   );
}

// A tick that draws itself, used when something finishes.
export function DrawnCheck() {
   return (
      <span className="done-mark" aria-hidden="true">
         <svg viewBox="0 0 48 48" width="48" height="48" fill="none">
            <motion.rect x="5" y="5" width="38" height="38" rx="9" stroke="currentColor" strokeWidth="2" initial={{ pathLength: 0 }} animate={{ pathLength: 1 }} transition={{ duration: 0.55, ease: "easeOut" }} />
            <motion.path d="M15 25 L21.5 31.5 L33 17" stroke="currentColor" strokeWidth="3" strokeLinecap="round" strokeLinejoin="round" initial={{ pathLength: 0 }} animate={{ pathLength: 1 }} transition={{ duration: 0.4, delay: 0.4, ease: "easeOut" }} />
         </svg>
      </span>
   );
}
