import type { Preset } from "./api";
import type { RenderLane } from "./lookRenderLane";

// What the Presets page keeps about the pictures it makes of presets on a frame of a clip.

export type TileState =
   | { status: "waiting" }
   | { status: "rendering" }
   | { status: "ready"; picture: string; note: string | null }
   | { status: "failed"; reason: string }
   // Not drawn because the batch stopped before it.
   | { status: "skipped" };

/** The key of the tile that shows the frame as recorded. */
export const RECORDING_KEY = "recording";

/**
 * One picture of one preset on one frame of one clip. The preset's modified time is part of
 * it, so a preset that was edited is drawn again; the effect files it names are not.
 */
export function previewKey(
   clipId: string,
   frame: number,
   height: number,
   preset: Pick<Preset, "path" | "modified"> | null,
): string {
   const look = preset === null ? RECORDING_KEY : `${preset.path}@${preset.modified}`;

   return `${clipId}|${frame}|${height}|${look}`;
}

/** Finished pictures, newest kept when there are more than `capacity`. */
export class PreviewCache {
   private readonly pictures = new Map<string, Extract<TileState, { status: "ready" }>>();

   constructor(private readonly capacity: number) {}

   get(key: string): Extract<TileState, { status: "ready" }> | undefined {
      const found = this.pictures.get(key);

      if (found !== undefined) {
         this.pictures.delete(key);
         this.pictures.set(key, found);
      }

      return found;
   }

   set(key: string, picture: Extract<TileState, { status: "ready" }>): void {
      this.pictures.delete(key);
      this.pictures.set(key, picture);

      for (const oldest of this.pictures.keys()) {
         if (this.pictures.size <= this.capacity) {
            break;
         }

         this.pictures.delete(oldest);
      }
   }

   clear(): void {
      this.pictures.clear();
   }

   get size(): number {
      return this.pictures.size;
   }
}

export interface BatchTarget {
   key: string;
   // The preset's path, or null for the recording.
   preset: string | null;
}

export interface BatchOptions {
   lane: RenderLane;
   // Finished pictures are kept here under their keys.
   cache: PreviewCache;
   targets: BatchTarget[];
   frame: number;
   height: number;
   // True once the picture of the frame these are drawn for is not wanted any more.
   isStale: () => boolean;
   onTile: (key: string, state: TileState) => void;
   // Looks in a row that may fail to finish compiling before the rest are left undrawn.
   // Each one that does keeps the GPU busy for as long as the lane waits on it.
   maxTimeouts?: number;
}

export const MAX_TIMEOUTS_IN_A_ROW = 3;

export interface BatchResult {
   // Stopped before the end because several looks in a row never finished compiling.
   halted: boolean;
   // Why the recording itself could not be drawn, when it could not; nothing was drawn on it.
   unreadable: string | null;
}

/**
 * Draws every target on the frame, one after another through the lane, and reports each
 * tile as it starts and finishes. It stops early in two cases. Several looks in a row that
 * never finish compiling point at the effects rather than at one preset, and drawing the
 * rest would only keep the GPU busy. A recording that cannot be drawn as recorded cannot be
 * drawn through any look either, so the rest would only fail the same way.
 */
export async function runBatch(options: BatchOptions): Promise<BatchResult> {
   const limit = options.maxTimeouts ?? MAX_TIMEOUTS_IN_A_ROW;
   let halted = false;
   let unreadable: string | null = null;
   let timeoutsInARow = 0;

   await Promise.all(
      options.targets.map(async (target) => {
         const outcome = await options.lane.render(
            { preset: target.preset, index: options.frame, height: options.height, before: false },
            {
               isStale: () => options.isStale() || halted || unreadable !== null,
               started: () => options.onTile(target.key, { status: "rendering" }),
            },
         );

         switch (outcome.kind) {
            case "done": {
               const finished = { status: "ready", picture: outcome.picture, note: outcome.note } as const;

               timeoutsInARow = 0;
               options.cache.set(target.key, finished);
               options.onTile(target.key, finished);
               break;
            }
            case "failed":
               timeoutsInARow = outcome.timedOut ? timeoutsInARow + 1 : 0;
               halted = halted || timeoutsInARow >= limit;
               unreadable = unreadable ?? (target.preset === null ? outcome.reason : null);
               options.onTile(target.key, { status: "failed", reason: outcome.reason });
               break;
            case "stale":
               if ((halted || unreadable !== null) && !options.isStale()) {
                  options.onTile(target.key, { status: "skipped" });
               }

               break;
         }
      }),
   );

   return { halted, unreadable };
}

/** The targets of `presets` on the frame that have no finished picture yet, recording first. */
export function missingTargets(
   clipId: string,
   frame: number,
   height: number,
   presets: Preset[],
   cache: PreviewCache,
): { targets: BatchTarget[]; ready: Map<string, TileState> } {
   const ready = new Map<string, TileState>();
   const targets: BatchTarget[] = [];
   const candidates: { key: string; preset: Preset | null }[] = [
      { key: previewKey(clipId, frame, height, null), preset: null },
      ...presets.map((preset) => ({ key: previewKey(clipId, frame, height, preset), preset })),
   ];

   for (const { key, preset } of candidates) {
      const found = cache.get(key);

      if (found === undefined) {
         targets.push({ key, preset: preset === null ? null : preset.path });
      } else {
         ready.set(key, found);
      }
   }

   return { targets, ready };
}
