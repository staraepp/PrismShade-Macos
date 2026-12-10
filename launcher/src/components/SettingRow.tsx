import type { ReactNode } from "react";

interface SettingRowProps {
   title: string;
   description?: ReactNode;
   control?: ReactNode;
}

export function SettingRow({ title, description, control }: SettingRowProps) {
   return (
      <div className="setting-row">
         <div className="setting-row-text">
            <span className="setting-row-title">{title}</span>
            {description && <span className="setting-row-description">{description}</span>}
         </div>
         {control && <div className="setting-row-control">{control}</div>}
      </div>
   );
}

interface SettingGroupProps {
   title?: string;
   children: ReactNode;
}

export function SettingGroup({ title, children }: SettingGroupProps) {
   return (
      <section className="setting-section">
         {title && <h2 className="section-title">{title}</h2>}
         <div className="setting-group">{children}</div>
      </section>
   );
}
