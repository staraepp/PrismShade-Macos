import type { Icon } from "@phosphor-icons/react";
import type { ReactNode } from "react";

interface PageHeaderProps {
   icon?: Icon;
   eyebrow?: string;
   title: string;
   description?: string;
   actions?: ReactNode;
}

export default function PageHeader({ icon: HeaderIcon, eyebrow, title, description, actions }: PageHeaderProps) {
   return (
      <div className="page-header">
         {HeaderIcon && (
            <span className="page-header-icon">
               <HeaderIcon size={24} aria-hidden />
            </span>
         )}
         <div className="page-header-text">
            {eyebrow && <span className="page-eyebrow">{eyebrow}</span>}
            <h1>{title}</h1>
            {description && <p>{description}</p>}
         </div>
         {actions && <div className="page-header-actions">{actions}</div>}
      </div>
   );
}
