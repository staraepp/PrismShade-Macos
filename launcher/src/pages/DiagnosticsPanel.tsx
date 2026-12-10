import { ArrowsClockwise, Copy, FileText, FileZip } from "@phosphor-icons/react";
import { useCallback, useEffect, useState } from "react";

import {
   chooseSaveFile,
   cleanText,
   copyText,
   getDiagnostics,
   openLink,
   saveDiagnosticBundle,
   type Diagnostics,
   type EffectsSession,
   type Overview,
   type PresetList,
   type SessionJournal,
} from "../api";
import { gigabytes, shortHash, withHomeShortened } from "../format";
import { sessionMemoryNote, sessionsReport, sessionSummary } from "../sessions";

interface DiagnosticsPanelProps {
   overview: Overview | null;
   presets: PresetList | null;
}

interface Fact {
   label: string;
   value: string;
   isCode?: boolean;
   // Shown in place of a long value; the report and the tooltip keep the value.
   shown?: string;
}

interface FactSection {
   title: string;
   facts: Fact[];
   // Short values, laid out two to a row.
   paired?: boolean;
}

const UNKNOWN = "Unknown";

function macFacts(diagnostics: Diagnostics): Fact[] {
   const { mac } = diagnostics;
   const build = mac.macosBuild ? ` (${mac.macosBuild})` : "";

   return [
      { label: "macOS", value: mac.macosVersion ? `${mac.macosVersion}${build}` : UNKNOWN },
      { label: "Chip", value: mac.chip ?? UNKNOWN },
      { label: "Memory", value: mac.memoryBytes ? gigabytes(mac.memoryBytes) : UNKNOWN },
      { label: "Model", value: mac.model ? `${mac.model}, ${mac.architecture}` : mac.architecture },
   ];
}

function robloxFacts(overview: Overview): Fact[] {
   if (overview.roblox === null) {
      return [{ label: "Installed", value: `No. Looked in ${overview.searched.map(withHomeShortened).join(" and ")}` }];
   }

   const preparation = overview.preparation;
   const setUp = preparation === null ? UNKNOWN : `${preparation.prepared ? "Yes" : "No"}. ${preparation.detail}`;

   return [
      { label: "Version", value: overview.roblox.version ?? UNKNOWN },
      { label: "Built for", value: overview.roblox.architectures.join(", ") || UNKNOWN },
      { label: "Location", value: withHomeShortened(overview.roblox.app) },
      { label: "Set up for PrismShade", value: setUp },
      { label: "Can be changed by this account", value: overview.roblox.writable ? "Yes" : "No" },
      { label: "Open now", value: overview.robloxRunning ? "Yes" : "No" },
   ];
}

function prismShadeFacts(overview: Overview, presets: PresetList | null): Fact[] {
   const manifest = overview.runtime.manifest;
   const runtime = manifest ? `${manifest.version}, revision ${manifest.revision}, ${manifest.profile} profile` : UNKNOWN;
   const active = presets?.presets.find((preset) => preset.active);
   const missingEffects = active?.missingEffects ?? [];
   const notFound = missingEffects.length > 0 ? `. Not found: ${missingEffects.join(", ")}` : "";
   const activePreset = active ? `${active.name}${notFound}` : "None";

   return [
      { label: "Launcher", value: overview.launcherVersion },
      { label: "Runtime", value: overview.runtime.available ? runtime : "Missing from the app" },
      { label: "Runtime built for", value: overview.runtime.architectures.join(", ") || UNKNOWN },
      manifest
         ? { label: "Runtime SHA-256", value: manifest.sha256, shown: shortHash(manifest.sha256), isCode: true }
         : { label: "Runtime SHA-256", value: UNKNOWN },
      { label: "Loader", value: overview.loader ?? UNKNOWN },
      { label: "Preset", value: activePreset },
   ];
}

function counted(count: number, singular: string, plural: string): string {
   return `${count} ${count === 1 ? singular : plural}`;
}

function effectProblems(effects: EffectsSession): string {
   const problems: string[] = [];

   if (effects.failed.length > 0) {
      problems.push(`${counted(effects.failed.length, "effect", "effects")} failed to load`);
   }

   if (effects.faults.length > 0) {
      problems.push(counted(effects.faults.length, "GPU fault", "GPU faults"));
   }

   if (problems.length > 0) {
      return problems.join(", ");
   }

   return effects.wholeSession ? "None" : "None in its newest part";
}

