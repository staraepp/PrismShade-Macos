import { useState } from "react";

import { addGames, chooseGameApp } from "../api";
import { CandidateList, togglePath, useCandidates } from "./CandidateList";

interface GamesStepProps {
   known: Set<string>;
   // Called once the picked games are in the library, or at once when none were picked.
   onFinish: (added: number) => void;
}

export function GamesStep({ known, onFinish }: GamesStepProps) {
   const { candidates, error } = useCandidates(known);
   const [picked, setPicked] = useState<Set<string>>(new Set());
   const [problem, setProblem] = useState<string | null>(null);

   async function guarded(work: () => Promise<number | null>) {
      try {
         setProblem(null);

         const added = await work();

         if (added !== null) {
            onFinish(added);
         }
      } catch (failure) {
         setProblem(String(failure));
      }
   }

   const addPicked = () =>
      guarded(async () => {
         await addGames([...picked]);
         return picked.size;
      });

   const addByHand = () =>
      guarded(async () => {
         const path = await chooseGameApp();

         if (path === null) {
            return null;
         }

         await addGames([path]);
         return 1;
      });

   return (
      <div className="games-step">
         <div className="games-step__list">
            <CandidateList
               candidates={candidates}
               error={error}
               picked={picked}
               onToggle={(path) => setPicked((before) => togglePath(before, path))}
            />
         </div>
         {problem !== null ? <p className="setting__error">{problem}</p> : null}
         <div className="wizard__actions">
            <button type="button" className="button" onClick={() => void addByHand()}>
               Choose an app
            </button>
            <span className="wizard__spacer" />
            <button type="button" className="button" onClick={() => onFinish(0)}>
               Skip for now
            </button>
            <button type="button" className="button button--primary" disabled={picked.size === 0} onClick={() => void addPicked()}>
               {picked.size === 0 ? "Add games" : `Add ${picked.size} and continue`}
            </button>
         </div>
      </div>
   );
}
