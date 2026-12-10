import { CheckCircle, FolderOpen, Play, Prohibit, Star, Trash } from "@phosphor-icons/react";
import * as Tabs from "@radix-ui/react-tabs";
import { AnimatePresence, motion } from "motion/react";
import { useEffect, useId, useState } from "react";

import {
   iconUrl,
   inspectGame,
   launchGame,
   prepareGame,
   revealGame,
   removeGame,
   setGameFavorite,
   setGameHandoff,
   type GameCard,
   type GameReport,
} from "../api";
import { toCss } from "../colour";
import { Tip } from "../components/controls";
import { Modal } from "../components/Modal";
import { SessionCard } from "../components/SessionCard";
import { Aurora } from "../components/Shader";
import { useGameColour } from "../hooks/useGameColour";
import { useNow } from "../hooks/useNow";
import {
   canLoad,
   describeDelivery,
   graphicsText,
   isHandoffName,
   lastPlayedText,
   needsResign,
   storeText,
   VERDICT_LABELS,
} from "../library";

type Tab = "overview" | "settings";

type Phase =
   | { kind: "idle" }
   | { kind: "confirming" }
   | { kind: "working"; step: string }
   | { kind: "done"; ok: boolean; message: string };

interface GameViewProps {
   game: GameCard;
   onChanged: () => void;
   onClosed: () => void;
}

function useReport(path: string): { report: GameReport | null; error: string | null } {
   const [state, setState] = useState<{ path: string; report: GameReport | null; error: string | null } | null>(null);

   useEffect(() => {
      let current = true;

      inspectGame(path)
         .then((report) => current && setState({ path, report, error: null }))
         .catch((error: unknown) => current && setState({ path, report: null, error: String(error) }));

      return () => {
         current = false;
      };
   }, [path]);

   return state !== null && state.path === path ? state : { report: null, error: null };
}

