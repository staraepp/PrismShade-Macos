import { CircleNotch, FilmStrip, FolderOpen, Trash } from "@phosphor-icons/react";
import { useCallback, useEffect, useRef, useState } from "react";

import {
   clipPoster,
   closeClipPreview,
   listClips,
   nameClipGames,
   onClipsChanged,
   openClipPreview,
   openLink,
   revealClip,
   trashClip,
   type Clip,
   type ClipLibrary,
   type ClipTimeline,
} from "../api";
import ClipEditor from "../components/ClipEditor";
import PageHeader from "../components/PageHeader";
import { clipDate, clipDuration, clipFormat, clipNotes, clipSize, clipTitle } from "../clips";
import { PAGE_ICONS } from "../pageIcons";
import { PreviewOwner } from "../previewOwner";
import { OVERLAY_KEY } from "../status";
import { useAction } from "../useAction";

const CONFIRM_WINDOW_MS = 4000;
const STATUS_WINDOW_MS = 8000;

// A poster that could not be made shows the placeholder.
type Posters = Record<string, string | null>;

// Posters are asked for one clip at a time, newest first, and only once each.
function usePosters(clips: Clip[]): Posters {
   const [posters, setPosters] = useState<Posters>({});
   const asked = useRef(new Set<string>());

   useEffect(() => {
      let cancelled = false;
      const wanted = clips.filter((clip) => clip.state !== "recording" && !asked.current.has(clip.id));

      void (async () => {
         for (const clip of wanted) {
            if (cancelled) {
               return;
            }

            asked.current.add(clip.id);

            let poster: string | null = null;

            try {
               poster = await clipPoster(clip.id);
            } catch {
               poster = null;
            }

            setPosters((current) => ({ ...current, [clip.id]: poster }));
         }
      })();

      return () => {
         cancelled = true;
      };
   }, [clips]);

   return posters;
}

// The time now, moving each second while `ticking`.
function useNow(ticking: boolean): number {
   const [now, setNow] = useState(() => Date.now());

   useEffect(() => {
      if (!ticking) {
         return undefined;
      }

      const timer = window.setInterval(() => setNow(Date.now()), 1000);

      return () => window.clearInterval(timer);
   }, [ticking]);

   return now;
}

interface ClipCardProps {
   clip: Clip;
   poster: string | null | undefined;
   now: number;
   confirming: boolean;
   busy: boolean;
   opening: boolean;
   canOpen: boolean;
   onOpen: () => void;
   onReveal: () => void;
   onTrash: () => void;
}

function ClipCard({ clip, poster, now, confirming, busy, opening, canOpen, onOpen, onReveal, onTrash }: ClipCardProps) {
   const isRecording = clip.state === "recording";
   const title = clipTitle(clip);
   const when = clipDate(clip.started);
   const duration = isRecording ? now - clip.started * 1000 : clip.durationMs;
   const notes = clipNotes(clip);

   return (
      <article className="clip-card" aria-label={`${title}, ${when}, ${clipFormat(clip)}`}>
         <button
            type="button"
            className="clip-poster"
            aria-label={`Open ${title}, ${when}`}
            title={isRecording ? "Stop the recording in the game to open it" : "Open"}
            disabled={isRecording || !canOpen || busy}
            onClick={onOpen}
         >
            {poster ? (
               <img src={poster} alt="" />
            ) : (
               <FilmStrip className="clip-poster-empty" size={30} aria-hidden />
            )}
            {opening && (
               <span className="clip-opening">
                  <CircleNotch className="spin" size={22} weight="bold" aria-hidden />
               </span>
            )}
            {isRecording && (
               <span className="clip-live">
                  <span className="clip-live-dot" aria-hidden />
                  Recording
               </span>
            )}
            <span className="clip-duration">
               <span className="visually-hidden">Length </span>
               {clipDuration(duration)}
            </span>
         </button>

         <div className="clip-body">
            <h2 className="clip-title" title={title}>
               {title}
            </h2>

            <p className="clip-meta">
               <span className="clip-when">{when}</span>
               <span className="clip-size">
                  {clip.height}p · {clipSize(clip.sizeBytes)}
               </span>
            </p>

            {notes.length > 0 && (
               <ul className="clip-notes">
                  {notes.map((note) => (
                     <li key={note.label} className={note.warning ? "tag tag-warning" : "tag"} title={note.detail}>
                        {note.label}
                        <span className="visually-hidden">: {note.detail}</span>
                     </li>
                  ))}
               </ul>
            )}
         </div>

         {/* Read after the clip's details, though drawn over the poster's corner. */}
         <div className="clip-actions">
            <button
               type="button"
               className="clip-action"
               aria-label={`Show ${title}, ${when}, in Finder`}
               title="Show in Finder"
               onClick={onReveal}
            >
               <FolderOpen size={15} aria-hidden />
            </button>
            <button
               type="button"
               className={confirming ? "clip-action clip-action-danger" : "clip-action"}
               aria-label={
                  confirming ? `Confirm moving ${title}, ${when}, to the Trash` : `Move ${title}, ${when}, to the Trash`
               }
               title={isRecording ? "Stop the recording in the game first" : "Move to the Trash"}
               disabled={busy || isRecording}
               onClick={onTrash}
            >
               <Trash size={15} aria-hidden />
               {confirming && "Move to Trash"}
            </button>
         </div>
      </article>
   );
}

