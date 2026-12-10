import { ArrowSquareOut } from "@phosphor-icons/react";

import appIcon from "../../src-tauri/icons/128x128@2x.png";
import { openLink, type Overview } from "../api";
import { runtimeLabel } from "../status";

const CREDITS = [
   { name: "ReShade", detail: "The effect language and runtime PrismShade follows, by crosire and contributors." },
   { name: "Effect authors", detail: "Every effect belongs to its author. Their names and licences are in the effect files." },
   { name: "Tauri, React and Phosphor", detail: "The app framework, interface library and icons." },
   { name: "Blender and three.js", detail: "The 3D logo on Home is modelled in Blender and drawn with three.js." },
   { name: "@p9y3 on Discord", detail: "The interface reference Home's design started from." },
   { name: "Poly Haven", detail: "Meadow photograph by Sergej Majboroda, public domain (CC0)." },
   { name: "Jua", detail: "Font by the Jua Project Authors, under the SIL Open Font License." },
];

export default function AboutPanel({ overview }: { overview: Overview | null }) {
   const version = overview ? `Version ${overview.launcherVersion}` : "";
   const runtime = overview?.runtime.available ? `, runtime ${runtimeLabel(overview)}` : "";

   return (
      <>
         <section className="about-hero">
            <img src={appIcon} alt="" width={72} height={72} />
            <div>
               <h2 className="about-title">PrismShade</h2>
               <p className="about-subtitle">Shaders for Roblox on your Mac.</p>
               <p className="footnote">
                  {version}
                  {runtime}
               </p>
            </div>
            <button type="button" className="button about-link" onClick={() => void openLink("reshadeWebsite")}>
               reshade.me
               <ArrowSquareOut size={14} aria-hidden />
            </button>
         </section>

         <p className="prose">
            PrismShade adds post-processing to Roblox on macOS: colour grading, bloom, ambient occlusion, reflections,
            sharpening and more. It runs ReShade effects on Metal, and you pick and tune them in the overlay in game.
         </p>

         <dl className="credits">
            {CREDITS.map(({ name, detail }) => (
               <div key={name} className="credit">
                  <dt>{name}</dt>
                  <dd>{detail}</dd>
               </div>
            ))}
         </dl>
      </>
   );
}