// One line each, so the card fits under This Mac; the report carries the
// pixel format, the names and the log.
function effectsFacts(effects: EffectsSession | null): Fact[] {
   if (effects === null) {
      return [{ label: "Last game", value: "No effects recorded yet" }];
   }

   const techniques = effects.rendering.length;
   const onScreen = techniques === 0 ? "nothing on screen" : `${counted(techniques, "technique", "techniques")} on screen`;
   const frameSize = effects.frame?.split(" ")[0];

   return [
      { label: "Last game", value: frameSize ? `${frameSize}, ${onScreen}` : "Started, no game frame yet" },
      { label: "Problems", value: effectProblems(effects) },
   ];
}

// The newest session log outlives a restart, so it still says how the last game ended.
function sessionFacts(sessions: SessionJournal[]): Fact[] {
   if (sessions.length === 0) {
      return [{ label: "Last session", value: "None recorded yet" }];
   }

   const facts: Fact[] = [{ label: "Last session", value: sessionSummary(sessions[0]) }];
   const memory = sessionMemoryNote(sessions[0]);

   if (memory !== null) {
      facts.push({ label: "At its last heartbeat", value: memory });
   }

   return facts;
}

function effectsReport(effects: EffectsSession | null): string[] {
   if (effects === null) {
      return ["Effects log, last Roblox session", "  None recorded", ""];
   }

   const none = (items: string[]) => (items.length > 0 ? items.join(", ") : "none");

   return [
      "Effects log, last Roblox session",
      `  Started: ${effects.started ?? "unknown"}, pid ${effects.pid ?? "unknown"}`,
      `  Frame: ${effects.frame ?? "none"}`,
      `  Rendering: ${none(effects.rendering)}`,
      `  Failed to load: ${none(effects.failed)}`,
      ...effects.faults.map((fault) => `  GPU fault: ${fault}`),
      ...(effects.wholeSession ? [] : ["  Only the newest 1 MB of this session was read; earlier lines are not counted."]),
      effects.logTail,
      "",
   ];
}

function report(columns: FactSection[][], diagnostics: Diagnostics): string {
   const lines = ["PrismShade diagnostics", `Collected ${new Date().toISOString()}`, ""];

   for (const section of columns.flat()) {
      lines.push(section.title);

      for (const fact of section.facts) {
         lines.push(`  ${fact.label}: ${fact.value}`);
      }

      lines.push("");
   }

   lines.push(...effectsReport(diagnostics.effects));
   lines.push(...sessionsReport(diagnostics.sessions));
   lines.push("Last runtime load", `  ${diagnostics.lastBanner ?? "None recorded"}`);
   lines.push(`  ${diagnostics.lastGpu ?? "GPU: none recorded"}`, "");
   lines.push("YouTube background", `  ${diagnostics.youtubeProblem ?? "No problem recorded"}`, "");
   lines.push("Recent global log", diagnostics.globalLogTail || "  (empty)");

   return withHomeShortened(lines.join("\n"));
}

