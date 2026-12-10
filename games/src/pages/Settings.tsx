import { ArrowCounterClockwise, FolderOpen, Plus, X } from "@phosphor-icons/react";
import { motion } from "motion/react";
import { useEffect, useState } from "react";

import {
   appInfo,
   chooseFolder,
   openPlace,
   type Animations,
   type AppInfo,
   type Place,
   type Settings as SettingsValues,
   type StartPage,
   type TileSize,
} from "../api";
import { AccentPicker, Segmented, Toggle } from "../components/controls";
import { Logo } from "../components/Logo";

interface SettingsProps {
   settings: SettingsValues;
   onChange: (settings: SettingsValues) => void;
   onFindGames: () => void;
   onRestartOnboarding: () => void;
}

const TILE_SIZES: readonly { value: TileSize; label: string }[] = [
   { value: "small", label: "Small" },
   { value: "medium", label: "Medium" },
   { value: "large", label: "Large" },
];

const ANIMATIONS: readonly { value: Animations; label: string }[] = [
   { value: "full", label: "Full" },
   { value: "reduced", label: "Reduced" },
];

const START_PAGES: readonly { value: StartPage; label: string }[] = [
   { value: "library", label: "Library" },
   { value: "lastGame", label: "Last played game" },
];

const SAFETY_RULES = [
   "A game is inspected first, and PrismShade says what it found before it loads anything.",
   "Changing a game's signature always asks you first. That choice cannot be turned off.",
   "Games with anti-cheat, online-only games, Mac App Store games and system apps are blocked.",
   "PrismShade adds graphics effects such as lighting, colour and depth. It does not change gameplay.",
] as const;

function Row({ title, text, children }: { title: string; text?: string; children: React.ReactNode }) {
   return (
      <div className="prefs__row">
         <div className="prefs__label">
            <h3 className="prefs__title">{title}</h3>
            {text !== undefined ? <p className="prefs__text">{text}</p> : null}
         </div>
         <div className="prefs__control">{children}</div>
      </div>
   );
}

const PREFS_VARIANTS = {
   hidden: {},
   shown: { transition: { staggerChildren: 0.06 } },
} as const;

const SECTION_VARIANTS = {
   hidden: { opacity: 0, y: 14 },
   shown: { opacity: 1, y: 0, transition: { type: "spring", stiffness: 300, damping: 32 } },
} as const;

function Section({ title, children }: { title: string; children: React.ReactNode }) {
   return (
      <motion.section className="prefs__section" variants={SECTION_VARIANTS}>
         <h2 className="prefs__heading">{title}</h2>
         <div className="prefs__card">{children}</div>
      </motion.section>
   );
}

function runtimeText(info: AppInfo | null): string {
   if (info === null) {
      return "Checking";
   }

   if (!info.runtime.available) {
      return "Missing from this app";
   }

   const version = info.runtime.version !== null ? `Version ${info.runtime.version}` : "Version unknown";
   const architectures = info.runtime.architectures.join(" and ");

   return architectures === "" ? version : `${version} for ${architectures}`;
}