export default function ClipsPage() {
   const [library, setLibrary] = useState<ClipLibrary | null>(null);
   const [loadError, setLoadError] = useState<string | null>(null);
   const [confirming, setConfirming] = useState<string | null>(null);
   const [trashed, setTrashed] = useState(false);
   const [editing, setEditing] = useState<{ clip: Clip; timeline: ClipTimeline } | null>(null);
   const [preview] = useState(() => new PreviewOwner(closeClipPreview));
   const { run, pending, error } = useAction();
   const latestRequest = useRef(0);
   const namesAsked = useRef(new Set<string>());
   const clips = library?.clips ?? [];
   const posters = usePosters(clips);
   const now = useNow(clips.some((clip) => clip.state === "recording"));

   // Only the newest list is shown.
   const refresh = useCallback(async () => {
      const request = ++latestRequest.current;

      try {
         const listed = await listClips();

         if (request === latestRequest.current) {
            setLibrary(listed);
            setLoadError(null);
         }
      } catch (reason) {
         if (request === latestRequest.current) {
            setLoadError(String(reason));
         }
      }
   }, []);

   // Asks Roblox for the names of the games clips were recorded in, once for each
   // clip while the page is open, and lists the clips again with them.
   useEffect(() => {
      const unnamed = clips.filter(
         (clip) => clip.game !== null && clip.game.name === null && !namesAsked.current.has(clip.id),
      );

      if (unnamed.length === 0) {
         return;
      }

      unnamed.forEach((clip) => namesAsked.current.add(clip.id));
      void nameClipGames()
         .then(refresh)
         .catch((reason: unknown) => setLoadError(String(reason)));
   }, [clips, refresh]);

   useEffect(() => {
      const stopListening = onClipsChanged(() => void refresh());
      const refreshOnFocus = () => void refresh();

      void refresh();
      window.addEventListener("focus", refreshOnFocus);

      return () => {
         window.removeEventListener("focus", refreshOnFocus);
         void stopListening.then((stop) => stop());
      };
   }, [refresh]);

   useEffect(() => {
      if (confirming === null) {
         return undefined;
      }

      const timer = window.setTimeout(() => setConfirming(null), CONFIRM_WINDOW_MS);

      return () => window.clearTimeout(timer);
   }, [confirming]);

   useEffect(() => {
      if (!trashed) {
         return undefined;
      }

      const timer = window.setTimeout(() => setTrashed(false), STATUS_WINDOW_MS);

      return () => window.clearTimeout(timer);
   }, [trashed]);

   // The preview opens and closes here, on the devs' clicks, rather than as the
   // editor mounts, so a mount run twice never closes the clip it opened.
   useEffect(() => () => void preview.release(), [preview]);

   const openEditor = (clip: Clip) => {
      setConfirming(null);
      void run(`open:${clip.id}`, async () => {
         const timeline = await preview.open(openClipPreview(clip.id));

         if (timeline !== null) {
            setEditing({ clip, timeline });
         }
      });
   };

   const closeEditor = () => {
      setEditing(null);
      void preview.release();
   };

   const moveToTrash = (clip: Clip) => {
      if (confirming !== clip.id) {
         setConfirming(clip.id);
         return;
      }

      setConfirming(null);
      setTrashed(false);
      void run(clip.id, async () => {
         await trashClip(clip.id);
         setTrashed(true);
         await refresh();
      });
   };

   const headerActions = (
      <button type="button" className="button" onClick={() => void run("folder", () => openLink("recordingsFolder"))}>
         <FolderOpen size={15} aria-hidden />
         Open folder
      </button>
   );

   if (editing !== null) {
      return (
         <div className="page page-wide">
            <ClipEditor
               clip={editing.clip}
               timeline={editing.timeline}
               lookSave={preview.lookSave}
               onClose={closeEditor}
            />
         </div>
      );
   }

   return (
      <div className="page">
         <PageHeader
            icon={PAGE_ICONS.clips}
            title="Clips"
            description={
               `Your recordings from Roblox. To make one, press ${OVERLAY_KEY} in game and press Record at the ` +
               "end of the tabs."
            }
            actions={headerActions}
         />

         {library !== null && !library.rendererAvailable && (
            <p className="notice">
               This build of PrismShade doesn't include its clip renderer, so clips show no pictures and can't be opened or
               exported.
            </p>
         )}

         {(error ?? loadError) && <p className="action-error">{error ?? loadError}</p>}
         {/* Always present, so screen readers hear what goes into it. */}
         <p className="action-note clip-status" role="status">
            {trashed && !error && "Moved the clip to the Trash. Put it back from the Trash to see it here again."}
         </p>

         {library !== null && clips.length === 0 && (
            <div className="empty">
               <p className="empty-title">No recordings yet</p>
               <p>
                  A clip shows up here as soon as its recording stops. A Record key in the overlay's Settings starts and
                  stops one without opening the overlay. Effects pause while you record, so any look can go on
                  afterwards.
               </p>
            </div>
         )}

         {clips.length > 0 && (
            <div className="clip-grid">
               {clips.map((clip) => (
                  <ClipCard
                     key={clip.id}
                     clip={clip}
                     poster={posters[clip.id]}
                     now={now}
                     confirming={confirming === clip.id}
                     busy={pending !== null}
                     opening={pending === `open:${clip.id}`}
                     canOpen={library?.rendererAvailable ?? false}
                     onOpen={() => openEditor(clip)}
                     onReveal={() => void run(`reveal:${clip.id}`, () => revealClip(clip.id))}
                     onTrash={() => moveToTrash(clip)}
                  />
               ))}
            </div>
         )}
      </div>
   );
}
