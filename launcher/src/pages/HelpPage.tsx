import { Compass } from "@phosphor-icons/react";
import { useState } from "react";

import type { Overview, PresetList } from "../api";
import PageHeader from "../components/PageHeader";
import Segmented from "../components/Segmented";
import { PAGE_ICONS } from "../pageIcons";
import { OVERLAY_KEY } from "../status";
import AboutPanel from "./AboutPanel";
import DiagnosticsPanel from "./DiagnosticsPanel";

type HelpTab = "questions" | "diagnostics" | "about";

const TABS: { value: HelpTab; label: string }[] = [
   { value: "questions", label: "Questions" },
   { value: "diagnostics", label: "Diagnostics" },
   { value: "about", label: "About" },
];

const QUESTIONS = [
   {
      question: "How do I change effects in game?",
      answer:
         `Press ${OVERLAY_KEY} while Roblox is open. The overlay lists every effect in your preset; turn them on and ` +
         "off, tune them, and save presets from there. Its Statistics tab shows how long each effect takes every " +
         "frame, to find the ones slowing the game down.",
   },
   {
      question: "macOS says PrismShade can't be opened",
      answer:
         "Test builds aren't notarized by Apple. Open System Settings, go to Privacy & Security, scroll down, " +
         "and press Open Anyway next to PrismShade. macOS only asks the first time.",
   },
   {
      question: "Do my cursor, font, settings and mods stay in Roblox?",
      answer:
         "No. PrismShade puts them in when you press Play and takes them out when Roblox closes. Roblox opened any " +
         "other way looks exactly as it came.",
   },
   {
      question: "Why does macOS ask for my password?",
      answer:
         "Only the Game settings page needs it. Roblox's installer makes its settings file belong to the system, so " +
         "macOS asks before PrismShade can edit it. It asks again only if a Roblox update puts that file back.",
   },
   {
      question: "Why does PrismShade change Roblox?",
      answer:
         "macOS only lets PrismShade load into a Roblox that has been re-signed on this Mac. Play does that once, " +
         "and again after each Roblox update. Roblox opened any other way still starts normally, without effects.",
   },
   {
      question: "Where do I put shaders?",
      answer:
         "In the Shaders folder: Settings, Folders, Shaders. Drop in .fx files, or whole shader packs with their " +
         "own folders; textures can sit next to them. PrismShade loads every folder inside. If Roblox is already " +
         `open, press ${OVERLAY_KEY} and then Reload on the Home tab to see them.`,
   },
   {
      question: "A preset says it can't find an effect",
      answer:
         "The preset turns on an effect file that isn't in your Shaders folder, often because a second download " +
         'renamed it, as in "Name (1).fx". Put the file in the Shaders folder under the name the preset shows, or ' +
         `press ${OVERLAY_KEY} in game, turn that effect off and save the preset.`,
   },
   {
      question: "The effects don't show up in game",
      answer:
         `Make sure you opened Roblox with Play here. Then press ${OVERLAY_KEY} in game and check that your preset ` +
         "has effects turned on. If it still looks plain, copy the report from Diagnostics and send it to the devs.",
   },
   {
      question: "My preset changed when I joined a game",
      answer:
         "That game has a look: a preset picked for it under Presets, Game looks. It comes on when Roblox joins " +
         'the game, and your own preset comes back when you leave or quit. Choose "Your preset" for the game to ' +
         "stop it. A preset you pick in game yourself stays on.",
   },
   {
      question: "The game gets slow with effects on",
      answer:
         "Effects run on every pixel the game renders, so a 5K iMac or a Mac with a 4 GB graphics card feels it " +
         "first. Lower Roblox's graphics quality in its own settings menu, or lock a lower level on the Game " +
         "settings page: the game then renders fewer pixels and the effects run on those. Fewer, lighter effects " +
         "help too. If frames take too long, PrismShade pauses effects on its own and says so on the Home tab, " +
         `after ${OVERLAY_KEY}.`,
   },
   {
      question: "PrismShade says it has no Intel version",
      answer:
         "Roblox comes in a version for Intel Macs and one for Apple silicon, and PrismShade's current build loads into " +
         "both. This message only appears for a copy built for Apple silicon alone. Download the latest PrismShade, " +
         "then press Check again on Home.",
   },
   {
      question: "Does PrismShade change gameplay?",
      answer:
         "No. PrismShade only changes how the picture looks after Roblox draws it. It doesn't touch gameplay, " +
         "your account or other players.",
   },
   {
      question: "How do I remove PrismShade?",
      answer:
         "Quit PrismShade and move it from Applications to the Trash. Roblox keeps working. To get the original " +
         "copy of Roblox back, reinstall it from roblox.com.",
   },
];

interface HelpPageProps {
   overview: Overview | null;
   presets: PresetList | null;
   onReplayTour: () => void;
}

export default function HelpPage({ overview, presets, onReplayTour }: HelpPageProps) {
   const [tab, setTab] = useState<HelpTab>("questions");

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.help}
            title="Help"
            actions={
               <>
                  <button
                     type="button"
                     className="button"
                     title="A one-minute walk through the screens a new person uses"
                     onClick={onReplayTour}
                  >
                     <Compass size={14} aria-hidden />
                     Replay the tour
                  </button>
                  <Segmented label="Help section" value={tab} options={TABS} onChange={setTab} />
               </>
            }
         />

         {tab === "questions" && (
            <div className="questions">
               {QUESTIONS.map(({ question, answer }) => (
                  <details key={question} className="question">
                     <summary>{question}</summary>
                     <p>{answer}</p>
                  </details>
               ))}
            </div>
         )}

         {tab === "diagnostics" && <DiagnosticsPanel overview={overview} presets={presets} />}

         {tab === "about" && <AboutPanel overview={overview} />}
      </div>
   );
}
