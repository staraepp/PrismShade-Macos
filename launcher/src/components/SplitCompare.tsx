import { ArrowsLeftRight } from "@phosphor-icons/react";
import { useRef, type CSSProperties, type KeyboardEvent, type PointerEvent } from "react";

interface SplitCompareProps {
   before: string;
   // Where the split is, as a percentage of the frame's width from the left.
   share: number;
   onShare: (share: number) => void;
   // What the left and the right of the split are called.
   beforeLabel?: string;
   afterLabel?: string;
}

// The first picture over the left of the one beneath it, up to a divider that drags with a
// pointer or a finger, and moves with the arrow keys. It fills a positioned frame that has
// the second picture in it.
export default function SplitCompare({
   before,
   share,
   onShare,
   beforeLabel = "Recording",
   afterLabel = "Look",
}: SplitCompareProps) {
   const frame = useRef<HTMLDivElement>(null);

   const follow = (event: PointerEvent<HTMLDivElement>) => {
      const bounds = frame.current?.getBoundingClientRect();
      const dragging = event.currentTarget.hasPointerCapture(event.pointerId);

      if (bounds !== undefined && bounds.width > 0 && dragging) {
         onShare(Math.min(100, Math.max(0, ((event.clientX - bounds.left) / bounds.width) * 100)));
      }
   };

   const nudge = (event: KeyboardEvent<HTMLDivElement>) => {
      const stride = event.shiftKey ? 10 : 2;
      const targets: Record<string, number> = {
         ArrowLeft: share - stride,
         ArrowRight: share + stride,
         Home: 0,
         End: 100,
      };
      const target = targets[event.key];

      if (target !== undefined) {
         event.preventDefault();
         event.stopPropagation();
         onShare(Math.min(100, Math.max(0, target)));
      }
   };

   return (
      <div ref={frame} className="split" style={{ "--split": `${share}%` } as CSSProperties}>
         <img className="split-before" src={before} alt="" />
         <span className="split-label is-before">{beforeLabel}</span>
         <span className="split-label is-after">{afterLabel}</span>
         <div
            className="split-divider"
            role="slider"
            tabIndex={0}
            aria-label={`Split between ${beforeLabel} and ${afterLabel}`}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={Math.round(share)}
            aria-valuetext={`${Math.round(share)}% ${beforeLabel}`}
            onPointerDown={(event) => {
               event.preventDefault();
               event.currentTarget.focus();
               event.currentTarget.setPointerCapture(event.pointerId);
            }}
            onPointerMove={follow}
            onKeyDown={nudge}
         >
            <span className="split-grip" aria-hidden>
               <ArrowsLeftRight size={14} weight="bold" />
            </span>
         </div>
      </div>
   );
}
