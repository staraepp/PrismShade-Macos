interface ToggleProps {
   label: string;
   checked: boolean;
   disabled?: boolean;
   onChange: (checked: boolean) => void;
}

export default function Toggle({ label, checked, disabled = false, onChange }: ToggleProps) {
   return (
      <button
         type="button"
         role="switch"
         aria-label={label}
         aria-checked={checked}
         disabled={disabled}
         className={checked ? "toggle is-on" : "toggle"}
         onClick={() => onChange(!checked)}
      >
         <span className="toggle-knob" />
      </button>
   );
}
