import { describe, expect, it } from "vitest";

import type { Preset } from "./api";
import {
   PreviewCache,
   RECORDING_KEY,
   missingTargets,
   previewKey,
   runBatch,
   type TileState,
} from "./lookPreviews";
import { RenderLane, type LookRenderer } from "./lookRenderLane";

const preset = (name: string, modified = 1): Preset => ({
   name,
   path: `/presets/${name}.ini`,
   effects: [],
   missingEffects: [],
   active: false,
   modified,
});

const ready = (picture: string): Extract<TileState, { status: "ready" }> => ({ status: "ready", picture, note: null });

describe("previewKey", () => {
   it("tells apart clips, frames, sizes and presets, and an edited preset from the same one before", () => {
      const keys = [
         previewKey("clip-a", 10, 270, preset("warm")),
         previewKey("clip-b", 10, 270, preset("warm")),
         previewKey("clip-a", 11, 270, preset("warm")),
         previewKey("clip-a", 10, 540, preset("warm")),
         previewKey("clip-a", 10, 270, preset("cool")),
         previewKey("clip-a", 10, 270, preset("warm", 2)),
         previewKey("clip-a", 10, 270, null),
      ];

      expect(new Set(keys).size).toBe(keys.length);
      expect(keys[6]).toContain(RECORDING_KEY);
   });
});

describe("PreviewCache", () => {
   it("keeps the pictures asked for most recently when it is over capacity", () => {
      const cache = new PreviewCache(2);

      cache.set("a", ready("a"));
      cache.set("b", ready("b"));
      cache.get("a");
      cache.set("c", ready("c"));

      expect(cache.get("a")).toEqual(ready("a"));
      expect(cache.get("b")).toBeUndefined();
      expect(cache.get("c")).toEqual(ready("c"));
      expect(cache.size).toBe(2);
   });

   it("forgets everything when cleared", () => {
      const cache = new PreviewCache(5);

      cache.set("a", ready("a"));
      cache.clear();

      expect(cache.get("a")).toBeUndefined();
   });
});

describe("missingTargets", () => {
   it("lists the recording first, then only the presets with no finished picture", () => {
      const cache = new PreviewCache(10);
      const warm = preset("warm");
      const cool = preset("cool");

      cache.set(previewKey("clip", 5, 270, warm), ready("warm"));

      const { targets, ready: done } = missingTargets("clip", 5, 270, [warm, cool], cache);

      expect(targets.map((target) => target.preset)).toEqual([null, cool.path]);
      expect([...done.keys()]).toEqual([previewKey("clip", 5, 270, warm)]);
   });

   it("draws a preset again once its file has changed", () => {
      const cache = new PreviewCache(10);

      cache.set(previewKey("clip", 5, 270, preset("warm", 1)), ready("old"));

      const { targets } = missingTargets("clip", 5, 270, [preset("warm", 2)], cache);

      expect(targets.map((target) => target.preset)).toContain("/presets/warm.ini");
   });
});

// A renderer that answers each preset from a script: ready at once, or never ready.
function scriptedLane(neverReady: string[] = []) {
   let look: string | null = null;
   let clock = 0;
   const renderer: LookRenderer = {
      async setLook(next) {
         look = next;
      },
      async frame(_index, _height, through) {
         const stuck = look !== null && neverReady.includes(look);

         return {
            picture: `picture of ${look ?? "the recording"}`,
            before: null,
            look: through ? { ready: !stuck, failed: [], notice: null } : null,
         };
      },
   };
   const lane = new RenderLane(
      renderer,
      { pollMs: 100, giveUpMs: 300 },
      async (milliseconds) => {
         clock += milliseconds;
      },
      () => clock,
   );

   return lane;
}