export function Settings({ settings, onChange, onFindGames, onRestartOnboarding }: SettingsProps) {
   const [info, setInfo] = useState<AppInfo | null>(null);
   const [problem, setProblem] = useState<string | null>(null);

   useEffect(() => {
      appInfo()
         .then(setInfo)
         .catch((failure: unknown) => setProblem(String(failure)));
   }, []);

   const update = (change: Partial<SettingsValues>) => onChange({ ...settings, ...change });

   async function open(place: Place) {
      try {
         setProblem(null);
         await openPlace(place);
      } catch (failure) {
         setProblem(String(failure));
      }
   }

   async function addFolder() {
      const folder = await chooseFolder();

      if (folder !== null && !settings.scanFolders.includes(folder)) {
         update({ scanFolders: [...settings.scanFolders, folder] });
      }
   }

   return (
      <motion.div className="prefs" variants={PREFS_VARIANTS} initial="hidden" animate="shown">
         <header className="prefs__head">
            <h1 className="page-title">Settings</h1>
         </header>

         <Section title="Appearance">
            <Row title="Accent colour" text="Used for buttons, highlights and the active page.">
               <AccentPicker value={settings.accent} onChange={(accent) => update({ accent })} />
            </Row>
            <Row title="Animated background" text="A slow shader behind the whole app. Turn it off to save battery.">
               <Toggle
                  label="Animated background"
                  checked={settings.animatedBackground}
                  onChange={(animatedBackground) => update({ animatedBackground })}
               />
            </Row>
            <Row
               title="Protect my Mac from frozen games"
               text="If a game stops drawing while it waits on the GPU, PrismShade quits it after about 40 seconds so macOS does not hang with it."
            >
               <Toggle
                  label="Protect my Mac from frozen games"
                  checked={settings.watchdog}
                  onChange={(watchdog) => update({ watchdog })}
               />
            </Row>
            <Row title="Animations" text="Reduced keeps the interface still: no sliding, fading or moving shaders.">
               <Segmented
                  label="Animations"
                  value={settings.animations}
                  options={ANIMATIONS}
                  onChange={(animations) => update({ animations })}
               />
            </Row>
            <Row title="Game tile size" text="How large the games look on the Library page.">
               <Segmented
                  label="Game tile size"
                  value={settings.tileSize}
                  options={TILE_SIZES}
                  onChange={(tileSize) => update({ tileSize })}
               />
            </Row>
            <Row title="Jump back in banner" text="A large banner for the game you played last.">
               <Toggle
                  label="Jump back in banner"
                  checked={settings.showFeatured}
                  onChange={(showFeatured) => update({ showFeatured })}
               />
            </Row>
            <Row title="Running indicator" text="A small dot on games that are running.">
               <Toggle
                  label="Running indicator"
                  checked={settings.showRunningDots}
                  onChange={(showRunningDots) => update({ showRunningDots })}
               />
            </Row>
         </Section>

         <Section title="Library">
            <Row title="Open on" text="What you see when PrismShade Games starts.">
               <Segmented
                  label="Open on"
                  value={settings.startPage}
                  options={START_PAGES}
                  onChange={(startPage) => update({ startPage })}
               />
            </Row>
            <Row
               title="Where to look for games"
               text="Applications, Steam and Epic folders are always searched. Add any other folder here."
            >
               <button type="button" className="button" onClick={() => void addFolder()}>
                  <Plus size={14} weight="bold" aria-hidden="true" />
                  Add a folder
               </button>
            </Row>
            {settings.scanFolders.length > 0 ? (
               <ul className="folders">
                  {settings.scanFolders.map((folder) => (
                     <li key={folder} className="folders__item">
                        <span className="folders__path">{folder}</span>
                        <button
                           type="button"
                           className="icon-button icon-button--small"
                           aria-label={`Stop searching ${folder}`}
                           onClick={() => update({ scanFolders: settings.scanFolders.filter((other) => other !== folder) })}
                        >
                           <X size={12} weight="bold" aria-hidden="true" />
                        </button>
                     </li>
                  ))}
               </ul>
            ) : null}
            <Row title="Find games now" text="Search again and add what is new.">
               <button type="button" className="button" onClick={onFindGames}>
                  Find games
               </button>
            </Row>
         </Section>

         <Section title="What PrismShade does">
            <ul className="rules">
               {SAFETY_RULES.map((rule) => (
                  <li key={rule}>{rule}</li>
               ))}
            </ul>
         </Section>

         <Section title="Runtime and files">
            <Row title="PrismShade runtime" text={runtimeText(info)}>
               <span className={`pill${info?.runtime.available === false ? " pill--bad" : ""}`}>
                  {info === null ? "Checking" : info.runtime.available ? "Ready" : "Missing"}
               </span>
            </Row>
            <Row
               title="Open a folder"
               text="The launch log records every attempt to start a game, which helps when something does not load."
            >
               <button type="button" className="button" onClick={() => void open("log")}>
                  <FolderOpen size={14} aria-hidden="true" />
                  Launch log
               </button>
               <button type="button" className="button" onClick={() => void open("runtime")}>
                  Runtime
               </button>
               <button type="button" className="button" onClick={() => void open("data")}>
                  Library data
               </button>
            </Row>
            {problem !== null ? <p className="prefs__problem">{problem}</p> : null}
         </Section>

         <Section title="About">
            <div className="about">
               <Logo size={44} />
               <div className="about__text">
                  <p className="about__name">PrismShade Games</p>
                  <p className="muted">
                     {info === null ? "Version" : `Version ${info.version}`}
                     {info !== null ? ` on ${info.architecture === "aarch64" ? "Apple silicon" : "Intel"}` : ""}
                  </p>
               </div>
            </div>
            <Row title="Welcome tour" text="Walk through the first-run setup again. Your library stays as it is.">
               <button type="button" className="button" onClick={onRestartOnboarding}>
                  <ArrowCounterClockwise size={14} aria-hidden="true" />
                  Restart onboarding
               </button>
            </Row>
         </Section>
      </motion.div>
   );
}
