import { useEffect, useState } from "react";

import { gameSession, type SessionSummary } from "../api";
import { describeSession } from "../session";

const REFRESH_WHILE_RUNNING_MS = 5000;

interface SessionCardProps {
   path: string;
   running: boolean;
}

export function SessionCard({ path, running }: SessionCardProps) {
   const [session, setSession] = useState<SessionSummary | null | undefined>(undefined);

   useEffect(() => {
      let cancelled = false;
      const read = () => {
         void gameSession(path)
            .then((summary) => !cancelled && setSession(summary))
            .catch(() => !cancelled && setSession(null));
      };

      read();

      if (!running) {
         return () => {
            cancelled = true;
         };
      }

      const timer = window.setInterval(read, REFRESH_WHILE_RUNNING_MS);

      return () => {
         cancelled = true;
         window.clearInterval(timer);
      };
   }, [path, running]);

   if (session === undefined) {
      return null;
   }

   const report = describeSession(session);

   return (
      <section className="session" aria-label="Last session">
         <header className="session__head">
            <h3 className="session__title">Last session</h3>
            {session?.started ? <span className="session__time">{session.started.replace("T", " ").replace("Z", " UTC")}</span> : null}
         </header>
         <p className="session__headline">{report.headline}</p>
         {report.lines.length > 0 ? (
            <dl className="session__lines">
               {report.lines.map((line, index) => (
                  <div key={`${line.label}-${index}`} className={`session__line${line.problem ? " session__line--problem" : ""}`}>
                     <dt>{line.label}</dt>
                     <dd>{line.text}</dd>
                  </div>
               ))}
            </dl>
         ) : null}
      </section>
   );
}
