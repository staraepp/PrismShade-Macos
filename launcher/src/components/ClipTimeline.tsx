import { useRef, type CSSProperties, type KeyboardEvent, type PointerEvent } from "react";

import { clipTimecode } from "../clips";

// The part of the clip kept, as first and last frame, both kept.
export interface ClipTrim {
   start: number;
   end: number;
}

interface ClipTimelineProps {
   // Each recorded frame's time in milliseconds from the first.
   times: number[];
   position: number;
   trim: ClipTrim;
   onSeek: (index: number) => void;
   onTrim: (trim: ClipTrim) => void;
}

type Edge = "start" | "end";

const EDGE_LABELS: Record<Edge, string> = {
   start: "Start of the kept part",
   end: "End of the kept part",
};

// The clip's frames from left to right: the playhead scrubs, and the two handles
// keep the part between them. Handles drag with a pointer or a finger, and move a
// frame with the arrow keys, ten with Shift.
export default function ClipTimeline({ times, position, trim, onSeek, onTrim }: ClipTimelineProps) {
   const rail = useRef<HTMLDivElement>(null);
   const lastFrame = times.length - 1;
   const share = (index: number) => (lastFrame > 0 ? (index / lastFrame) * 100 : 0);
   const length = clipTimecode(times[lastFrame] ?? 0);
   const now = clipTimecode(times[position] ?? 0);

   const moveEdge = (edge: Edge, index: number) => {
      const next =
         edge === "start"
            ? { start: Math.min(Math.max(0, index), trim.end), end: trim.end }
            : { start: trim.start, end: Math.max(Math.min(lastFrame, index), trim.start) };

      onTrim(next);
      onSeek(next[edge]);
   };

   const frameUnder = (clientX: number) => {
      const bounds = rail.current?.getBoundingClientRect();

      if (bounds === undefined || bounds.width === 0) {
         return 0;
      }

      const along = Math.min(1, Math.max(0, (clientX - bounds.left) / bounds.width));

      return Math.round(along * lastFrame);
   };

   const startDrag = (event: PointerEvent<HTMLDivElement>) => {
      event.preventDefault();
      event.currentTarget.focus();
      event.currentTarget.setPointerCapture(event.pointerId);
   };

   const drag = (edge: Edge) => (event: PointerEvent<HTMLDivElement>) => {
      if (event.currentTarget.hasPointerCapture(event.pointerId)) {
         moveEdge(edge, frameUnder(event.clientX));
      }
   };

   const nudge = (edge: Edge) => (event: KeyboardEvent<HTMLDivElement>) => {
      const stride = event.shiftKey ? 10 : 1;
      const at = trim[edge];
      const targets: Record<string, number> = {
         ArrowLeft: at - stride,
         ArrowDown: at - stride,
         ArrowRight: at + stride,
         ArrowUp: at + stride,
         Home: 0,
         End: lastFrame,
      };
      const target = targets[event.key];

      if (target !== undefined) {
         event.preventDefault();
         event.stopPropagation();
         moveEdge(edge, target);
      }
   };

   const style = {
      "--trim-start": `${share(trim.start)}%`,
      "--trim-end": `${share(trim.end)}%`,
      "--playhead": `${share(position)}%`,
   } as CSSProperties;

   return (
      <div className="timeline" style={style}>
         <div ref={rail} className="timeline-rail" aria-hidden>
            <span className="timeline-cut is-before" />
            <span className="timeline-played" />
            <span className="timeline-cut is-after" />
         </div>

         <input
            type="range"
            className="timeline-scrub"
            aria-label="Position in the clip"
            aria-valuetext={`${now} of ${length}`}
            min={0}
            max={lastFrame}
            step={1}
            value={position}
            onChange={(event) => onSeek(Number(event.target.value))}
         />

         <div className="timeline-edges">
            {(["start", "end"] as const).map((edge) => (
               <div
                  key={edge}
                  role="slider"
                  tabIndex={0}
                  className={`timeline-handle is-${edge}`}
                  style={{ left: `${share(trim[edge])}%` }}
                  aria-label={EDGE_LABELS[edge]}
                  aria-valuemin={edge === "start" ? 0 : trim.start}
                  aria-valuemax={edge === "start" ? trim.end : lastFrame}
                  aria-valuenow={trim[edge]}
                  aria-valuetext={clipTimecode(times[trim[edge]] ?? 0)}
                  title={`${EDGE_LABELS[edge]} (${edge === "start" ? "I" : "O"} sets it at the playhead)`}
                  onPointerDown={startDrag}
                  onPointerMove={drag(edge)}
                  onKeyDown={nudge(edge)}
               />
            ))}
         </div>
      </div>
   );
}
