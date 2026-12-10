import { describe, expect, it } from "vitest";

import { LatestChanges } from "./latestChanges";

interface Flags {
   textures: number | null;
   antiAliasing: number | null;
   freezeLighting: boolean;
}

const ROBLOX: Flags = { textures: null, antiAliasing: null, freezeLighting: false };

describe("LatestChanges", () => {
   it("builds each change on the last one asked for", () => {
      const changes = new LatestChanges(ROBLOX);

      expect(changes.ask({ textures: 1 })).toEqual({ ...ROBLOX, textures: 1 });
      expect(changes.ask({ antiAliasing: 4 })).toEqual({ ...ROBLOX, textures: 1, antiAliasing: 4 });
   });

   it("keeps a later change when an earlier save's read-back arrives", () => {
      const changes = new LatestChanges(ROBLOX);

      changes.ask({ textures: 1 });
      changes.ask({ antiAliasing: 4 });
      changes.finished();

      // What the first save left on disk, read back while the second still waits.
      expect(changes.read({ ...ROBLOX, textures: 1 })).toBe(false);
      expect(changes.ask({ freezeLighting: true })).toEqual({ textures: 1, antiAliasing: 4, freezeLighting: true });
   });

   it("takes what is on disk once no save waits", () => {
      const changes = new LatestChanges(ROBLOX);

      changes.ask({ textures: 1 });
      expect(changes.finished()).toBe(true);

      // The save failed, so the disk still holds Roblox's own settings.
      expect(changes.read(ROBLOX)).toBe(true);
      expect(changes.value).toEqual(ROBLOX);
   });

   it("says when the last waiting save finishes", () => {
      const changes = new LatestChanges(ROBLOX);

      changes.ask({ textures: 1 });
      changes.ask({ textures: 2 });

      expect(changes.finished()).toBe(false);
      expect(changes.finished()).toBe(true);
   });
});