export function GameView({ game, onChanged, onClosed }: GameViewProps) {
   const [tab, setTab] = useState<Tab>("overview");
   const [phase, setPhase] = useState<Phase>({ kind: "idle" });
   const { report, error } = useReport(game.path);
   const icon = iconUrl(game.icon);
   const colour = useGameColour(game.name, icon);
   const now = useNow(30_000);
   const busy = phase.kind === "working";
   const loadable = report !== null && canLoad(report) && !game.missing;
   const playDisabled = !loadable || busy || game.running;

   useEffect(() => {
      setTab("overview");
      setPhase({ kind: "idle" });
   }, [game.path]);

   async function run(confirmedResign: boolean) {
      setPhase({ kind: "working", step: "Preparing the game" });

      try {
         const prepared = await prepareGame(game.path, confirmedResign);

         if (prepared.needsConfirmation) {
            setPhase({ kind: "confirming" });
            return;
         }

         if (!prepared.success) {
            setPhase({ kind: "done", ok: false, message: prepared.output || "Preparing the game failed." });
            return;
         }

         setPhase({ kind: "working", step: "Starting the game with PrismShade" });

         const result = await launchGame(game.path);

         setPhase({
            kind: "done",
            ok: result.started && result.runtimeLoaded,
            message: result.detail,
         });
      } catch (failure) {
         setPhase({ kind: "done", ok: false, message: String(failure) });
      } finally {
         onChanged();
      }
   }

   function play() {
      if (report !== null && needsResign(report)) {
         setPhase({ kind: "confirming" });
         return;
      }

      void run(false);
   }

   const tabLine = useId();

   return (
      <div className="game" style={{ "--tint": toCss(colour) } as React.CSSProperties}>
         <header className="hero">
            <Aurora colour={colour} className="hero__shader" quiet />
            <div className="hero__shade" />
            <div className="hero__content">
               <motion.span
                  className="hero__icon"
                  aria-hidden="true"
                  initial={{ opacity: 0, scale: 0.8, rotate: -13 }}
                  animate={{ opacity: 1, scale: 1, rotate: 0 }}
                  transition={{ type: "spring", stiffness: 200, damping: 20 }}
               >
                  {icon !== null ? <img src={icon} alt="" draggable={false} /> : <span>{game.name.slice(0, 1)}</span>}
               </motion.span>
               <div className="hero__text">
                  <motion.p
                     className="hero__kicker"
                     initial={{ opacity: 0, y: 8 }}
                     animate={{ opacity: 1, y: 0 }}
                     transition={{ delay: 0.08 }}
                  >
                     {game.running ? "Running now" : `Last played ${lastPlayedText(game.lastPlayed, now)}`}
                  </motion.p>
                  <motion.h1
                     className="hero__title"
                     initial={{ opacity: 0, y: 12 }}
                     animate={{ opacity: 1, y: 0 }}
                     transition={{ delay: 0.14, type: "spring", stiffness: 260, damping: 28 }}
                  >
                     {game.name}
                  </motion.h1>
                  <motion.div
                     className="hero__actions"
                     initial={{ opacity: 0, y: 12 }}
                     animate={{ opacity: 1, y: 0 }}
                     transition={{ delay: 0.22, type: "spring", stiffness: 260, damping: 28 }}
                  >
                     <motion.button
                        type="button"
                        className="play"
                        disabled={playDisabled}
                        onClick={play}
                        whileTap={{ scale: 0.96 }}
                     >
                        <Play size={18} weight="fill" aria-hidden="true" />
                        <AnimatePresence mode="wait" initial={false}>
                           <motion.span
                              key={game.running ? "running" : busy ? "working" : "play"}
                              initial={{ opacity: 0, y: 6 }}
                              animate={{ opacity: 1, y: 0 }}
                              exit={{ opacity: 0, y: -6 }}
                              transition={{ duration: 0.12 }}
                           >
                              {game.running ? "Running" : busy ? "Working" : "Play"}
                           </motion.span>
                        </AnimatePresence>
                     </motion.button>
                     <Tip label={game.favorite ? "Remove from favorites" : "Add to favorites"}>
                        <motion.button
                           type="button"
                           className={`icon-button icon-button--large${game.favorite ? " icon-button--on" : ""}`}
                           aria-pressed={game.favorite}
                           aria-label={game.favorite ? "Remove from favorites" : "Add to favorites"}
                           whileTap={{ scale: 0.88, rotate: 13 }}
                           onClick={() => void setGameFavorite(game.path, !game.favorite).then(onChanged)}
                        >
                           <Star size={18} weight={game.favorite ? "fill" : "regular"} aria-hidden="true" />
                        </motion.button>
                     </Tip>
                  </motion.div>
               </div>
            </div>
         </header>

         <Tabs.Root className="game__body" value={tab} onValueChange={(value) => setTab(value as Tab)}>
            <Tabs.List className="tabs" aria-label="Game sections">
               {(["overview", "settings"] as const).map((name) => (
                  <Tabs.Trigger key={name} value={name} className="tab">
                     {tab === name ? (
                        <motion.span
                           className="tab__line"
                           layoutId={tabLine}
                           transition={{ type: "spring", stiffness: 520, damping: 40 }}
                        />
                     ) : null}
                     {name === "overview" ? "Overview" : "Settings"}
                  </Tabs.Trigger>
               ))}
            </Tabs.List>

            <AnimatePresence initial={false}>
               <Outcome phase={phase} />
            </AnimatePresence>

            <Tabs.Content value="overview" className="tabpanel">
               <Overview report={report} error={error} missing={game.missing} />
               {game.missing ? null : <SessionCard path={game.path} running={game.running} />}
            </Tabs.Content>
            <Tabs.Content value="settings" className="tabpanel">
               <Settings game={game} onChanged={onChanged} onRemoved={onClosed} />
            </Tabs.Content>
         </Tabs.Root>

         <Modal
            open={phase.kind === "confirming"}
            onOpenChange={(open) => !open && setPhase({ kind: "idle" })}
            title="This game has to be re-signed"
            description={`macOS refuses to load PrismShade into ${report?.name ?? "this game"} while it carries its current signature.`}
            footer={
               <>
                  <button type="button" className="button" onClick={() => setPhase({ kind: "idle" })}>
                     Cancel
                  </button>
                  <button type="button" className="button button--primary" onClick={() => void run(true)}>
                     Re-sign and play
                  </button>
               </>
            }
         >
            <p className="modal__copy">
               PrismShade can re-sign the game with an ad-hoc signature on this Mac. The game keeps working, but its
               original signature is replaced, so a store may ask to repair it later.
            </p>
         </Modal>
      </div>
   );
}

interface OutcomeProps {
   phase: Phase;
}

const NOTICE_MOTION = {
   initial: { opacity: 0, y: -8, height: 0 },
   animate: { opacity: 1, y: 0, height: "auto" },
   exit: { opacity: 0, y: -8, height: 0 },
   transition: { type: "spring", stiffness: 340, damping: 34 },
} as const;

function Outcome({ phase }: OutcomeProps) {
   if (phase.kind === "working") {
      return (
         <motion.section key="working" className="notice" role="status" {...NOTICE_MOTION}>
            <span className="spinner" aria-hidden="true" />
            <p className="notice__line">{phase.step}</p>
         </motion.section>
      );
   }

   if (phase.kind === "done") {
      return (
         <motion.section
            key="done"
            className={`notice ${phase.ok ? "notice--ok" : "notice--bad"}`}
            role="status"
            {...NOTICE_MOTION}
         >
            {phase.ok ? (
               <CheckCircle size={22} weight="fill" aria-hidden="true" />
            ) : (
               <Prohibit size={22} weight="fill" aria-hidden="true" />
            )}
            <div className="notice__body">
               <h2 className="notice__title">{phase.ok ? "PrismShade is running in the game" : "The game did not start with PrismShade"}</h2>
               <pre className="notice__detail">{phase.message}</pre>
            </div>
         </motion.section>
      );
   }

   return null;
}

