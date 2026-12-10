import { ArrowRight, WarningCircle } from "@phosphor-icons/react";
import { useState } from "react";

import { installApp, openInstalled, type InstallStatus, type Installed } from "../api";
import { GamesStep } from "../components/GamesStep";
import { DrawnCheck, WizardShell } from "../components/WizardShell";
import { describeInstall } from "../library";

interface InstallerProps {
   status: InstallStatus;
}

const NO_GAMES = new Set<string>();

const STEPS = ["Welcome", "Install", "Games", "Finish"] as const;

type Phase = "welcome" | "installing" | "failed" | "games" | "done";

const PHASE_STEP: Record<Phase, number> = { welcome: 0, installing: 1, failed: 1, games: 2, done: 3 };

export function Installer({ status }: InstallerProps) {
   const [phase, setPhase] = useState<Phase>("welcome");
   const [installed, setInstalled] = useState<Installed | null>(null);
   const [problem, setProblem] = useState<string | null>(null);
   const [added, setAdded] = useState(0);
   const copy = describeInstall(status);
   const step = PHASE_STEP[phase];

   async function install() {
      setPhase("installing");
      setProblem(null);

      try {
         setInstalled(await installApp());
         setPhase("games");
      } catch (failure) {
         setProblem(String(failure));
         setPhase("failed");
      }
   }

   async function finish() {
      try {
         await openInstalled();
      } catch (failure) {
         setProblem(String(failure));
      }
   }

   return (
      <WizardShell steps={STEPS} step={step} contentKey={phase} label="PrismShade Games installer">
            {phase === "welcome" ? (
               <>
                  <h1 className="wizard__title">{copy.title}</h1>
                  <p className="wizard__text">{copy.text}</p>
                  <ul className="install-list">
                     <li>
                        <span className="install-list__label">App</span>
                        <span className="install-list__value">{status.installPath}</span>
                     </li>
                     <li>
                        <span className="install-list__label">Version</span>
                        <span className="install-list__value">
                           {status.installedVersion !== null && status.installedVersion !== status.version
                              ? `${status.installedVersion} to ${status.version}`
                              : status.version}
                        </span>
                     </li>
                     <li>
                        <span className="install-list__label">Runtime</span>
                        <span className="install-list__value">Copied to Application Support, outside the app</span>
                     </li>
                  </ul>
                  <div className="wizard__actions">
                     <span className="wizard__spacer" />
                     <button type="button" className="button button--primary" onClick={() => void install()}>
                        {copy.action}
                        <ArrowRight size={14} weight="bold" aria-hidden="true" />
                     </button>
                  </div>
               </>
            ) : null}

            {phase === "installing" ? (
               <>
                  <h1 className="wizard__title">Installing</h1>
                  <div className="check">
                     <span className="spinner" role="status" aria-label="Installing" />
                     <span>Copying the app and setting up the runtime</span>
                  </div>
               </>
            ) : null}

            {phase === "failed" ? (
               <>
                  <h1 className="wizard__title">The install did not finish</h1>
                  <div className="check check--bad">
                     <WarningCircle size={20} weight="fill" aria-hidden="true" />
                     <span>{problem}</span>
                  </div>
                  <div className="wizard__actions">
                     <span className="wizard__spacer" />
                     <button type="button" className="button button--primary" onClick={() => void install()}>
                        Try again
                     </button>
                  </div>
               </>
            ) : null}

            {phase === "games" ? (
               <>
                  <h1 className="wizard__title">Add games</h1>
                  <p className="wizard__text">Optional. Pick any games you want in your library now, or add them later from the app.</p>
                  <GamesStep
                     known={NO_GAMES}
                     onFinish={(count) => {
                        setAdded(count);
                        setPhase("done");
                     }}
                  />
               </>
            ) : null}

            {phase === "done" ? (
               <>
                  <DrawnCheck />
                  <h1 className="wizard__title">PrismShade Games is ready</h1>
                  <p className="wizard__text">
                     {installed?.runtimeVersion != null ? `Runtime ${installed.runtimeVersion} is set up. ` : ""}
                     {added > 0 ? `${added} ${added === 1 ? "game was" : "games were"} added. ` : ""}
                     You can eject the disk image after this. Opening it again later updates PrismShade Games.
                  </p>
                  {problem !== null ? <p className="setting__error">{problem}</p> : null}
                  <div className="wizard__actions">
                     <span className="wizard__spacer" />
                     <button type="button" className="button button--primary" onClick={() => void finish()}>
                        Open PrismShade Games
                     </button>
                  </div>
               </>
            ) : null}
      </WizardShell>
   );
}
