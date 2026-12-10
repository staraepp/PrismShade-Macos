import { chooseFile, setRobloxFont, type RobloxCustomization } from "../api";
import PageHeader from "../components/PageHeader";
import PlayNote from "../components/PlayNote";
import { PAGE_ICONS } from "../pageIcons";
import { fontDisplayName, ROBLOX_FONT_FAMILY } from "../robloxFont";
import { useAction } from "../useAction";

interface FontPageProps {
   roblox: RobloxCustomization | null;
   robloxOpen: boolean;
   fontReady: boolean;
   onChanged: (fontChanged: boolean) => Promise<void>;
}

const CHAT = [
   { name: "Builderman", text: "Welcome to the game!" },
   { name: "You", text: "this font looks so good" },
   { name: "Guest", text: "gg, see you next round" },
];

// Most fonts macOS ships as single files live here; the system folder holds
// collections (.ttc) that Roblox can't use.
const FONT_FOLDER = "/System/Library/Fonts/Supplemental";

export default function FontPage({ roblox, robloxOpen, fontReady, onChanged }: FontPageProps) {
   const { run, pending, error } = useAction();
   const fontName = roblox?.font ? fontDisplayName(roblox.font) : null;
   const sampleStyle = fontReady ? { fontFamily: `"${ROBLOX_FONT_FAMILY}", var(--font-body)` } : undefined;

   const choose = () =>
      run("choose", async () => {
         const path = await chooseFile("Choose a font", ["ttf", "otf"], FONT_FOLDER);

         if (path !== null) {
            await setRobloxFont(path);
            await onChanged(true);
         }
      });

   const reset = () =>
      run("reset", async () => {
         await setRobloxFont(null);
         await onChanged(true);
      });

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.font}
            eyebrow="Roblox"
            title="Customize your Roblox font"
            description="Swap the font Roblox uses for its menus, chat and default text for any font on your Mac."
            actions={
               <>
                  <button
                     type="button"
                     className="button button-primary"
                     disabled={roblox === null || pending !== null}
                     onClick={() => void choose()}
                  >
                     Choose a font
                  </button>
                  {fontName && (
                     <button type="button" className="button" disabled={pending !== null} onClick={() => void reset()}>
                        Use Roblox's font
                     </button>
                  )}
               </>
            }
         />

         <PlayNote robloxOpen={robloxOpen} />

         {error && <p className="action-error">{error}</p>}

         <section className="font-preview" aria-label="Preview">
            <div className="font-preview-glyphs" style={sampleStyle}>
               Aa
            </div>

            <div className="font-preview-chat" style={sampleStyle}>
               {CHAT.map(({ name, text }) => (
                  <p key={name}>
                     <span className="font-preview-name">[{name}]:</span> {text}
                  </p>
               ))}
            </div>

            <div className="font-preview-caption">
               <span className="font-preview-font">{fontName ?? "Roblox default"}</span>
               <span className="tag">{fontName ? "Your font" : "Builder Sans"}</span>
            </div>
         </section>

         <p className="footnote">
            TrueType (.ttf) and OpenType (.otf) fonts work. PrismShade replaces Builder Sans and Source Sans Pro;
            games that pick other fonts keep them.
         </p>
      </div>
   );
}
