import { useEffect, useState, type CSSProperties } from "react";

interface RangeSliderProps {
   label: string;
   value: number;
   min: number;
   max: number;
   format?: (value: number) => string;
   onCommit: (value: number) => void;
}

// Follows the pointer while dragging and reports the value once it is let
// go, so a drag saves once instead of on every step.
export default function RangeSlider({ label, value, min, max, format = String, onCommit }: RangeSliderProps) {
   const [draft, setDraft] = useState(value);

   useEffect(() => {
      setDraft(value);
   }, [value]);

   const commit = () => {
      if (draft !== value) {
         onCommit(draft);
      }
   };

   const fill = ((draft - min) / (max - min)) * 100;

   return (
      <span className="range">
         <input
            type="range"
            className="range-input"
            aria-label={label}
            min={min}
            max={max}
            step={1}
            value={draft}
            aria-valuetext={format(draft)}
            style={{ "--range-fill": `${fill}%` } as CSSProperties}
            onChange={(event) => setDraft(Number(event.target.value))}
            onPointerUp={commit}
            onKeyUp={commit}
            onBlur={commit}
         />
         <span className="range-value">{format(draft)}</span>
      </span>
   );
}
