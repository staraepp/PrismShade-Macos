import {
   useMotionValue,
   useReducedMotion,
   useSpring,
   useTransform,
   type MotionStyle,
   type MotionValue,
} from "motion/react";
import type { PointerEvent as ReactPointerEvent } from "react";

// Pointer-driven motion for cards and buttons: a small card leans towards the pointer with a moving
// highlight, a large card only carries the highlight, and a button leans a little towards it.
// Everything runs on pointer events, so touch works too, and nothing moves under Reduce motion (the
// highlight still follows the pointer).

const TILT_SPRING = { stiffness: 220, damping: 24, mass: 0.6 };
const SHEEN_SPRING = { stiffness: 200, damping: 30 };
const MAGNET_SPRING = { stiffness: 260, damping: 18, mass: 0.5 };
const PERSPECTIVE_PIXELS = 900;

// Where a position falls along a span, 0 at its start and 1 at its far end, kept inside the span.
export function fractionWithin(position: number, start: number, size: number): number {
   if (size <= 0) {
      return 0.5;
   }

   return Math.min(1, Math.max(0, (position - start) / size));
}

// How far a button leans towards a pointer that is `dx` and `dy` pixels from its centre. It leans
// by a share of the distance, never more than `maxPull` on either axis, and not at all once the
// pointer is further than `reach` away.
export function magnetOffset(
   dx: number,
   dy: number,
   reach: number,
   strength: number,
   maxPull: number,
): { x: number; y: number } {
   if (Math.hypot(dx, dy) > reach) {
      return { x: 0, y: 0 };
   }

   const limit = (value: number) => Math.min(maxPull, Math.max(-maxPull, value * strength));

   return { x: limit(dx), y: limit(dy) };
}

export interface PointerHandlers {
   onPointerEnter: () => void;
   onPointerMove: (event: ReactPointerEvent<HTMLElement>) => void;
   onPointerLeave: () => void;
}

// Moves a faint highlight under the pointer without moving the element, which suits a large card.
// The highlight is drawn by CSS from --light-x, --light-y and --sheen (see .pointer-light in
// styles.css). `x` and `y` are the pointer's place on the element, 0 to 1, for a hook that also
// moves the element.
export function useLight(): {
   x: MotionValue<number>;
   y: MotionValue<number>;
   style: MotionStyle;
   handlers: PointerHandlers;
} {
   const x = useMotionValue(0.5);
   const y = useMotionValue(0.5);
   const hover = useMotionValue(0);
   const sheen = useSpring(hover, SHEEN_SPRING);
   const lightX = useTransform(() => `${(x.get() * 100).toFixed(1)}%`);
   const lightY = useTransform(() => `${(y.get() * 100).toFixed(1)}%`);

   return {
      x,
      y,
      style: { "--light-x": lightX, "--light-y": lightY, "--sheen": sheen } as MotionStyle,
      handlers: {
         onPointerEnter: () => hover.set(1),
         onPointerMove: (event) => {
            const box = event.currentTarget.getBoundingClientRect();

            x.set(fractionWithin(event.clientX, box.left, box.width));
            y.set(fractionWithin(event.clientY, box.top, box.height));
         },
         onPointerLeave: () => {
            hover.set(0);
            x.set(0.5);
            y.set(0.5);
         },
      },
   };
}

// Leans a card towards the pointer by up to `maxDegrees` and moves the highlight under it.
export function useTilt(maxDegrees: number): { style: MotionStyle; handlers: PointerHandlers } {
   const reducedMotion = useReducedMotion();
   const limit = reducedMotion ? 0 : maxDegrees;
   const light = useLight();
   const rotateY = useSpring(useTransform(light.x, [0, 1], [-limit, limit]), TILT_SPRING);
   const rotateX = useSpring(useTransform(light.y, [0, 1], [limit, -limit]), TILT_SPRING);

   return {
      style: { ...light.style, rotateX, rotateY, transformPerspective: PERSPECTIVE_PIXELS },
      handlers: light.handlers,
   };
}

const MAGNET_REACH = 120;
const MAGNET_STRENGTH = 0.22;
const MAGNET_MAX_PULL = 6;

// Leans a button towards the pointer while it is near, then lets it spring back.
export function useMagnet(): { style: MotionStyle; handlers: Pick<PointerHandlers, "onPointerMove" | "onPointerLeave"> } {
   const reducedMotion = useReducedMotion();
   const x = useSpring(0, MAGNET_SPRING);
   const y = useSpring(0, MAGNET_SPRING);

   return {
      style: { x, y },
      handlers: {
         onPointerMove: (event) => {
            if (reducedMotion) {
               return;
            }

            const box = event.currentTarget.getBoundingClientRect();
            const pull = magnetOffset(
               event.clientX - (box.left + box.width / 2),
               event.clientY - (box.top + box.height / 2),
               MAGNET_REACH,
               MAGNET_STRENGTH,
               MAGNET_MAX_PULL,
            );

            x.set(pull.x);
            y.set(pull.y);
         },
         onPointerLeave: () => {
            x.set(0);
            y.set(0);
         },
      },
   };
}
