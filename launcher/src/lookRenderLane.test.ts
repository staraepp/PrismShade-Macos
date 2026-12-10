import { describe, expect, it } from "vitest";

import type { PreviewFrame } from "./api";
import { RenderLane, noteFor, type LaneLimits, type LookRenderer, type RenderOutcome } from "./lookRenderLane";

const LIMITS: LaneLimits = { pollMs: 100, giveUpMs: 1_000 };

interface Script {
   // Frames a look answers "preparing" before it is ready.
   preparing?: number;
   failed?: string[];
   notice?: string | null;
   error?: string;
}

// A renderer that logs what it is asked and keeps one look, as the real one does. The picture
// it returns names the look that was set when the frame was asked for.
function fakeRenderer(scripts: Record<string, Script> = {}) {
   const log: string[] = [];
   let look: string | null = null;
   let asked = 0;
   let pauseBetween: (() => Promise<void>) | null = null;

   const renderer: LookRenderer = {
      async setLook(preset) {
         log.push(`look ${preset}`);
         look = preset;
         asked = 0;

         if (pauseBetween !== null) {
            await pauseBetween();
         }

         const script = preset === null ? undefined : scripts[preset];

         if (script?.error !== undefined) {
            throw script.error;
         }
      },
      async frame(index, height, through, before) {
         log.push(`frame ${index}@${height} ${through ? "look" : "plain"}${before ? "+before" : ""}`);

         if (pauseBetween !== null) {
            await pauseBetween();
         }

         asked += 1;

         const script = look === null ? undefined : (scripts[look] ?? {});
         const preparing = (script?.preparing ?? 0) >= asked;
         const frame: PreviewFrame = {
            picture: `picture of ${look ?? "the recording"}`,
            before: before ? "the recording" : null,
            look: through
               ? { ready: !preparing, failed: preparing ? [] : (script?.failed ?? []), notice: script?.notice ?? null }
               : null,
         };

         return frame;
      },
   };

   return {
      renderer,
      log,
      slowDown(pause: () => Promise<void>) {
         pauseBetween = pause;
      },
   };
}

const never = () => false;
const request = (preset: string | null, index = 10) => ({ preset, index, height: 270, before: false });

function laneFor(renderer: LookRenderer) {
   let clock = 0;
   const lane = new RenderLane(
      renderer,
      LIMITS,
      async (milliseconds) => {
         clock += milliseconds;
      },
      () => clock,
   );

   return lane;
}

