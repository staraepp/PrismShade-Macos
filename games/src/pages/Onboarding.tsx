import { ArrowRight, Check, Crosshair, MagicWand, ShieldCheck, Warning } from "@phosphor-icons/react";
import { motion } from "motion/react";
import { useEffect, useState } from "react";

import { appInfo, type AppInfo, type Settings, type TileSize } from "../api";
import { AccentPicker, Segmented } from "../components/controls";
import { GamesStep } from "../components/GamesStep";
import { DrawnCheck, WizardShell } from "../components/WizardShell";

interface OnboardingProps {
   settings: Settings;
   known: Set<string>;
   onChange: (settings: Settings) => void;
   onGamesAdded: () => void;
   onDone: () => void;
}

const STEPS = ["Welcome", "How it works", "Make it yours", "Runtime", "Games", "Ready"] as const;

const TILE_SIZES: readonly { value: TileSize; label: string }[] = [
   { value: "small", label: "Small" },
   { value: "medium", label: "Medium" },
   { value: "large", label: "Large" },
];

const IDEAS_VARIANTS = {
   hidden: {},
   shown: { transition: { staggerChildren: 0.09, delayChildren: 0.1 } },
} as const;

const IDEA_VARIANTS = {
   hidden: { opacity: 0, y: 14 },
   shown: { opacity: 1, y: 0, transition: { type: "spring", stiffness: 320, damping: 30 } },
} as const;

function Idea({ icon, title, text }: { icon: React.ReactNode; title: string; text: string }) {
   return (
      <motion.li className="idea" variants={IDEA_VARIANTS}>
         <span className="idea__icon" aria-hidden="true">
            {icon}
         </span>
         <span>
            <span className="idea__title">{title}</span>
            <span className="idea__text">{text}</span>
         </span>
      </motion.li>
   );
}

function RuntimeStep({ onNext }: { onNext: () => void }) {
   const [info, setInfo] = useState<AppInfo | null>(null);
   const [problem, setProblem] = useState<string | null>(null);

   useEffect(() => {
      appInfo()
         .then(setInfo)
         .catch((failure: unknown) => setProblem(String(failure)));
   }, []);

   const ready = info?.runtime.available === true;

   return (
      <>
         <h1 className="wizard__title">Checking the PrismShade runtime</h1>
         <p className="wizard__text">The runtime is the part that draws the effects inside a game.</p>
         <div className={`check${ready ? " check--ok" : info !== null || problem !== null ? " check--bad" : ""}`}>
            {info === null && problem === null ? (
               <span className="spinner" role="status" aria-label="Checking" />
            ) : ready ? (
               <Check size={20} weight="bold" aria-hidden="true" />
            ) : (
               <Warning size={20} weight="fill" aria-hidden="true" />
            )}
            <span>
               {problem !== null
                  ? problem
                  : info === null
                    ? "Looking for the runtime"
                    : ready
                      ? `Ready${info.runtime.version !== null ? `, version ${info.runtime.version}` : ""}${
                           info.runtime.architectures.length > 0 ? ` (${info.runtime.architectures.join(" and ")})` : ""
                        }`
                      : "The runtime is missing from this app, so games cannot load effects. Reinstall PrismShade Games from its disk image."}
            </span>
         </div>
         <div className="wizard__actions">
            <span className="wizard__spacer" />
            <button type="button" className="button button--primary" onClick={onNext}>
               Continue
               <ArrowRight size={14} weight="bold" aria-hidden="true" />
            </button>
         </div>
      </>
   );
}

export function Onboarding({ settings, known, onChange, onGamesAdded, onDone }: OnboardingProps) {
   const [step, setStep] = useState(0);
   const next = () => setStep((current) => Math.min(current + 1, STEPS.length - 1));
   const last = step === STEPS.length - 1;

   return (
      <WizardShell steps={STEPS} step={step} contentKey={String(step)} label="Welcome to PrismShade" overlay>
            {step === 0 ? (
               <>
                  <h1 className="wizard__title wizard__title--big">Welcome to PrismShade</h1>
                  <p className="wizard__text">
                     Lighting, colour and depth effects for the single-player games on your Mac. This takes about a minute.
                  </p>
                  <div className="wizard__actions wizard__actions--center">
                     <button type="button" className="button button--primary" onClick={next}>
                        Get started
                        <ArrowRight size={14} weight="bold" aria-hidden="true" />
                     </button>
                  </div>
               </>
            ) : null}

            {step === 1 ? (
               <>
                  <h1 className="wizard__title">How it works</h1>
                  <motion.ul className="ideas" variants={IDEAS_VARIANTS} initial="hidden" animate="shown">
                     <Idea
                        icon={<Crosshair size={20} />}
                        title="Pick a game"
                        text="Add games from your Mac. PrismShade finds most of them for you."
                     />
                     <Idea
                        icon={<ShieldCheck size={20} />}
                        title="It checks the game first"
                        text="You see what PrismShade found. It asks before changing anything, and blocks games with anti-cheat or online-only play."
                     />
                     <Idea
                        icon={<MagicWand size={20} />}
                        title="Play with effects"
                        text="Press Play here instead of opening the game yourself. The effects load as the game starts."
                     />
                  </motion.ul>
                  <div className="wizard__actions">
                     <span className="wizard__spacer" />
                     <button type="button" className="button button--primary" onClick={next}>
                        Continue
                        <ArrowRight size={14} weight="bold" aria-hidden="true" />
                     </button>
                  </div>
               </>
            ) : null}

            {step === 2 ? (
               <>
                  <h1 className="wizard__title">Make it yours</h1>
                  <p className="wizard__text">You can change these later in Settings.</p>
                  <div className="wizard__choices">
                     <div className="wizard__choice">
                        <span className="wizard__choice-label">Accent colour</span>
                        <AccentPicker value={settings.accent} onChange={(accent) => onChange({ ...settings, accent })} />
                     </div>
                     <div className="wizard__choice">
                        <span className="wizard__choice-label">Game tile size</span>
                        <Segmented
                           label="Game tile size"
                           value={settings.tileSize}
                           options={TILE_SIZES}
                           onChange={(tileSize) => onChange({ ...settings, tileSize })}
                        />
                     </div>
                  </div>
                  <div className="wizard__actions">
                     <span className="wizard__spacer" />
                     <button type="button" className="button button--primary" onClick={next}>
                        Continue
                        <ArrowRight size={14} weight="bold" aria-hidden="true" />
                     </button>
                  </div>
               </>
            ) : null}

            {step === 3 ? <RuntimeStep onNext={next} /> : null}

            {step === 4 ? (
               <>
                  <h1 className="wizard__title">Add your games</h1>
                  <p className="wizard__text">
                     {known.size > 0
                        ? `${known.size} ${known.size === 1 ? "game is" : "games are"} already in your library. Add more, or skip.`
                        : "These look like games on your Mac. Pick the ones you want, or skip and add them later."}
                  </p>
                  <GamesStep
                     known={known}
                     onFinish={(added) => {
                        if (added > 0) {
                           onGamesAdded();
                        }

                        next();
                     }}
                  />
               </>
            ) : null}

            {last ? (
               <>
                  <DrawnCheck />
                  <h1 className="wizard__title wizard__title--big">You are ready</h1>
                  <p className="wizard__text">
                     Open a game in your library and press Play. The first launch of each game may ask you to confirm a change to its signature.
                  </p>
                  <div className="wizard__actions wizard__actions--center">
                     <button type="button" className="button button--primary" onClick={onDone}>
                        Open my library
                     </button>
                  </div>
               </>
            ) : null}
      </WizardShell>
   );
}
