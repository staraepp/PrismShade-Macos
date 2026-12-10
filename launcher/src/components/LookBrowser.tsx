import { ArrowClockwise, CircleNotch, FilmStrip, Warning, X } from "@phosphor-icons/react";
import { useEffect, useState, type CSSProperties, type KeyboardEvent } from "react";

import {
   clipPreviewFrame,
   closeClipPreview,
   listClips,
   openClipPreview,
   setClipLook,
   type Clip,
   type ClipLibrary,
   type ClipTimeline,
   type Preset,
} from "../api";
import { clipDate, clipTimecode, clipTitle } from "../clips";
import { PreviewCache, missingTargets, previewKey, runBatch, type TileState } from "../lookPreviews";
import { RenderLane } from "../lookRenderLane";
import { PreviewOwner } from "../previewOwner";
import RangeSlider from "./RangeSlider";
import SplitCompare from "./SplitCompare";

// Tiles are small pictures; the large view is drawn once for the one preset being looked at.
const TILE_ROWS = 270;
const VIEWER_ROWS = 720;

// Pictures stay for the rest of the session, so coming back to a frame draws nothing again.
const PICTURES_KEPT = 240;
const pictures = new PreviewCache(PICTURES_KEPT);

type Viewer =
   | { status: "loading" }
   | { status: "ready"; picture: string; before: string | null; note: string | null }
   | { status: "failed"; reason: string };

interface LookBrowserProps {
   presets: Preset[];
   // Roblox is open. Drawing previews would take the GPU from the game, so none are drawn.
   locked: boolean;
   // The preset being switched to, while the switch is under way.
   switching: string | null;
   onUse: (path: string) => void;
}

