import { CheckCircle, CircleNotch, Export, FolderOpen, Play, Warning } from "@phosphor-icons/react";
import { useEffect, useRef, useState, type CSSProperties } from "react";

import {
   cancelClipExport,
   clipExportStatus,
   onClipExport,
   showExport,
   startClipExport,
   type Clip,
   type ExportCodec,
   type ExportUpdate,
} from "../api";
import { clipSize, clipTimecode, laterExportUpdate } from "../clips";
import type { ClipTrim } from "./ClipTimeline";
import Segmented from "./Segmented";
import Toggle from "./Toggle";

// Heights offered below the recording's own.
const SMALLER_HEIGHTS = [1440, 1080, 720, 480];
// Rates offered below the recording's own.
const SLOWER_RATES = [30];
// Without a cap the export takes 60 frames a second.
const UNCAPPED_RATE = 60;
// The export's own bit rates (ps_export_bit_rate), for the size estimate.
const BITS_PER_PIXEL: Record<ExportCodec, number> = { h264: 0.15, hevc: 0.1 };
// The time left shows once the export has written for this long.
const RATE_SETTLES_MS = 1500;

const CODECS: { value: ExportCodec; label: string }[] = [
   { value: "h264", label: "H.264" },
   { value: "hevc", label: "HEVC" },
];

const CODEC_HINTS: Record<ExportCodec, string> = {
   h264: "Plays everywhere, including Discord and older phones.",
   hevc: "About a third smaller, for newer Macs, iPhones and editors.",
};

interface ExportPanelProps {
   clip: Clip;
   title: string;
   times: number[];
   trim: ClipTrim;
   // The look the export goes through, or null to export as recorded.
   lookName: string | null;
   // Puts the look's latest changes in the clip before the export reads it.
   beforeExport: () => Promise<void>;
}

function running(update: ExportUpdate | null): boolean {
   return update !== null && (update.progress.phase === "preparing" || update.progress.phase === "writing");
}

function fileName(path: string): string {
   return path.slice(path.lastIndexOf("/") + 1);
}

function timeLeft(seconds: number): string {
   if (seconds < 60) {
      return `about ${Math.max(1, Math.round(seconds))} s left`;
   }

   return `about ${Math.round(seconds / 60)} min left`;
}

