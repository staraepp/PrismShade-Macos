import type { StatusTone } from "../status";

interface TitleBarProps {
   status: string;
   tone: StatusTone;
}

export default function TitleBar({ status, tone }: TitleBarProps) {
   return (
      <header className="title-bar" data-tauri-drag-region>
         <span className={`status-pill status-pill-${tone}`}>
            <span className="status-pill-dot" />
            {status}
         </span>
      </header>
   );
}