describe("RenderLane", () => {
   it("draws a look on the frame and returns the first picture it is ready on", async () => {
      const { renderer, log } = fakeRenderer({ warm: { preparing: 3 } });
      const outcome = await laneFor(renderer).render(request("warm"), { isStale: never });

      expect(outcome).toEqual({ kind: "done", picture: "picture of warm", before: null, note: null });
      expect(log).toEqual([
         "look warm",
         "frame 10@270 look",
         "frame 10@270 look",
         "frame 10@270 look",
         "frame 10@270 look",
      ]);
   });

   it("draws the recording without setting a look", async () => {
      const { renderer, log } = fakeRenderer();
      const outcome = await laneFor(renderer).render(request(null), { isStale: never });

      expect(outcome).toEqual({ kind: "done", picture: "picture of the recording", before: null, note: null });
      expect(log).toEqual(["frame 10@270 plain"]);
   });

   it("asks for the recording beside the look when told to", async () => {
      const { renderer } = fakeRenderer();
      const outcome = await laneFor(renderer).render({ ...request("warm"), before: true }, { isStale: never });

      expect(outcome).toMatchObject({ kind: "done", before: "the recording" });
   });

   it("never lets one request's look be set between another's look and its frame", async () => {
      // Each renderer call yields, so requests that were not held in line would run together.
      const { renderer, log, slowDown } = fakeRenderer();
      slowDown(() => new Promise((resolve) => setTimeout(resolve, 0)));
      const lane = laneFor(renderer);

      const outcomes = await Promise.all([
         lane.render(request("a"), { isStale: never }),
         lane.render(request("b"), { isStale: never }),
         lane.render(request("c"), { isStale: never }),
      ]);

      expect(log).toEqual([
         "look a",
         "frame 10@270 look",
         "look b",
         "frame 10@270 look",
         "look c",
         "frame 10@270 look",
      ]);
      expect(outcomes.map((outcome) => (outcome.kind === "done" ? outcome.picture : outcome.kind))).toEqual([
         "picture of a",
         "picture of b",
         "picture of c",
      ]);
   });

   it("puts an urgent request ahead of the ordinary ones waiting, after the one running", async () => {
      const { renderer, log, slowDown } = fakeRenderer();
      slowDown(() => new Promise((resolve) => setTimeout(resolve, 0)));
      const lane = laneFor(renderer);

      const all = [
         lane.render(request("running"), { isStale: never }),
         lane.render(request("first tile"), { isStale: never }),
         lane.render(request("second tile"), { isStale: never }),
         lane.render(request("viewer"), { isStale: never, urgent: true }),
         lane.render(request("newer viewer"), { isStale: never, urgent: true }),
      ];

      await Promise.all(all);

      expect(log.filter((line) => line.startsWith("look"))).toEqual([
         "look running",
         "look viewer",
         "look newer viewer",
         "look first tile",
         "look second tile",
      ]);
   });

   it("skips a request nobody wants any more without asking the renderer", async () => {
      const { renderer, log } = fakeRenderer();
      const outcome = await laneFor(renderer).render(request("warm"), { isStale: () => true });

      expect(outcome).toEqual({ kind: "stale" });
      expect(log).toEqual([]);
   });

   it("says when a request begins, not when it is queued", async () => {
      const { renderer, log, slowDown } = fakeRenderer();
      slowDown(() => new Promise((resolve) => setTimeout(resolve, 0)));
      const lane = laneFor(renderer);
      const began: string[] = [];

      await Promise.all([
         lane.render(request("a"), { isStale: never, started: () => began.push(`a after ${log.length} calls`) }),
         lane.render(request("b"), { isStale: never, started: () => began.push(`b after ${log.length} calls`) }),
      ]);

      expect(began).toEqual(["a after 0 calls", "b after 2 calls"]);
   });

   it("stops asking for a look that is preparing once nobody wants it", async () => {
      const { renderer, log } = fakeRenderer({ slow: { preparing: 1_000 } });
      let wanted = true;
      const lane = new RenderLane(
         renderer,
         LIMITS,
         async () => {
            wanted = false;
         },
         () => 0,
      );

      const outcome = await lane.render(request("slow"), { isStale: () => !wanted });

      expect(outcome).toEqual({ kind: "stale" });
      expect(log.filter((line) => line.startsWith("frame"))).toHaveLength(1);
   });

   it("gives up on a look that never finishes preparing and goes on to the next", async () => {
      const { renderer, log } = fakeRenderer({ stuck: { preparing: 1_000_000 } });
      const lane = laneFor(renderer);

      const stuck = await lane.render(request("stuck"), { isStale: never });
      const next = await lane.render(request("fine"), { isStale: never });

      expect(stuck).toMatchObject({ kind: "failed", timedOut: true });
      expect(stuck.kind === "failed" && stuck.reason).toContain("still compiling after 1 second");
      expect(next).toMatchObject({ kind: "done", picture: "picture of fine" });
      expect(log.filter((line) => line.startsWith("frame")).length).toBeGreaterThan(5);
   });

   it("reports a look the renderer refuses and goes on to the next", async () => {
      const { renderer } = fakeRenderer({ broken: { error: "That preset could not be read." } });
      const lane = laneFor(renderer);

      const broken: RenderOutcome = await lane.render(request("broken"), { isStale: never });
      const next = await lane.render(request("fine"), { isStale: never });

      expect(broken).toEqual({ kind: "failed", reason: "That preset could not be read.", timedOut: false });
      expect(next.kind).toBe("done");
   });

   it("keeps what a ready look says about effects that did not build", async () => {
      const { renderer } = fakeRenderer({ rimmed: { failed: ["RimLight.fx"] } });
      const outcome = await laneFor(renderer).render(request("rimmed"), { isStale: never });

      expect(outcome).toMatchObject({ kind: "done", note: "1 effect did not build: RimLight.fx." });
   });
});

describe("noteFor", () => {
   it("says nothing when every effect drew", () => {
      expect(noteFor(null)).toBeNull();
      expect(noteFor({ ready: true, failed: [], notice: null })).toBeNull();
      expect(noteFor({ ready: true, failed: [], notice: "" })).toBeNull();
   });

   it("prefers the renderer's own notice", () => {
      expect(noteFor({ ready: true, failed: ["A.fx"], notice: "the GPU stopped the effects" })).toBe(
         "the GPU stopped the effects",
      );
   });

   it("names the effects that did not build", () => {
      const note = noteFor({ ready: true, failed: ["A.fx", "B.fx"], notice: null });

      expect(note).toBe("2 effects did not build: A.fx, B.fx.");
   });
});