// Every preset drawn on one frame of one of the devs' recordings, to pick a look by eye. The
// tiles and the large view share one lane to the clip renderer, which keeps a single look.
export default function LookBrowser({ presets, locked, switching, onUse }: LookBrowserProps) {
   const [library, setLibrary] = useState<ClipLibrary | null>(null);
   const [loadError, setLoadError] = useState<string | null>(null);
   const [clipId, setClipId] = useState<string | null>(null);
   const [timeline, setTimeline] = useState<ClipTimeline | null>(null);
   const [openError, setOpenError] = useState<string | null>(null);
   const [frame, setFrame] = useState<number | null>(null);
   const [tiles, setTiles] = useState<Record<string, TileState>>({});
   const [halted, setHalted] = useState(false);
   const [unreadable, setUnreadable] = useState<string | null>(null);
   const [redraws, setRedraws] = useState(0);
   const [selected, setSelected] = useState<string | null>(null);
   const [viewer, setViewer] = useState<Viewer>({ status: "loading" });
   const [split, setSplit] = useState(50);
   const [preview] = useState(() => new PreviewOwner(closeClipPreview));
   const [lane] = useState(() => new RenderLane({ setLook: setClipLook, frame: clipPreviewFrame }));

   // The drawing effects below depend on this rather than on the list, which is read again each
   // time the window is focused: presets are drawn again when one is added, removed or edited.
   const signature = presets.map((preset) => `${preset.path}@${preset.modified}`).join("\n");
   const selectedPreset = presets.find((preset) => preset.path === selected) ?? null;
   const selectedModified = selectedPreset?.modified ?? null;
   const clip = library?.clips.find((candidate) => candidate.id === clipId) ?? null;
   const drawable = (library?.clips ?? []).filter(canDraw);

   useEffect(() => () => void preview.release(), [preview]);

   // The recordings, read when the devs come here and again when they come back to the window.
   useEffect(() => {
      if (locked) {
         return undefined;
      }

      let stale = false;
      const read = () =>
         listClips()
            .then((listed) => {
               if (!stale) {
                  setLibrary(listed);
                  setLoadError(null);
               }
            })
            .catch((reason: unknown) => {
               if (!stale) {
                  setLoadError(String(reason));
               }
            });

      void read();
      window.addEventListener("focus", read);

      return () => {
         stale = true;
         window.removeEventListener("focus", read);
      };
   }, [locked]);

   // The newest recording is drawn on until the devs pick another.
   useEffect(() => {
      const stillThere = library?.clips.some((candidate) => candidate.id === clipId && canDraw(candidate)) ?? false;

      if (!stillThere) {
         setClipId(library?.clips.find(canDraw)?.id ?? null);
      }
   }, [library, clipId]);

   // Roblox opening ends the previews and gives the renderer up.
   useEffect(() => {
      if (!locked) {
         return;
      }

      void preview.release();
      setTimeline(null);
      setFrame(null);
      setTiles({});
      setSelected(null);
   }, [locked, preview]);

   useEffect(() => {
      if (clipId === null || locked) {
         return undefined;
      }

      let stale = false;

      setTimeline(null);
      setFrame(null);
      setTiles({});
      setOpenError(null);
      preview
         .open(openClipPreview(clipId))
         .then((opened) => {
            if (!stale && opened !== null) {
               setTimeline(opened);
               setFrame(Math.floor(opened.frames / 2));
            }
         })
         .catch((reason: unknown) => {
            if (!stale) {
               setOpenError(String(reason));
            }
         });

      return () => {
         stale = true;
      };
   }, [clipId, locked, preview]);

   // Every preset on the frame, the recording first. Whatever is already drawn is shown at once.
   useEffect(() => {
      if (clipId === null || timeline === null || frame === null || locked) {
         return undefined;
      }

      let stale = false;
      const { targets, ready } = missingTargets(clipId, frame, TILE_ROWS, presets, pictures);

      setHalted(false);
      setUnreadable(null);
      setTiles({
         ...Object.fromEntries(ready),
         ...Object.fromEntries(targets.map((target) => [target.key, { status: "waiting" } as TileState])),
      });

      void runBatch({
         lane,
         cache: pictures,
         targets,
         frame,
         height: TILE_ROWS,
         isStale: () => stale,
         onTile: (key, state) => {
            if (!stale) {
               setTiles((tilesNow) => ({ ...tilesNow, [key]: state }));
            }
         },
      }).then((result) => {
         if (!stale) {
            setHalted(result.halted);
            setUnreadable(result.unreadable);
         }
      });

      return () => {
         stale = true;
      };
   }, [clipId, timeline, frame, signature, locked, lane, redraws]);

   // The large view, which goes ahead of the tiles still waiting.
   useEffect(() => {
      if (selected === null || timeline === null || frame === null || locked) {
         return undefined;
      }

      let stale = false;

      setViewer({ status: "loading" });
      void lane
         .render(
            { preset: selected, index: frame, height: VIEWER_ROWS, before: true },
            { urgent: true, isStale: () => stale },
         )
         .then((outcome) => {
            if (stale || outcome.kind === "stale") {
               return;
            }

            setViewer(
               outcome.kind === "done"
                  ? { status: "ready", picture: outcome.picture, before: outcome.before, note: outcome.note }
                  : { status: "failed", reason: outcome.reason },
            );
         });

      return () => {
         stale = true;
      };
   }, [selected, selectedModified, timeline, frame, locked, lane, redraws]);

   useEffect(() => {
      if (selected !== null && selectedPreset === null) {
         setSelected(null);
      }
   }, [selected, selectedPreset]);

   const redraw = () => {
      pictures.clear();
      setRedraws((count) => count + 1);
   };

   const closeOnEscape = (event: KeyboardEvent<HTMLElement>) => {
      if (event.key === "Escape" && selected !== null) {
         event.stopPropagation();
         setSelected(null);
      }
   };

   if (locked) {
      return (
         <div className="empty">
            <p className="empty-title">Previews are paused while Roblox is open</p>
            <p>
               Drawing every preset would take the GPU from the game. Close Roblox and they come back, or pick a
               preset from the list.
            </p>
         </div>
      );
   }

   if (loadError !== null) {
      return <p className="action-error">{loadError}</p>;
   }

   if (library === null) {
      return (
         <p className="look-status" role="status">
            <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
            Looking for your recordings
         </p>
      );
   }

   if (!library.rendererAvailable) {
      return (
         <div className="empty">
            <p className="empty-title">The clip renderer is missing from this build</p>
            <p>Previews are drawn by the same renderer the Clips page uses, so they are not available here.</p>
         </div>
      );
   }

   if (drawable.length === 0) {
      return (
         <div className="empty">
            <p className="empty-title">Previews are drawn on one of your recordings</p>
            <p>
               Record a clip in a game: press the overlay key, then Record at the end of the tabs. Come back, and every
               preset is drawn on a frame of it for you to compare.
            </p>
         </div>
      );
   }

   const aspect = timeline === null ? 16 / 9 : timeline.width / Math.max(1, timeline.height);
   const recording = clipId === null || frame === null ? undefined : tiles[previewKey(clipId, frame, TILE_ROWS, null)];
   const waitingFor = Object.values(tiles).filter((tile) => tile.status === "waiting" || tile.status === "rendering");
   const total = Object.keys(tiles).length;
   const done = total - waitingFor.length;
   const selectedTile =
      clipId === null || frame === null || selectedPreset === null
         ? undefined
         : tiles[previewKey(clipId, frame, TILE_ROWS, selectedPreset)];
   const placeholder = selectedTile?.status === "ready" ? selectedTile.picture : null;

   return (
      <section className="look-browser" aria-label="Preset previews" onKeyDown={closeOnEscape}>
         <div className="look-controls">
            <label className="look-field">
               <span className="editor-look-label">Drawn on</span>
               <select
                  className="select"
                  value={clipId ?? ""}
                  onChange={(event) => {
                     setSelected(null);
                     setClipId(event.target.value);
                  }}
               >
                  {drawable.map((candidate) => (
                     <option key={candidate.id} value={candidate.id}>
                        {clipChoice(candidate)}
                     </option>
                  ))}
               </select>
            </label>

            {timeline !== null && frame !== null && timeline.frames > 1 && (
               <div className="look-field look-frame">
                  <span className="editor-look-label">Moment</span>
                  <RangeSlider
                     label="Moment in the recording"
                     value={frame}
                     min={0}
                     max={timeline.frames - 1}
                     format={(value) => clipTimecode(timeline.times[value] ?? 0)}
                     onCommit={setFrame}
                  />
               </div>
            )}

            <button type="button" className="button" disabled={timeline === null} onClick={redraw}>
               <ArrowClockwise size={15} aria-hidden />
               Redraw
            </button>
         </div>

         {openError !== null && <p className="action-error">{openError}</p>}

         {unreadable !== null && (
            <p className="action-error" role="alert">
               This recording could not be drawn: {unreadable.replace(/[.\s]+$/, "")}. Choose another recording above.
            </p>
         )}

         {halted && (
            <p className="notice">
               Stopped: three looks in a row never finished compiling, so the rest were left undrawn. Their effects
               may be the cause. Redraw tries again.
            </p>
         )}

         {selectedPreset !== null && (
            <div className="look-viewer">
               <div className="editor-stage">
                  <div className="editor-frame" style={{ "--clip-aspect": aspect } as CSSProperties}>
                     {viewer.status === "ready" ? (
                        <>
                           <img src={viewer.picture} alt="" />
                           {viewer.before !== null && (
                              <SplitCompare
                                 before={viewer.before}
                                 share={split}
                                 onShare={setSplit}
                                 beforeLabel="Original"
                                 afterLabel={selectedPreset.name}
                              />
                           )}
                        </>
                     ) : (
                        placeholder !== null && <img src={placeholder} alt="" />
                     )}
                  </div>

                  {viewer.status === "loading" && (
                     <span className="editor-chip" role="status">
                        <CircleNotch className="spin" size={13} weight="bold" aria-hidden />
                        Drawing {selectedPreset.name}
                     </span>
                  )}
                  {viewer.status === "failed" && (
                     <span className="editor-waiting" role="alert">
                        <Warning size={16} aria-hidden />
                        {viewer.reason}
                     </span>
                  )}
               </div>

               <div className="look-viewer-bar">
                  <div className="look-viewer-name">
                     <strong>{selectedPreset.name}</strong>
                     {viewer.status === "ready" && viewer.note !== null && (
                        <span className="missing-effects">{viewer.note}</span>
                     )}
                  </div>
                  {selectedPreset.active ? (
                     <span className="tag tag-accent">In use</span>
                  ) : (
                     <button
                        type="button"
                        className="button button-primary"
                        disabled={switching !== null}
                        onClick={() => onUse(selectedPreset.path)}
                     >
                        {switching === selectedPreset.path ? "Switching" : "Use this preset"}
                     </button>
                  )}
                  <button
                     type="button"
                     className="button button-icon"
                     aria-label="Close the large view"
                     title="Close"
                     onClick={() => setSelected(null)}
                  >
                     <X size={15} aria-hidden />
                  </button>
               </div>
            </div>
         )}

         <p className="look-status" role="status">
            {timeline === null && openError === null && (
               <>
                  <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
                  Opening {clip === null ? "the recording" : clipTitle(clip)}
               </>
            )}
            {timeline !== null && waitingFor.length > 0 && !halted && (
               <>
                  <CircleNotch className="spin" size={15} weight="bold" aria-hidden />
                  Drawing {done + 1} of {total}
               </>
            )}
         </p>

         {timeline !== null && unreadable === null && (
            <ul className="look-grid">
               <li>
                  <TileFrame
                     name="Original"
                     detail="The recording as it was captured"
                     aspect={aspect}
                     state={recording}
                  />
               </li>
               {presets.map((preset) => {
                  const hasFrame = clipId !== null && frame !== null;
                  const state = hasFrame ? tiles[previewKey(clipId, frame, TILE_ROWS, preset)] : undefined;

                  return (
                     <li key={preset.path}>
                        <TileFrame
                           name={preset.name}
                           detail={tileDetail(preset, state)}
                           aspect={aspect}
                           state={state}
                           active={preset.active}
                           selected={preset.path === selected}
                           onSelect={() => setSelected(preset.path === selected ? null : preset.path)}
                        />
                     </li>
                  );
               })}
            </ul>
         )}
      </section>
   );
}

