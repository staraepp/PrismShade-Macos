import { useState } from "react";

import { addGames, chooseGameApp } from "../api";
import { CandidateList, togglePath, useCandidates } from "./CandidateList";
import { Modal } from "./Modal";

interface AddGamesProps {
   known: Set<string>;
   onClose: () => void;
   onAdded: (firstPath: string | null) => void;
}

export function AddGames({ known, onClose, onAdded }: AddGamesProps) {
   const { candidates, error } = useCandidates(known);
   const [picked, setPicked] = useState<Set<string>>(new Set());

   async function addPicked() {
      const paths = [...picked];

      await addGames(paths);
      onAdded(paths[0] ?? null);
   }

   async function addByHand() {
      const path = await chooseGameApp();

      if (path !== null) {
         await addGames([path]);
         onAdded(path);
      }
   }

   return (
      <Modal
         open
         wide
         onOpenChange={(open) => !open && onClose()}
         title="Add games"
         description="Tick the games to add. Nothing changes in a game until you press Play on it."
         footer={
            <>
               <button type="button" className="button" onClick={() => void addByHand()}>
                  Choose an app
               </button>
               <button type="button" className="button button--primary" disabled={picked.size === 0} onClick={() => void addPicked()}>
                  {picked.size === 0 ? "Add" : `Add ${picked.size}`}
               </button>
            </>
         }
      >
         <CandidateList
            candidates={candidates}
            error={error}
            picked={picked}
            onToggle={(path) => setPicked((before) => togglePath(before, path))}
         />
      </Modal>
   );
}