export default function DiagnosticsPanel({ overview, presets }: DiagnosticsPanelProps) {
   const [diagnostics, setDiagnostics] = useState<Diagnostics | null>(null);
   const [error, setError] = useState<string | null>(null);
   const [copied, setCopied] = useState(false);
   const [bundle, setBundle] = useState<"idle" | "saving" | string>("idle");

   const refresh = useCallback(async () => {
      setCopied(false);

      try {
         setDiagnostics(await getDiagnostics());
         setError(null);
      } catch (reason) {
         setError(String(reason));
      }
   }, []);

   useEffect(() => {
      void refresh();
   }, [refresh]);

   // The Effects card is short, so it shares the first column with This Mac. That column is the
   // tallest, so the log sits under the other two.
   const columns: FactSection[][] = [];

   if (diagnostics !== null) {
      columns.push([
         { title: "This Mac", facts: macFacts(diagnostics), paired: true },
         { title: "Effects", facts: [...effectsFacts(diagnostics.effects), ...sessionFacts(diagnostics.sessions)] },
      ]);
   }

   if (overview !== null) {
      columns.push([{ title: "Roblox", facts: robloxFacts(overview) }]);
      columns.push([{ title: "PrismShade", facts: prismShadeFacts(overview, presets) }]);
   }

   async function showSessionLog() {
      try {
         await openLink("sessionLog");
      } catch (reason) {
         setError(String(reason));
      }
   }

   async function showSessionLogs() {
      try {
         await openLink("sessionLogs");
      } catch (reason) {
         setError(String(reason));
      }
   }

   async function saveBundle() {
      if (diagnostics === null) {
         return;
      }

      try {
         const stamp = new Date().toISOString().slice(0, 16).replace("T", " ").replace(":", ".");
         const destination = await chooseSaveFile("Save the logs for the devs", `PrismShade logs ${stamp}.zip`, ["zip"]);

         if (destination === null) {
            return;
         }

         setBundle("saving");
         setError(null);
         await saveDiagnosticBundle(destination, report(columns, diagnostics));
         setBundle(`Saved ${withHomeShortened(destination)}. Send that file to the devs.`);
      } catch (reason) {
         setBundle("idle");
         setError(String(reason));
      }
   }

   async function copyReport() {
      if (diagnostics === null) {
         return;
      }

      try {
         await copyText(await cleanText(report(columns, diagnostics)));
         setCopied(true);
      } catch (reason) {
         setError(String(reason));
      }
   }

   return (
      <>
         <p className="panel-intro panel-intro-wide">
            After a crash or a restart, copy the report or save the logs as one file, and send it to the devs with a
            note about what you saw. Your name, home folder and Mac&apos;s network name are left out.
         </p>

         <div className="actions">
            <button
               type="button"
               className="button button-primary"
               disabled={diagnostics === null}
               onClick={() => void copyReport()}
            >
               <Copy size={15} aria-hidden />
               {copied ? "Copied" : "Copy report"}
            </button>
            <button
               type="button"
               className="button"
               disabled={diagnostics === null || bundle === "saving"}
               onClick={() => void saveBundle()}
            >
               <FileZip size={15} aria-hidden />
               {bundle === "saving" ? "Saving..." : "Save logs for the devs"}
            </button>
            <button type="button" className="button" onClick={() => void showSessionLog()}>
               <FileText size={15} aria-hidden />
               Session log
            </button>
            <button type="button" className="button" onClick={() => void openLink("globalLog")}>
               <FileText size={15} aria-hidden />
               Global log
            </button>
            <button type="button" className="button" onClick={() => void showSessionLogs()}>
               <FileText size={15} aria-hidden />
               All sessions
            </button>
            <button
               type="button"
               className="button button-icon"
               aria-label="Refresh"
               title="Refresh"
               onClick={() => void refresh()}
            >
               <ArrowsClockwise size={15} aria-hidden />
            </button>
         </div>

         {error && <p className="action-error">{error}</p>}
         {bundle !== "idle" && bundle !== "saving" && (
            <p className="panel-intro" role="status">
               {bundle}
            </p>
         )}

         <div className="facts">
            {columns.map((column) => (
               <div key={column[0].title} className="facts-column">
                  {column.map((section) => (
                     <section key={section.title} className="facts-card">
                        <h2 className="facts-title">{section.title}</h2>
                        <dl className={section.paired ? "facts-paired" : undefined}>
                           {section.facts.map((fact) => (
                              <div key={fact.label} className="fact">
                                 <dt>{fact.label}</dt>
                                 <dd
                                    className={fact.isCode ? "selectable fact-code" : "selectable"}
                                    title={fact.shown === undefined ? undefined : fact.value}
                                 >
                                    {fact.shown ?? fact.value}
                                 </dd>
                              </div>
                           ))}
                        </dl>
                     </section>
                  ))}
               </div>
            ))}
            {diagnostics !== null && (
               <details className="card facts-log">
                  <summary>Last runtime load and global log</summary>
                  <pre>
                     {diagnostics.lastBanner ??
                        "No load recorded. The runtime writes one each time it loads into Roblox."}
                     {diagnostics.lastGpu !== null && `\n${diagnostics.lastGpu}`}
                  </pre>
                  <pre className="log">
                     {withHomeShortened(diagnostics.globalLogTail) ||
                        "Nothing yet. The log starts with your first Play."}
                  </pre>
               </details>
            )}
         </div>
      </>
   );
}