interface OverviewProps {
   report: GameReport | null;
   error: string | null;
   missing: boolean;
}

function Overview({ report, error, missing }: OverviewProps) {
   if (missing) {
      return <p className="muted">This game is no longer where it was added. Remove it from the library and add it again.</p>;
   }

   if (error !== null) {
      return <p className="muted">The game could not be checked: {error}</p>;
   }

   if (report === null) {
      return <p className="muted">Checking the game</p>;
   }

   const facts: [string, string][] = [
      ["Runs as", report.architectures.join(" and ") || "Unknown"],
      ["Signature", signatureText(report)],
      ["Graphics", graphicsText(report.clues.graphics) || "Not detected"],
      ["Engine", report.clues.engines.join(", ") || "Not detected"],
      ["Store", storeText(report.clues.stores) || "None detected"],
   ];

   return (
      <div className="overview">
         <div className={`status status--${report.verdict}`}>
            <span className="status__dot" aria-hidden="true" />
            <div>
               <h2 className="status__label">{VERDICT_LABELS[report.verdict]}</h2>
               <p className="status__text">{describeDelivery(report.delivery)}</p>
            </div>
         </div>

         {report.warnings.length > 0 ? (
            <ul className="warnings">
               {report.warnings.map((warning) => (
                  <li key={warning.code} className={`warning warning--${warning.severity}`}>
                     {warning.message}
                  </li>
               ))}
            </ul>
         ) : null}

         <details className="details">
            <summary>Technical details</summary>
            <dl className="facts">
               {facts.map(([label, value]) => (
                  <div key={label} className="facts__item">
                     <dt>{label}</dt>
                     <dd>{value}</dd>
                  </div>
               ))}
            </dl>
         </details>
      </div>
   );
}

function signatureText(report: GameReport): string {
   const names: Record<GameReport["signature"]["kind"], string> = {
      adHoc: "Ad-hoc",
      developerId: "Developer ID",
      macAppStore: "Mac App Store",
      apple: "Apple",
      other: "Other",
      unsigned: "Unsigned",
   };
   const hardened = report.signature.hardenedRuntime ? ", hardened runtime" : "";

   return `${names[report.signature.kind]}${hardened}`;
}

interface SettingsProps {
   game: GameCard;
   onChanged: () => void;
   onRemoved: () => void;
}

function Settings({ game, onChanged, onRemoved }: SettingsProps) {
   const [handoff, setHandoff] = useState(game.handoffEnv ?? "");
   const [saved, setSaved] = useState(false);
   const valid = isHandoffName(handoff.trim());
   const changed = handoff.trim() !== (game.handoffEnv ?? "");

   useEffect(() => {
      setHandoff(game.handoffEnv ?? "");
      setSaved(false);
   }, [game.path, game.handoffEnv]);

   async function save() {
      await setGameHandoff(game.path, handoff.trim() === "" ? null : handoff.trim());
      setSaved(true);
      onChanged();
   }

   return (
      <div className="settings">
         <section className="setting">
            <h2 className="setting__title">Store hand-over</h2>
            <p className="setting__text">
               Some store launchers start the game themselves and pass it a value in an environment variable, such as
               EALaunchCode for the EA app. Enter the name here and PrismShade carries that value over when it starts
               the game. Leave it empty for any other game.
            </p>
            <div className="setting__control">
               <input
                  className="field"
                  value={handoff}
                  placeholder="Variable name"
                  aria-label="Store hand-over variable name"
                  aria-invalid={!valid}
                  spellCheck={false}
                  autoCapitalize="off"
                  onChange={(event) => {
                     setHandoff(event.target.value);
                     setSaved(false);
                  }}
               />
               <button type="button" className="button" disabled={!valid || !changed} onClick={() => void save()}>
                  Save
               </button>
            </div>
            {!valid ? <p className="setting__error">Use letters, digits and underscores, and do not start with a digit.</p> : null}
            {saved && !changed ? <p className="setting__ok">Saved.</p> : null}
         </section>

         <section className="setting">
            <h2 className="setting__title">Library</h2>
            <div className="setting__control">
               <button type="button" className="button" onClick={() => void revealGame(game.path)}>
                  <FolderOpen size={16} aria-hidden="true" /> Show in Finder
               </button>
               <button
                  type="button"
                  className="button button--danger"
                  onClick={() => void removeGame(game.path).then(() => { onChanged(); onRemoved(); })}
               >
                  <Trash size={16} aria-hidden="true" /> Remove from library
               </button>
            </div>
            <p className="setting__text">
               Removing a game only takes it off this list. The game itself is not touched.
            </p>
         </section>
         <p className="muted settings__path">{game.path}</p>
      </div>
   );
}