// The export's settings, then its progress, then where the video went. Only one
// export runs at a time; it carries on when the editor closes and shows here again,
// from any clip, while it runs.
export default function ExportPanel({ clip, title, times, trim, lookName, beforeExport }: ExportPanelProps) {
   const baseRate = clip.frameRateCap > 0 ? clip.frameRateCap : UNCAPPED_RATE;
   const hasSound = clip.sound === "recorded" || clip.sound === "partial";
   const [height, setHeight] = useState<number | null>(null);
   const [rate, setRate] = useState<number | null>(null);
   const [codec, setCodec] = useState<ExportCodec>("h264");
   const [sound, setSound] = useState(hasSound);
   const [update, setUpdate] = useState<ExportUpdate | null>(null);
   const [dismissed, setDismissed] = useState<number | null>(null);
   const [starting, setStarting] = useState(false);
   const [problem, setProblem] = useState<string | null>(null);
   const [secondsLeft, setSecondsLeft] = useState<number | null>(null);
   // When the shown export first wrote, for the time left.
   const writingSince = useRef<{ id: number; at: number; written: number } | null>(null);

   useEffect(() => {
      let live = true;
      const listening = onClipExport((next) => {
         if (!live) {
            return;
         }

         if (next.progress.phase === "writing") {
            const { written, frames } = next.progress;
            const at = performance.now();
            const since = writingSince.current;

            if (since === null || since.id !== next.id) {
               writingSince.current = { id: next.id, at, written };
               setSecondsLeft(null);
            } else if (at - since.at >= RATE_SETTLES_MS && written > since.written) {
               setSecondsLeft(((frames - written) * (at - since.at)) / (written - since.written) / 1000);
            }
         }

         setUpdate((current) => laterExportUpdate(current, next));
      });

      clipExportStatus()
         .then((latest) => live && latest !== null && setUpdate((current) => current ?? latest))
         .catch(() => undefined);

      return () => {
         live = false;
         void listening.then((unlisten) => unlisten());
      };
   }, []);

   const heights = SMALLER_HEIGHTS.filter((rows) => rows < clip.height);
   const rates = SLOWER_RATES.filter((fps) => fps < baseRate);
   const trimmed = trim.start > 0 || trim.end < times.length - 1;
   // As the transport reads them: the kept part between its frames, or the clip's length.
   const keptMs = trimmed ? (times[trim.end] ?? 0) - (times[trim.start] ?? 0) : clip.durationMs;
   const exportedMs = keptMs + 1000 / baseRate;
   const rows = height ?? clip.height;
   const columns = Math.round((clip.width * rows) / Math.max(1, clip.height));
   const estimate = (columns * rows * (rate ?? baseRate) * BITS_PER_PIXEL[codec] * exportedMs) / 8000;

   const shown = update !== null && update.id !== dismissed && (running(update) || update.clip === clip.id) ? update : null;
   const busy = running(shown);

   const start = () => {
      setStarting(true);
      setProblem(null);
      beforeExport()
         .then(() =>
            startClipExport({
               title,
               first: trim.start,
               last: trim.end,
               height,
               fps: rate,
               codec,
               sound: hasSound && sound,
            }),
         )
         .then((started) => setUpdate((current) => laterExportUpdate(current, started)))
         .catch((reason: unknown) => setProblem(String(reason)))
         .finally(() => setStarting(false));
   };

   return (
      <aside className="side-panel export-panel" aria-label="Export">
         <div className="side-panel-body">
            {busy && shown !== null ? (
               <ExportProgressView update={shown} secondsLeft={secondsLeft} />
            ) : (
               <>
                  {shown?.progress.phase === "done" && <ExportDone update={shown} seconds={shown.progress.seconds} notes={shown.progress.notes} />}
                  {shown?.progress.phase === "failed" && (
                     <p className="action-error export-outcome" role="alert">
                        <Warning size={14} weight="fill" aria-hidden />
                        The export didn't finish: {shown.progress.reason}
                     </p>
                  )}
                  {shown?.progress.phase === "cancelled" && (
                     <p className="export-outcome" role="status">
                        The export was cancelled, and nothing was kept.
                     </p>
                  )}

                  <dl className="export-summary">
                     <div>
                        <dt>Part</dt>
                        <dd>
                           {trimmed
                              ? `${clipTimecode(times[trim.start] ?? 0)} to ${clipTimecode(times[trim.end] ?? 0)}`
                              : "The whole clip"}
                           , {clipTimecode(keptMs)}
                        </dd>
                     </div>
                     <div>
                        <dt>Look</dt>
                        <dd>{lookName ?? "None, as recorded"}</dd>
                     </div>
                  </dl>

                  <div className="export-field">
                     <label htmlFor="export-size">Size</label>
                     <select
                        id="export-size"
                        className="select"
                        value={height ?? ""}
                        onChange={(event) => setHeight(event.target.value === "" ? null : Number(event.target.value))}
                     >
                        <option value="">{clip.height}p, as recorded</option>
                        {heights.map((rows) => (
                           <option key={rows} value={rows}>
                              {rows}p
                           </option>
                        ))}
                     </select>
                  </div>

                  <div className="export-field">
                     <span className="export-label">Frame rate</span>
                     {rates.length > 0 ? (
                        <Segmented
                           label="Frame rate"
                           value={String(rate ?? baseRate)}
                           options={[baseRate, ...rates].map((fps) => ({ value: String(fps), label: `${fps} fps` }))}
                           onChange={(value) => setRate(Number(value) === baseRate ? null : Number(value))}
                        />
                     ) : (
                        <span className="export-value">{baseRate} frames a second</span>
                     )}
                  </div>

                  <div className="export-field">
                     <span className="export-label">Format</span>
                     <Segmented label="Format" value={codec} options={CODECS} onChange={setCodec} />
                     <p className="export-hint">{CODEC_HINTS[codec]}</p>
                  </div>

                  <div className="export-field export-sound">
                     <span className="export-label">Game sound</span>
                     {hasSound ? (
                        <Toggle label="Game sound" checked={sound} onChange={setSound} />
                     ) : (
                        <span className="export-value">This clip has no game sound.</span>
                     )}
                  </div>
               </>
            )}
         </div>

         <footer className="side-panel-footer">
            {busy && shown !== null ? (
               <button type="button" className="button export-action" onClick={() => void cancelClipExport(shown.id)}>
                  Cancel
               </button>
            ) : (
               <>
                  <p className="export-estimate">
                     About {clipSize(estimate)}, into Movies, PrismShade, Exports
                  </p>
                  <button
                     type="button"
                     className="button button-primary export-action"
                     disabled={starting}
                     onClick={() => {
                        if (shown !== null) {
                           setDismissed(shown.id);
                        }

                        start();
                     }}
                  >
                     {starting ? <CircleNotch className="spin" size={15} weight="bold" aria-hidden /> : <Export size={15} aria-hidden />}
                     {shown?.progress.phase === "done" ? "Export again" : "Export"}
                  </button>
               </>
            )}
            {problem !== null && (
               <p className="action-error" role="alert">
                  {problem}
               </p>
            )}
         </footer>
      </aside>
   );
}

