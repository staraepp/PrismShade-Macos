import * as m from "motion/react-m";
import { useId } from "react";

interface SegmentedOption<T extends string> {
   value: T;
   label: string;
}

interface SegmentedProps<T extends string> {
   label: string;
   value: T;
   options: SegmentedOption<T>[];
   onChange: (value: T) => void;
}

// The selected highlight slides to the option that is picked.
const THUMB_SPRING = { type: "spring", bounce: 0.15, visualDuration: 0.3 } as const;

export default function Segmented<T extends string>({ label, value, options, onChange }: SegmentedProps<T>) {
   const thumbId = useId();

   return (
      <div className="segmented" role="radiogroup" aria-label={label}>
         {options.map((option) => {
            const isSelected = option.value === value;

            return (
               <button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isSelected}
                  className={isSelected ? "segmented-option is-selected" : "segmented-option"}
                  onClick={() => onChange(option.value)}
               >
                  {isSelected && <m.span layoutId={thumbId} className="segmented-thumb" transition={THUMB_SPRING} />}
                  <span className="segmented-label">{option.label}</span>
               </button>
            );
         })}
      </div>
   );
}
