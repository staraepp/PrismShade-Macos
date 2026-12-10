import { useEffect, useState } from "react";

import { iconUrl, scanForGames, type Candidate } from "../api";

export function useCandidates(known: Set<string>) {
   const [candidates, setCandidates] = useState<Candidate[] | null>(null);
   const [error, setError] = useState<string | null>(null);

   useEffect(() => {
      let current = true;

      scanForGames()
         .then((found) => current && setCandidates(found.filter((candidate) => !known.has(candidate.path))))
         .catch((failure: unknown) => current && setError(String(failure)));

      return () => {
         current = false;
      };
   }, [known]);

   return { candidates, error };
}

export function togglePath(before: Set<string>, path: string): Set<string> {
   const next = new Set(before);

   if (!next.delete(path)) {
      next.add(path);
   }

   return next;
}

interface CandidateListProps {
   candidates: Candidate[] | null;
   error: string | null;
   picked: Set<string>;
   onToggle: (path: string) => void;
}

export function CandidateList({ candidates, error, picked, onToggle }: CandidateListProps) {
   if (error !== null) {
      return <p className="muted">The scan failed: {error}</p>;
   }

   if (candidates === null) {
      return <p className="muted">Looking through Applications and your store libraries</p>;
   }

   if (candidates.length === 0) {
      return <p className="muted">No new games were found. You can still add any app by hand.</p>;
   }

   return (
      <ul className="candidates">
         {candidates.map((candidate) => {
            const icon = iconUrl(candidate.icon);

            return (
               <li key={candidate.path}>
                  <label className="candidate">
                     <input type="checkbox" checked={picked.has(candidate.path)} onChange={() => onToggle(candidate.path)} />
                     <span className="candidate__icon" aria-hidden="true">
                        {icon !== null ? <img src={icon} alt="" draggable={false} /> : null}
                     </span>
                     <span className="candidate__text">
                        <span className="candidate__name">{candidate.name}</span>
                        <span className="candidate__path">{candidate.path}</span>
                     </span>
                  </label>
               </li>
            );
         })}
      </ul>
   );
}