describe("runBatch", () => {
   it("draws every target, tells when each starts and ends, and keeps the pictures", async () => {
      const cache = new PreviewCache(10);
      const events: string[] = [];
      const targets = [
         { key: "r", preset: null },
         { key: "a", preset: "a" },
         { key: "b", preset: "b" },
      ];

      const result = await runBatch({
         lane: scriptedLane(),
         cache,
         targets,
         frame: 3,
         height: 270,
         isStale: () => false,
         onTile: (key, state) => events.push(`${key}:${state.status}`),
      });

      expect(result).toEqual({ halted: false, unreadable: null });
      expect(events).toEqual(["r:rendering", "r:ready", "a:rendering", "a:ready", "b:rendering", "b:ready"]);
      expect(cache.get("b")).toMatchObject({ picture: "picture of b" });
   });

   it("leaves the rest undrawn after three looks in a row never finish, and says it stopped", async () => {
      const cache = new PreviewCache(10);
      const states = new Map<string, string>();
      const started: string[] = [];
      const names = ["s1", "s2", "s3", "later1", "later2"];

      const result = await runBatch({
         lane: scriptedLane(["s1", "s2", "s3"]),
         cache,
         targets: names.map((name) => ({ key: name, preset: name })),
         frame: 3,
         height: 270,
         isStale: () => false,
         onTile: (key, state) => {
            states.set(key, state.status);

            if (state.status === "rendering") {
               started.push(key);
            }
         },
      });

      expect(result).toEqual({ halted: true, unreadable: null });
      expect(started).toEqual(["s1", "s2", "s3"]);
      expect([...states.entries()]).toEqual([
         ["s1", "failed"],
         ["s2", "failed"],
         ["s3", "failed"],
         ["later1", "skipped"],
         ["later2", "skipped"],
      ]);
      expect(cache.size).toBe(0);
   });

   it("does not stop for looks that finish between the ones that do not", async () => {
      const states = new Map<string, string>();
      const names = ["s1", "ok1", "s2", "ok2", "s3", "ok3"];

      const result = await runBatch({
         lane: scriptedLane(["s1", "s2", "s3"]),
         cache: new PreviewCache(10),
         targets: names.map((name) => ({ key: name, preset: name })),
         frame: 3,
         height: 270,
         isStale: () => false,
         onTile: (key, state) => states.set(key, state.status),
      });

      expect(result).toEqual({ halted: false, unreadable: null });
      expect(states.get("ok3")).toBe("ready");
   });

   it("stops at once when the recording itself cannot be drawn, and says why", async () => {
      const states = new Map<string, string>();
      const asked: string[] = [];
      const lane = new RenderLane(
         {
            async setLook(preset) {
               asked.push(`look ${preset}`);
            },
            async frame() {
               asked.push("frame");
               throw "frame 300 can't be shown: The operation could not be completed";
            },
         },
         { pollMs: 100, giveUpMs: 300 },
         async () => {},
         () => 0,
      );

      const result = await runBatch({
         lane,
         cache: new PreviewCache(10),
         targets: [
            { key: "r", preset: null },
            { key: "a", preset: "a" },
            { key: "b", preset: "b" },
         ],
         frame: 300,
         height: 270,
         isStale: () => false,
         onTile: (key, state) => states.set(key, state.status),
      });

      expect(result.unreadable).toContain("frame 300 can't be shown");
      expect(result.halted).toBe(false);
      expect(asked).toEqual(["frame"]);
      expect([...states.entries()]).toEqual([
         ["r", "failed"],
         ["a", "skipped"],
         ["b", "skipped"],
      ]);
   });

   it("keeps going when one preset fails but the recording draws", async () => {
      const states = new Map<string, string>();
      const lane = new RenderLane(
         {
            async setLook(preset) {
               if (preset === "bad") {
                  throw "That preset could not be read.";
               }
            },
            async frame() {
               return { picture: "p", before: null, look: { ready: true, failed: [], notice: null } };
            },
         },
         { pollMs: 100, giveUpMs: 300 },
         async () => {},
         () => 0,
      );

      const result = await runBatch({
         lane,
         cache: new PreviewCache(10),
         targets: [
            { key: "r", preset: null },
            { key: "bad", preset: "bad" },
            { key: "ok", preset: "ok" },
         ],
         frame: 300,
         height: 270,
         isStale: () => false,
         onTile: (key, state) => states.set(key, state.status),
      });

      expect(result).toEqual({ halted: false, unreadable: null });
      expect([...states.entries()]).toEqual([
         ["r", "ready"],
         ["bad", "failed"],
         ["ok", "ready"],
      ]);
   });

   it("reports nothing for tiles whose frame was left before they were drawn", async () => {
      const events: string[] = [];
      let moved = false;

      await runBatch({
         lane: scriptedLane(),
         cache: new PreviewCache(10),
         targets: [
            { key: "a", preset: "a" },
            { key: "b", preset: "b" },
         ],
         frame: 3,
         height: 270,
         isStale: () => moved,
         onTile: (key, state) => {
            events.push(`${key}:${state.status}`);
            moved = state.status === "ready";
         },
      });

      expect(events).toEqual(["a:rendering", "a:ready"]);
   });
});
