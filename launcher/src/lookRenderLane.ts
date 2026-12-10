import type { PreviewFrame } from "./api";

// The clip renderer keeps one look at a time, so putting a preset on the clip and asking for
// its frame is a pair that nothing else may split. Every picture the Presets page shows,
// the tiles and the large view alike, goes through one lane that does one request at a time.

/** What the lane needs of the clip preview; the launcher's commands, or a stand-in in tests. */
export interface LookRenderer {
   setLook(preset: string | null): Promise<void>;
   frame(index: number, height: number, look: boolean, before: boolean): Promise<PreviewFrame>;
}

export interface RenderRequest {
   // The preset to draw through, or null for the frame as recorded.
   preset: string | null;
   index: number;
   height: number;
   // Also return the frame as recorded, from the same decode.
   before: boolean;
}

export type RenderOutcome =
   | { kind: "done"; picture: string; before: string | null; note: string | null }
   | { kind: "failed"; reason: string; timedOut: boolean }
   | { kind: "stale" };

export interface RenderOptions {
   // Goes ahead of requests that are not urgent, behind urgent ones already waiting.
   urgent?: boolean;
   // Asked before the request starts and between the renderer's answers; a request whose
   // answer nobody wants any more ends as "stale" without more work.
   isStale: () => boolean;
   // Called when the lane begins on the request, after it has waited its turn.
   started?: () => void;
}

export interface LaneLimits {
   // How often a look that is still preparing is asked for again.
   pollMs: number;
   // How long one look may prepare. A look that has not finished by then is given up on,
   // so one effect that never builds cannot hold the lane and the GPU for the rest.
   giveUpMs: number;
}

export const LANE_LIMITS: LaneLimits = { pollMs: 150, giveUpMs: 45_000 };

interface Waiting {
   request: RenderRequest;
   options: RenderOptions;
   resolve: (outcome: RenderOutcome) => void;
}

const sleep = (milliseconds: number) => new Promise<void>((resolve) => setTimeout(resolve, milliseconds));

export class RenderLane {
   private waiting: Waiting[] = [];
   private running = false;

   constructor(
      private readonly renderer: LookRenderer,
      private readonly limits: LaneLimits = LANE_LIMITS,
      private readonly pause: (milliseconds: number) => Promise<void> = sleep,
      private readonly now: () => number = Date.now,
   ) {}

   render(request: RenderRequest, options: RenderOptions): Promise<RenderOutcome> {
      return new Promise((resolve) => {
         const entry: Waiting = { request, options, resolve };

         if (options.urgent === true) {
            const firstOrdinary = this.waiting.findIndex((other) => other.options.urgent !== true);
            this.waiting.splice(firstOrdinary < 0 ? this.waiting.length : firstOrdinary, 0, entry);
         } else {
            this.waiting.push(entry);
         }

         void this.next();
      });
   }

   private async next(): Promise<void> {
      if (this.running) {
         return;
      }

      this.running = true;

      try {
         for (let entry = this.waiting.shift(); entry !== undefined; entry = this.waiting.shift()) {
            entry.resolve(await this.run(entry.request, entry.options));

            // The one waiting on the outcome sees it before the next request starts, so what it
            // decides from it, such as stopping the rest, is in place when that request is asked.
            await Promise.resolve();
         }
      } finally {
         this.running = false;
      }
   }

   private async run(request: RenderRequest, options: RenderOptions): Promise<RenderOutcome> {
      if (options.isStale()) {
         return { kind: "stale" };
      }

      options.started?.();

      try {
         if (request.preset === null) {
            const frame = await this.renderer.frame(request.index, request.height, false, false);

            return { kind: "done", picture: frame.picture, before: null, note: null };
         }

         await this.renderer.setLook(request.preset);

         return await this.prepared(request, options);
      } catch (reason) {
         return { kind: "failed", reason: String(reason), timedOut: false };
      }
   }

   // Asks for the frame until the look has drawn on it.
   private async prepared(request: RenderRequest, options: RenderOptions): Promise<RenderOutcome> {
      const started = this.now();

      for (;;) {
         if (options.isStale()) {
            return { kind: "stale" };
         }

         const frame = await this.renderer.frame(request.index, request.height, true, request.before);
         const progress = frame.look;

         if (progress === null || progress.ready) {
            return { kind: "done", picture: frame.picture, before: frame.before, note: noteFor(progress) };
         }

         if (this.now() - started >= this.limits.giveUpMs) {
            const seconds = Math.round(this.limits.giveUpMs / 1000);

            return {
               kind: "failed",
               reason: `Its effects were still compiling after ${seconds === 1 ? "1 second" : `${seconds} seconds`}.`,
               timedOut: true,
            };
         }

         await this.pause(this.limits.pollMs);
      }
   }
}

// What to tell about a look that is ready but did not draw everything, or null.
export function noteFor(progress: PreviewFrame["look"]): string | null {
   if (progress === null) {
      return null;
   }

   if (progress.notice !== null && progress.notice !== "") {
      return progress.notice;
   }

   if (progress.failed.length === 0) {
      return null;
   }

   const count = progress.failed.length === 1 ? "1 effect" : `${progress.failed.length} effects`;

   return `${count} did not build: ${progress.failed.join(", ")}.`;
}
