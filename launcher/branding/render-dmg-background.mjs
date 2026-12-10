// Renders branding/dmg-background.svg into the disk image background: 1x
// and 2x PNGs under out/, joined into one Retina TIFF that the bundle uses.

import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { Resvg } from "@resvg/resvg-js";

const launcher = join(dirname(fileURLToPath(import.meta.url)), "..");
const scratch = join(launcher, "..", "out", "launcher", "branding");
const svg = readFileSync(join(launcher, "branding", "dmg-background.svg"), "utf8");
const font = join(launcher, "src", "assets", "fonts", "Jua-Latin.ttf");
const output = join(launcher, "src-tauri", "dmg", "background.tiff");

mkdirSync(scratch, { recursive: true });
mkdirSync(dirname(output), { recursive: true });

const renders = [1, 2].map((scale) => {
   const image = new Resvg(svg, {
      fitTo: { mode: "zoom", value: scale },
      font: { fontFiles: [font], loadSystemFonts: false, defaultFontFamily: "Jua" },
   }).render();
   const path = join(scratch, scale === 1 ? "dmg-background.png" : "dmg-background@2x.png");

   writeFileSync(path, image.asPng());
   return path;
});

execFileSync("/usr/bin/tiffutil", ["-cathidpicheck", ...renders, "-out", output]);
console.log(`Wrote ${output}`);
