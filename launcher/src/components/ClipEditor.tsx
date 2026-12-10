import {
   ArrowCounterClockwise,
   ArrowLeft,
   ArrowLineLeft,
   ArrowLineRight,
   CaretLeft,
   CaretRight,
   CircleNotch,
   Export,
   Pause,
   Play,
   SlidersHorizontal,
   Warning,
} from "@phosphor-icons/react";
import {
   useCallback,
   useEffect,
   useRef,
   useState,
   type CSSProperties,
   type KeyboardEvent,
} from "react";

import {
   applySavedClipLook,
   clipPreviewFrame,
   forgetClipLook,
   listPresets,
   saveClipLook,
   setClipLook,
   startEmptyClipLook,
   type Clip,
   type ClipTimeline as Timeline,
   type LookProgress,
   type Preset,
} from "../api";
import { clipDate, clipFormat, clipTimecode, clipTitle, frameAt } from "../clips";
import type { PendingSave } from "../pendingSave";
import ClipTimeline, { type ClipTrim } from "./ClipTimeline";
import ExportPanel from "./ExportPanel";
import LookPanel from "./LookPanel";
import Segmented from "./Segmented";
import SplitCompare from "./SplitCompare";

// Frames are asked for at the preview's height on screen, within these rows.
const MIN_ROWS = 360;
const MAX_ROWS = 720;

// While the look prepares, the frame is asked for again this often.
const PREPARING_RETRY_MS = 150;

// A changed look is kept in the clip once changes pause this long.
const KEEP_LOOK_MS = 500;

type View = "recording" | "look" | "split";

const VIEW_OPTIONS: { value: View; label: string }[] = [
   { value: "recording", label: "Recording" },
   { value: "look", label: "Look" },
   { value: "split", label: "Split" },
];

// The look frames go through: a preset, or the one the clip keeps from an earlier edit.
type LookChoice = { kind: "preset"; preset: Preset } | { kind: "saved" };

// The Look menu's value for the clip's own look; preset paths are absolute.
const SAVED_LOOK = "saved";
// The Look menu's value for a new empty look the clip keeps, to add effects to.
const NEW_LOOK = "new";

// What the column beside the picture holds.
type SidePanel = "adjust" | "export";

// What the preview shows: a frame, in a view, of a look, after a number of changes to it.
interface Wanted {
   index: number;
   view: View;
   look: number;
   edit: number;
}

const wantedKey = (wanted: Wanted) => `${wanted.index}:${wanted.view}:${wanted.look}:${wanted.edit}`;

interface ClipEditorProps {
   clip: Clip;
   // The clip as the preview opened it; the Clips page opens and closes it.
   timeline: Timeline;
   // The clip's look is saved through this once changes pause; the Clips page
   // saves a waiting look before it closes the preview.
   lookSave: PendingSave;
   onClose: () => void;
}

