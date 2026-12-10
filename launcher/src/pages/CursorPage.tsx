import { Check, Cursor } from "@phosphor-icons/react";

import { setRobloxCursor, type RobloxCustomization } from "../api";
import PageHeader from "../components/PageHeader";
import PlayNote from "../components/PlayNote";
import { cursorPack, CURSOR_PACKS, packParts } from "../cursors";
import { PAGE_ICONS } from "../pageIcons";
import { useAction } from "../useAction";

interface CursorPageProps {
   roblox: RobloxCustomization | null;
   robloxOpen: boolean;
   onChanged: () => Promise<void>;
}

interface CursorChoice {
   id: string | null;
   name: string;
   description: string;
   preview: string | null;
}

const CHOICES: CursorChoice[] = [
   { id: null, name: "Roblox default", description: "The cursor Roblox comes with", preview: null },
   ...CURSOR_PACKS.map(({ id, name, description, preview }) => ({ id, name, description, preview })),
];

export default function CursorPage({ roblox, robloxOpen, onChanged }: CursorPageProps) {
   const { run, pending, error } = useAction();
   const selected = roblox?.cursor ?? null;
   const selectedPack = cursorPack(selected);

   const choose = (id: string | null) =>
      run(id ?? "default", async () => {
         await setRobloxCursor(id);
         await onChanged();
      });

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.cursor}
            eyebrow="Roblox"
            title="Customize your Roblox cursor"
            description="Pick the pointer you see in game. Each pack also swaps the text, far-away and camera cursors."
         />

         <PlayNote robloxOpen={robloxOpen} />

         {error && <p className="action-error">{error}</p>}

         <div className="choice-grid" role="radiogroup" aria-label="Roblox cursor">
            {CHOICES.map((choice) => {
               const isSelected = choice.id === selected;

               return (
                  <button
                     key={choice.name}
                     type="button"
                     role="radio"
                     aria-checked={isSelected}
                     className={isSelected ? "choice is-selected" : "choice"}
                     disabled={roblox === null || pending !== null}
                     onClick={() => void choose(choice.id)}
                  >
                     <span className="choice-stage">
                        {choice.preview ? (
                           <img src={choice.preview} alt="" width={64} height={64} />
                        ) : (
                           <Cursor className="choice-stage-default" size={34} weight="fill" aria-hidden />
                        )}
                     </span>
                     <span className="choice-name">{choice.name}</span>
                     <span className="choice-note">{choice.description}</span>
                     {isSelected && (
                        <span className="choice-check">
                           <Check size={12} weight="bold" aria-hidden />
                        </span>
                     )}
                  </button>
               );
            })}
         </div>

         <section className="pack-parts" aria-label="In this pack">
            <div className="section-heading">
               <h2 className="section-title">{selectedPack ? `In ${selectedPack.name}` : "Roblox's own cursors"}</h2>
               <span className="section-note">
                  {selectedPack ? "Every pointer this pack changes" : "Pick a pack to see what it changes"}
               </span>
            </div>

            <div className="pack-parts-scene">
               {selectedPack ? (
                  packParts(selectedPack.id).map((part) => (
                     <figure key={part.name} className="pack-part">
                        <img src={part.image} alt="" width={48} height={48} />
                        <figcaption>{part.name}</figcaption>
                     </figure>
                  ))
               ) : (
                  <p className="pack-parts-empty">Roblox keeps the pointers it came with.</p>
               )}
            </div>
         </section>
      </div>
   );
}
