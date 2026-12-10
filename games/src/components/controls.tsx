import * as Switch from "@radix-ui/react-switch";
import * as ToggleGroup from "@radix-ui/react-toggle-group";
import * as Tooltip from "@radix-ui/react-tooltip";
import { motion } from "motion/react";
import { useId } from "react";

import type { Accent } from "../api";

interface ToggleProps {
   checked: boolean;
   label: string;
   onChange: (checked: boolean) => void;
}

export function Toggle({ checked, label, onChange }: ToggleProps) {
   return (
      <Switch.Root className="switch" checked={checked} aria-label={label} onCheckedChange={onChange}>
         <Switch.Thumb asChild>
            <motion.span className="switch__thumb" layout transition={{ type: "spring", stiffness: 700, damping: 38 }} />
         </Switch.Thumb>
      </Switch.Root>
   );
}

interface SegmentedProps<T extends string> {
   value: T;
   label: string;
   options: readonly { value: T; label: string }[];
   onChange: (value: T) => void;
}

export function Segmented<T extends string>({ value, label, options, onChange }: SegmentedProps<T>) {
   const thumb = useId();

   return (
      <ToggleGroup.Root
         className="segmented"
         type="single"
         value={value}
         aria-label={label}
         onValueChange={(next) => next !== "" && onChange(next as T)}
      >
         {options.map((option) => (
            <ToggleGroup.Item key={option.value} className="segmented__option" value={option.value}>
               {option.value === value ? (
                  <motion.span
                     className="segmented__thumb"
                     layoutId={thumb}
                     transition={{ type: "spring", stiffness: 520, damping: 40 }}
                  />
               ) : null}
               <span className="segmented__label">{option.label}</span>
            </ToggleGroup.Item>
         ))}
      </ToggleGroup.Root>
   );
}

export const ACCENTS: readonly { value: Accent; label: string }[] = [
   { value: "blue", label: "Blue" },
   { value: "violet", label: "Violet" },
   { value: "teal", label: "Teal" },
   { value: "rose", label: "Rose" },
   { value: "amber", label: "Amber" },
];

interface AccentPickerProps {
   value: Accent;
   onChange: (accent: Accent) => void;
}

export function AccentPicker({ value, onChange }: AccentPickerProps) {
   const ring = useId();

   return (
      <ToggleGroup.Root
         className="swatches"
         type="single"
         value={value}
         aria-label="Accent colour"
         onValueChange={(next) => next !== "" && onChange(next as Accent)}
      >
         {ACCENTS.map((accent) => (
            <ToggleGroup.Item
               key={accent.value}
               className="swatch"
               value={accent.value}
               aria-label={accent.label}
               data-accent={accent.value}
            >
               {accent.value === value ? (
                  <motion.span
                     className="swatch__ring"
                     layoutId={ring}
                     transition={{ type: "spring", stiffness: 520, damping: 36 }}
                  />
               ) : null}
               <span className="swatch__fill" />
            </ToggleGroup.Item>
         ))}
      </ToggleGroup.Root>
   );
}

interface TipProps {
   label: string;
   children: React.ReactElement;
   side?: "top" | "right" | "bottom" | "left";
}

export function Tip({ label, children, side = "bottom" }: TipProps) {
   return (
      <Tooltip.Root delayDuration={350}>
         <Tooltip.Trigger asChild>{children}</Tooltip.Trigger>
         <Tooltip.Portal>
            <Tooltip.Content className="tip" side={side} sideOffset={8}>
               {label}
            </Tooltip.Content>
         </Tooltip.Portal>
      </Tooltip.Root>
   );
}
