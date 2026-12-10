import { ArrowLeft, ArrowRight, Check } from "@phosphor-icons/react";
import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";

import type { PageId } from "./Sidebar";
import { paddedBox, placeCard, stepAfterKey, TOUR_STEPS, type Box, type Size } from "../tour";

interface TourProps {
   // Opens the page a step needs before the tour looks for its target.
   onShow: (page: PageId) => void;
   // Called once, when the tour is finished or skipped.
   onLeave: () => void;
}

const SPOT_PADDING = 8;
const MEASURE_MS = 120;
const CARD_GUESS: Size = { width: 360, height: 240 };

function viewportSize(): Size {
   return { width: window.innerWidth, height: window.innerHeight };
}

function sameBox(left: Box | null, right: Box | null): boolean {
   if (left === null || right === null) {
      return left === right;
   }

   return left.x === right.x && left.y === right.y && left.width === right.width && left.height === right.height;
}

function measureTarget(target: string | null): Box | null {
   if (target === null) {
      return null;
   }

   const element = document.querySelector<HTMLElement>(`[data-tour="${target}"]`);

   if (element === null) {
      return null;
   }

   const rect = element.getBoundingClientRect();
   const visible = rect.width > 0 && rect.height > 0;

   if (!visible) {
      return null;
   }

   return paddedBox(
      { x: Math.round(rect.x), y: Math.round(rect.y), width: Math.round(rect.width), height: Math.round(rect.height) },
      SPOT_PADDING,
      viewportSize(),
   );
}

export default function Tour({ onShow, onLeave }: TourProps) {
   const [index, setIndex] = useState(0);
   const [target, setTarget] = useState<Box | null>(null);
   const [viewport, setViewport] = useState<Size>(viewportSize);
   const [card, setCard] = useState<Size>(CARD_GUESS);
   const cardRef = useRef<HTMLDivElement>(null);
   const nextRef = useRef<HTMLButtonElement>(null);
   const showRef = useRef(onShow);
   const leaveRef = useRef(onLeave);
   const titleId = useId();
   const textId = useId();

   const count = TOUR_STEPS.length;
   const step = TOUR_STEPS[Math.min(index, count - 1)];
   const isFirst = index === 0;
   const isLast = index >= count - 1;

   useEffect(() => {
      showRef.current = onShow;
      leaveRef.current = onLeave;
   }, [onShow, onLeave]);

   useEffect(() => {
      showRef.current(step.page);
      setTarget(null);
   }, [step.id, step.page]);

   // The page opens a moment after the step starts, so the target is looked for again until it
   // is drawn, and again when the window or the page moves it.
   useEffect(() => {
      let scrolled = false;

      const measure = () => {
         const next = measureTarget(step.target);

         if (next !== null && !scrolled) {
            scrolled = true;
            document.querySelector(`[data-tour="${step.target}"]`)?.scrollIntoView({ block: "nearest" });
         }

         setTarget((previous) => (sameBox(previous, next) ? previous : next));
         setViewport((previous) => {
            const current = viewportSize();

            return previous.width === current.width && previous.height === current.height ? previous : current;
         });
      };

      measure();

      const timer = window.setInterval(measure, MEASURE_MS);

      return () => window.clearInterval(timer);
   }, [step.id, step.target]);

   useLayoutEffect(() => {
      const element = cardRef.current;

      if (element === null) {
         return;
      }

      const width = Math.round(element.offsetWidth);
      const height = Math.round(element.offsetHeight);

      setCard((previous) => (previous.width === width && previous.height === height ? previous : { width, height }));
   }, [step.id, target]);

   // Focus goes to the card's primary button and back to where it was when the tour closes.
   useEffect(() => {
      const before = document.activeElement instanceof HTMLElement ? document.activeElement : null;

      return () => before?.focus({ preventScroll: true });
   }, []);

   useEffect(() => {
      nextRef.current?.focus({ preventScroll: true });
   }, [step.id]);

   useEffect(() => {
      const onKey = (event: KeyboardEvent) => {
         if (event.key === "Tab") {
            const buttons = Array.from(cardRef.current?.querySelectorAll<HTMLButtonElement>("button") ?? []);
            const first = buttons[0];
            const last = buttons[buttons.length - 1];
            const focused = document.activeElement;
            const leavingBackwards = event.shiftKey && focused === first;
            const leavingForwards = !event.shiftKey && focused === last;
            const outside = !(focused instanceof HTMLElement) || cardRef.current?.contains(focused) !== true;

            if (first === undefined || last === undefined) {
               return;
            }

            if (outside || leavingBackwards || leavingForwards) {
               event.preventDefault();
               (leavingBackwards ? last : first).focus();
            }

            return;
         }

         const move = stepAfterKey(event.key, index, count);

         if (move === null) {
            return;
         }

         event.preventDefault();
         event.stopPropagation();

         if (move === "leave") {
            leaveRef.current();
         } else {
            setIndex(move);
         }
      };

      window.addEventListener("keydown", onKey, true);

      return () => window.removeEventListener("keydown", onKey, true);
   }, [index, count]);

   const placement = placeCard(target, card, viewport);
   const lit = target !== null;
   const spot = {
      transform: `translate(${target?.x ?? viewport.width / 2}px, ${target?.y ?? viewport.height / 2}px)`,
      width: target?.width ?? 0,
      height: target?.height ?? 0,
      opacity: lit ? 1 : 0,
   };

   function next() {
      if (isLast) {
         leaveRef.current();
      } else {
         setIndex(index + 1);
      }
   }

   return (
      <div className="tour">
         <div className="tour-shield" aria-hidden />
         <div className={lit ? "tour-dim" : "tour-dim is-on"} aria-hidden />
         <div className="tour-spot" style={spot} aria-hidden />
         <div
            ref={cardRef}
            className={`tour-card tour-card-${placement.side}`}
            style={{ transform: `translate(${placement.x}px, ${placement.y}px)` }}
            role="dialog"
            aria-modal="true"
            aria-labelledby={titleId}
            aria-describedby={textId}
         >
            <p className="tour-count">
               Step {index + 1} of {count}
            </p>
            <div aria-live="polite" aria-atomic="true">
               <h2 className="tour-title" id={titleId}>
                  {step.title}
               </h2>
               <p className="tour-text" id={textId}>
                  {step.text}
               </p>
               {step.key !== undefined && <kbd className="tour-key">{step.key}</kbd>}
            </div>
            <div className="tour-dots" aria-hidden>
               {TOUR_STEPS.map((other, position) => (
                  <span
                     key={other.id}
                     className={position === index ? "tour-dot is-on" : position < index ? "tour-dot is-done" : "tour-dot"}
                  />
               ))}
            </div>
            <div className="tour-foot">
               {!isLast && (
                  <button type="button" className="tour-skip" onClick={() => leaveRef.current()}>
                     Skip tour
                  </button>
               )}
               <span className="tour-spacer" />
               {!isFirst && (
                  <button type="button" className="button" onClick={() => setIndex(index - 1)}>
                     <ArrowLeft size={14} weight="bold" aria-hidden />
                     Back
                  </button>
               )}
               <button ref={nextRef} type="button" className="button button-primary" onClick={next}>
                  {isFirst ? "Start the tour" : isLast ? "Finish" : "Next"}
                  {isLast ? <Check size={14} weight="bold" aria-hidden /> : <ArrowRight size={14} weight="bold" aria-hidden />}
               </button>
            </div>
         </div>
      </div>
   );
}