// Plays, pauses and scrubs one recording, as recorded or through a preset, side
// by side with a split, and keeps the part between two handles. The renderer
// sends one frame at a time, so playback shows the newest frame it can keep up
// with and never falls behind the clock.
export default function ClipEditor({ clip, timeline, lookSave, onClose }: ClipEditorProps) {
   const lastFrame = timeline.frames - 1;
   const [error, setError] = useState<string | null>(null);
   const [picture, setPicture] = useState<string | null>(null);
   const [before, setBefore] = useState<string | null>(null);
   const [position, setPosition] = useState(0);
   const [playing, setPlaying] = useState(false);
   const [view, setView] = useState<View>("recording");
   const [presets, setPresets] = useState<Preset[]>([]);
   const [look, setLook] = useState<LookChoice | null>(null);
   const [lookNumber, setLookNumber] = useState(0);
   const [hasSavedLook, setHasSavedLook] = useState(timeline.savedLook);
   const [side, setSide] = useState<SidePanel | null>(null);
   const [changingLook, setChangingLook] = useState(false);
   const [progress, setProgress] = useState<LookProgress | null>(null);
   const [trim, setTrim] = useState<ClipTrim>({ start: 0, end: lastFrame });
   const [split, setSplit] = useState(50);
   const stage = useRef<HTMLDivElement>(null);
   const wanted = useRef<Wanted>({ index: 0, view: "recording", look: 0, edit: 0 });
   const shown = useRef("");
   const asking = useRef(false);
   const mounted = useRef(true);
   const retry = useRef(0);
   const title = clipTitle(clip);
   const details = `${clipDate(clip.started)} · ${clipFormat(clip)}`;

   const rows = () => {
      const height = (stage.current?.clientHeight ?? MIN_ROWS) * window.devicePixelRatio;

      return Math.round(Math.min(MAX_ROWS, Math.max(MIN_ROWS, height)) / 2) * 2;
   };

   // Asks for the frame the transport points at, one request at a time, and
   // for the newest one again when it moved while a frame was on its way. A
   // frame whose look is still preparing is asked for again shortly.
   const ask = useCallback(() => {
      const asked = { ...wanted.current };
      const key = wantedKey(asked);

      if (asking.current || key === shown.current || !mounted.current) {
         return;
      }

      asking.current = true;
      clipPreviewFrame(asked.index, rows(), asked.view !== "recording", asked.view === "split")
         .then((frame) => {
            if (!mounted.current) {
               return;
            }

            shown.current = key;
            setPicture(frame.picture);
            setBefore(frame.before);
            setError(null);

            if (frame.look !== null) {
               setProgress(frame.look);
            }

            if (frame.look !== null && !frame.look.ready) {
               window.clearTimeout(retry.current);
               retry.current = window.setTimeout(() => {
                  if (shown.current === key) {
                     shown.current = "";
                     ask();
                  }
               }, PREPARING_RETRY_MS);
            }
         })
         .catch((reason: unknown) => {
            if (mounted.current) {
               shown.current = key;
               setError(String(reason));
               setPlaying(false);
            }
         })
         .finally(() => {
            asking.current = false;
            ask();
         });
   }, []);

   const moveTo = useCallback(
      (index: number) => {
         wanted.current = { ...wanted.current, index };
         setPosition(index);
         ask();
      },
      [ask],
   );

   const show = useCallback(
      (next: View, lookNumber = wanted.current.look) => {
         wanted.current = { ...wanted.current, view: next, look: lookNumber };
         setView(next);
         ask();
      },
      [ask],
   );

   useEffect(() => {
      mounted.current = true;
      shown.current = "";
      moveTo(wanted.current.index);

      return () => {
         mounted.current = false;
         window.clearTimeout(retry.current);
      };
   }, [moveTo]);

   const relistPresets = useCallback(() => {
      listPresets()
         .then((list) => {
            if (mounted.current) {
               setPresets(list.presets);
            }
         })
         .catch(() => {
            if (mounted.current) {
               setPresets([]);
            }
         });
   }, []);

   useEffect(relistPresets, [relistPresets]);

   const keepLookNow = useCallback(() => {
      return saveClipLook()
         .then(() => {
            if (mounted.current) {
               setHasSavedLook(true);
            }
         })
         .catch((reason: unknown) => {
            if (mounted.current) {
               setError(String(reason));
            }
         });
   }, []);

   // An export reads the look from the clip, so it is saved with every change first;
   // a failure stops the export.
   const keepLookForExport = () => {
      if (look === null) {
         return Promise.resolve();
      }

      return saveClipLook().then(() => {
         lookSave.cancel();

         if (mounted.current) {
            setHasSavedLook(true);
         }
      });
   };

   // The clip keeps its look, with every change, once changes pause.
   const keepLook = useCallback(() => lookSave.schedule(keepLookNow, KEEP_LOOK_MS), [lookSave, keepLookNow]);

   // A change to the look's effects shows on the frame at once.
   const lookChanged = useCallback(() => {
      wanted.current = { ...wanted.current, edit: wanted.current.edit + 1 };
      ask();
      keepLook();
   }, [ask, keepLook]);

   // While playing, the recorded clock picks the frame; the renderer shows the
   // newest it can. Playback stops at the end of the kept part.
   useEffect(() => {
      if (!playing) {
         return undefined;
      }

      const startedAt = performance.now();
      const startedFrom = timeline.times[wanted.current.index];
      const end = timeline.times[trim.end];
      let request = 0;

      const tick = (now: number) => {
         const elapsed = startedFrom + (now - startedAt);
         const index = Math.min(trim.end, frameAt(timeline.times, elapsed));

         if (index !== wanted.current.index) {
            moveTo(index);
         }

         if (elapsed >= end) {
            setPlaying(false);
            return;
         }

         request = window.requestAnimationFrame(tick);
      };

      request = window.requestAnimationFrame(tick);

      return () => window.cancelAnimationFrame(request);
   }, [playing, timeline, trim.end, moveTo]);

   const togglePlaying = () => {
      const index = wanted.current.index;
      const outside = index < trim.start || index >= trim.end;

      if (!playing && outside) {
         moveTo(trim.start);
      }

      setPlaying(!playing);
   };

   const step = (frames: number) => {
      setPlaying(false);
      moveTo(Math.min(lastFrame, Math.max(0, wanted.current.index + frames)));
   };

   const seek = (index: number) => {
      setPlaying(false);
      moveTo(index);
   };

   const startHere = () => {
      const index = wanted.current.index;
      setTrim((kept) => ({ start: index, end: index > kept.end ? lastFrame : kept.end }));
   };

   const endHere = () => {
      const index = wanted.current.index;
      setTrim((kept) => ({ start: index < kept.start ? 0 : kept.start, end: index }));
   };

   const keepAll = () => setTrim({ start: 0, end: lastFrame });

   const chooseLook = (value: string) => {
      const preset = presets.find((candidate) => candidate.path === value) ?? null;
      const starting = value === NEW_LOOK;
      const replacesSaved = starting && hasSavedLook;

      // The clip's own look, with every change made to it, would be gone.
      if (replacesSaved && !window.confirm("Start a new empty look? This clip's look and its changes are replaced.")) {
         return;
      }
      const choice: LookChoice | null =
         starting || value === SAVED_LOOK ? { kind: "saved" } : preset !== null ? { kind: "preset", preset } : null;
      const setting =
         choice === null
            ? setClipLook(null)
            : starting
              ? startEmptyClipLook()
              : choice.kind === "saved"
                ? applySavedClipLook()
                : setClipLook(choice.preset.path);

      setPlaying(false);
      setChangingLook(true);
      setting
         .then(() => {
            if (!mounted.current) {
               return;
            }

            const number = wanted.current.look + 1;
            const next = choice === null ? "recording" : wanted.current.view === "recording" ? "look" : wanted.current.view;

            setLook(choice);
            setLookNumber(number);
            setProgress(null);
            setError(null);
            show(next, number);

            // Choosing no look takes the clip's away; a preset becomes the clip's look.
            if (choice === null) {
               lookSave.cancel();
               setSide((current) => (current === "adjust" ? null : current));
               forgetClipLook()
                  .then(() => mounted.current && setHasSavedLook(false))
                  .catch((reason: unknown) => mounted.current && setError(String(reason)));
            } else if (choice.kind === "preset") {
               keepLook();
            } else if (starting) {
               // An empty look is the clip's own from the start; its effects are added
               // in the Adjust panel, so that opens.
               setHasSavedLook(true);
               setSide("adjust");
            }
         })
         .catch((reason: unknown) => {
            if (mounted.current) {
               setError(String(reason));
            }
         })
         .finally(() => {
            if (mounted.current) {
               setChangingLook(false);
            }
         });
   };

   // A clip with a look of its own opens through it.
   useEffect(() => {
      if (timeline.savedLook) {
         chooseLook(SAVED_LOOK);
      }
      // Once per opening; chooseLook reads the latest state when it answers.
   }, [timeline]);

   // Space plays and pauses, the arrows step a frame, I and O set where the
   // kept part starts and ends, and Shift with them goes there; anywhere in the
   // editor but on its own controls, which keep their keys.
   const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
      const target = event.target;
      const onControl =
         target instanceof HTMLButtonElement ||
         target instanceof HTMLInputElement ||
         target instanceof HTMLSelectElement ||
         (target instanceof HTMLElement && target.getAttribute("role") === "slider") ||
         (target instanceof Element && target.closest(".side-panel") !== null);

      if (onControl || event.metaKey || event.ctrlKey || event.altKey) {
         return;
      }

      const actions: Record<string, () => void> = {
         " ": togglePlaying,
         ArrowLeft: () => step(-1),
         ArrowRight: () => step(1),
         Home: () => seek(0),
         End: () => seek(lastFrame),
         i: startHere,
         o: endHere,
         I: () => seek(trim.start),
         O: () => seek(trim.end),
      };
      const action = actions[event.key];

      if (action) {
         event.preventDefault();
         action();
      }
   };

   // The Clips page keeps a change still waiting to be kept before the preview closes.
   const close = () => {
      setPlaying(false);
      onClose();
   };

   const now = clipTimecode(timeline.times[position] ?? 0);
   const length = clipTimecode(clip.durationMs);
   const trimmed = trim.start > 0 || trim.end < lastFrame;
   const keptMs = (timeline.times[trim.end] ?? 0) - (timeline.times[trim.start] ?? 0);
   const lookName = look === null ? "" : look.kind === "preset" ? look.preset.name : "the clip's look";
   const lookValue = look === null ? "" : look.kind === "saved" ? SAVED_LOOK : look.preset.path;
   const throughLook = look !== null && view !== "recording";
   const preparing = throughLook && (changingLook || progress === null || !progress.ready);
   const failed = throughLook && progress !== null ? progress.failed : [];
   const notice = throughLook && progress !== null ? progress.notice : null;
   const splitting = view === "split" && before !== null && picture !== null;
   const warned = failed.length > 0 || notice !== null;
   const hasMessage = warned || error !== null;
   const panel = side === "adjust" && look === null ? null : side;
   const toggleSide = (chosen: SidePanel) => setSide(panel === chosen ? null : chosen);

   return (
      <div className={hasMessage ? "clip-editor has-message" : "clip-editor"} onKeyDown={onKeyDown}>
         <header className="editor-header">
            <button type="button" className="button editor-back" onClick={close}>
               <ArrowLeft size={15} aria-hidden />
               <span className="editor-back-label">Clips</span>
            </button>
            <div className="editor-title">
               <h1 title={title}>{title}</h1>
               <p title={details}>{details}</p>
            </div>
            <div className="editor-look">
               <label className="editor-look-label" htmlFor="editor-look">
                  Look
               </label>
               <select
                  id="editor-look"
                  className="select"
                  value={lookValue}
                  disabled={changingLook}
                  onChange={(event) => chooseLook(event.target.value)}
               >
                  <option value="">None</option>
                  <option value={NEW_LOOK}>New look, effects added one by one</option>
                  {(hasSavedLook || look?.kind === "saved") && <option value={SAVED_LOOK}>This clip's look</option>}
                  {presets.map((preset) => (
                     <option key={preset.path} value={preset.path}>
                        {preset.active ? `${preset.name} (in game)` : preset.name}
                     </option>
                  ))}
               </select>
               {look !== null && (
                  <Segmented label="Show" value={view} options={VIEW_OPTIONS} onChange={(next) => show(next)} />
               )}
               <button
                  type="button"
                  className={panel === "adjust" ? "button is-pressed" : "button"}
                  aria-pressed={panel === "adjust"}
                  disabled={look === null}
                  title={look === null ? "Choose a look to adjust its effects" : "The look's effects and their settings"}
                  onClick={() => toggleSide("adjust")}
               >
                  <SlidersHorizontal size={15} aria-hidden />
                  <span className="editor-button-label">Adjust</span>
               </button>
               <button
                  type="button"
                  className={panel === "export" ? "button is-pressed" : "button"}
                  aria-pressed={panel === "export"}
                  title="Export the kept part as a video"
                  onClick={() => toggleSide("export")}
               >
                  <Export size={15} aria-hidden />
                  <span className="editor-button-label">Export</span>
               </button>
            </div>
         </header>

         <div className={panel !== null ? "editor-body has-panel" : "editor-body"}>
            <div className="editor-main">
               <div
                  ref={stage}
                  className="editor-stage"
                  tabIndex={0}
                  role="group"
                  aria-label={`${title} at ${now}. Space plays and pauses; the arrow keys step a frame; I and O set the start and end.`}
               >
                  <div
                     className="editor-frame"
                     style={{ "--clip-aspect": timeline.width / Math.max(1, timeline.height) } as CSSProperties}
                  >
                     {picture !== null && <img src={picture} alt="" />}
                     {splitting && <SplitCompare before={before} share={split} onShare={setSplit} />}
                  </div>

                  {picture === null && error === null && (
                     <span className="editor-waiting">
                        <CircleNotch className="spin" size={18} weight="bold" aria-hidden />
                        Loading the first frame
                     </span>
                  )}

                  {preparing && look !== null && (
                     <span className="editor-chip" role="status">
                        <CircleNotch className="spin" size={13} weight="bold" aria-hidden />
                        Preparing {lookName}
                     </span>
                  )}
               </div>

               <ClipTimeline times={timeline.times} position={position} trim={trim} onSeek={seek} onTrim={setTrim} />

               <div className="editor-transport">
                  <button
                     type="button"
                     className="button button-primary editor-play"
                     aria-label={playing ? "Pause" : "Play"}
                     title={playing ? "Pause (Space)" : "Play (Space)"}
                     onClick={togglePlaying}
                  >
                     {playing ? <Pause size={16} weight="fill" aria-hidden /> : <Play size={16} weight="fill" aria-hidden />}
                  </button>
                  <button
                     type="button"
                     className="button button-icon"
                     aria-label="Previous frame"
                     title="Previous frame (Left Arrow)"
                     disabled={position === 0}
                     onClick={() => step(-1)}
                  >
                     <CaretLeft size={16} weight="bold" aria-hidden />
                  </button>
                  <button
                     type="button"
                     className="button button-icon"
                     aria-label="Next frame"
                     title="Next frame (Right Arrow)"
                     disabled={position >= lastFrame}
                     onClick={() => step(1)}
                  >
                     <CaretRight size={16} weight="bold" aria-hidden />
                  </button>
                  <span className="editor-time">
                     {now} <span className="editor-length">/ {length}</span>
                  </span>

                  <div className="editor-trim">
                     <button
                        type="button"
                        className="button"
                        aria-label="Start here"
                        title="Start the kept part here (I)"
                        onClick={startHere}
                     >
                        <ArrowLineLeft size={15} aria-hidden />
                        <span className="editor-trim-label">Start here</span>
                     </button>
                     <button
                        type="button"
                        className="button"
                        aria-label="End here"
                        title="End the kept part here (O)"
                        onClick={endHere}
                     >
                        <ArrowLineRight size={15} aria-hidden />
                        <span className="editor-trim-label">End here</span>
                     </button>
                     <span className="editor-kept" aria-live="polite">
                        {trimmed ? `Keeping ${clipTimecode(keptMs)}` : "Keeping all"}
                     </span>
                     {trimmed && (
                        <button
                           type="button"
                           className="button button-icon"
                           aria-label="Keep the whole clip"
                           title="Keep the whole clip"
                           onClick={keepAll}
                        >
                           <ArrowCounterClockwise size={15} aria-hidden />
                        </button>
                     )}
                  </div>
               </div>

               {warned && (
                  <p className="editor-notice" role="status">
                     <Warning size={14} weight="fill" aria-hidden />
                     {failed.length > 0 && `Left out because they didn't build: ${failed.join(", ")}.`}
                     {failed.length > 0 && notice !== null && " "}
                     {notice !== null && `${notice[0].toUpperCase()}${notice.slice(1)}.`}
                  </p>
               )}
               {error !== null && <p className="action-error">{error}</p>}
            </div>

            {panel === "adjust" && (
               <LookPanel look={lookNumber} onChanged={lookChanged} onPresetSaved={relistPresets} />
            )}
            {panel === "export" && (
               <ExportPanel
                  clip={clip}
                  title={title}
                  times={timeline.times}
                  trim={trim}
                  lookName={look === null ? null : look.kind === "preset" ? look.preset.name : "This clip's look"}
                  beforeExport={keepLookForExport}
               />
            )}
         </div>
      </div>
   );
}