interface ProgressViewProps {
   update: ExportUpdate;
   secondsLeft: number | null;
}

function ExportProgressView({ update, secondsLeft }: ProgressViewProps) {
   const writing = update.progress.phase === "writing" ? update.progress : null;
   const share = writing !== null && writing.frames > 0 ? writing.written / writing.frames : 0;
   const left = writing !== null && secondsLeft !== null ? timeLeft(secondsLeft) : null;

   return (
      <div className="export-progress">
         <p className="export-video" title={update.video}>
            {fileName(update.video)}
         </p>
         <div
            className="export-bar"
            role="progressbar"
            aria-label="Export progress"
            aria-valuemin={0}
            aria-valuemax={writing?.frames ?? 0}
            aria-valuenow={writing?.written ?? 0}
            aria-valuetext={writing !== null ? `Frame ${writing.written} of ${writing.frames}` : "Preparing"}
            style={{ "--export-share": share } as CSSProperties}
         >
            <span className={writing === null ? "export-bar-fill is-waiting" : "export-bar-fill"} />
         </div>
         <p className="export-status" aria-live="polite">
            {writing === null
               ? "Preparing the look's effects"
               : `Frame ${writing.written} of ${writing.frames}${left !== null ? `, ${left}` : ""}`}
         </p>
         <p className="export-hint">The export carries on if you leave the editor.</p>
      </div>
   );
}

interface DoneProps {
   update: ExportUpdate;
   seconds: number;
   notes: string[];
}

function ExportDone({ update, seconds, notes }: DoneProps) {
   const [problem, setProblem] = useState<string | null>(null);
   const show = (reveal: boolean) => showExport(update.video, reveal).catch((reason: unknown) => setProblem(String(reason)));

   return (
      <div className="export-done">
         <p className="export-outcome" role="status">
            <CheckCircle size={16} weight="fill" aria-hidden />
            Exported in {Math.max(1, Math.round(seconds))} s
         </p>
         <p className="export-video" title={update.video}>
            {fileName(update.video)}
         </p>
         {notes.map((note) => (
            <p key={note} className="export-hint">
               {note}
            </p>
         ))}
         <div className="export-done-actions">
            <button type="button" className="button" onClick={() => void show(false)}>
               <Play size={14} weight="fill" aria-hidden />
               Play
            </button>
            <button type="button" className="button" onClick={() => void show(true)}>
               <FolderOpen size={14} aria-hidden />
               Show in Finder
            </button>
         </div>
         {problem !== null && <p className="action-error">{problem}</p>}
      </div>
   );
}