interface TileFrameProps {
   name: string;
   detail: string;
   aspect: number;
   state: TileState | undefined;
   active?: boolean;
   selected?: boolean;
   // Tiles without it are not interactive.
   onSelect?: () => void;
}

function TileFrame({ name, detail, aspect, state, active = false, selected = false, onSelect }: TileFrameProps) {
   const picture = (
      <span className="look-tile-picture" style={{ aspectRatio: aspect }}>
         {state?.status === "ready" && <img src={state.picture} alt="" />}
         {(state === undefined || state.status === "waiting") && <span className="look-tile-wait" aria-hidden />}
         {state?.status === "rendering" && <CircleNotch className="spin" size={20} weight="bold" aria-hidden />}
         {state?.status === "failed" && <Warning size={22} aria-hidden />}
         {state?.status === "skipped" && <FilmStrip size={22} aria-hidden />}
      </span>
   );
   const label = (
      <span className="look-tile-label">
         <span className="look-tile-name">{name}</span>
         {active && <span className="tag tag-accent">In use</span>}
         <span className="look-tile-detail">{detail}</span>
      </span>
   );

   if (onSelect === undefined) {
      return (
         <div className="look-tile is-original">
            {picture}
            {label}
         </div>
      );
   }

   return (
      <button
         type="button"
         className={selected ? "look-tile is-selected" : "look-tile"}
         aria-pressed={selected}
         onClick={onSelect}
      >
         {picture}
         {label}
         <span className="visually-hidden">{state === undefined ? "" : tileStatus(state)}</span>
      </button>
   );
}

function tileStatus(state: TileState): string {
   switch (state.status) {
      case "waiting":
      case "rendering":
         return "Drawing";
      case "ready":
         return "Ready";
      case "failed":
         return `Could not be drawn. ${state.reason}`;
      case "skipped":
         return "Not drawn";
   }
}

// The line under a tile's name: why it is not a picture, what did not draw in it, or what it uses.
function tileDetail(preset: Preset, state: TileState | undefined): string {
   if (state?.status === "failed") {
      return state.reason;
   }

   if (state?.status === "skipped") {
      return "Not drawn. Redraw tries again.";
   }

   if (state?.status === "ready" && state.note !== null) {
      return state.note;
   }

   const missing = preset.missingEffects.length;

   if (missing > 0) {
      return `${missing} of its effects ${missing === 1 ? "is" : "are"} not installed.`;
   }

   const count = preset.effects.length;

   if (count === 0) {
      return "No effects";
   }

   return count === 1 ? "1 effect" : `${count} effects`;
}

function canDraw(clip: Clip): boolean {
   return clip.state !== "recording" && clip.state !== "failed" && clip.frames > 0;
}

function clipChoice(clip: Clip): string {
   return `${clipTitle(clip)}, ${clipDate(clip.started)}`;
}
