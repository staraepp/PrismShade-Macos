// Renders branding/app-icon.svg into the app icon set under src-tauri/icons and the
// 128px PNG the interface imports, then builds icon.icns with iconutil.

import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { Resvg } from "@resvg/resvg-js";

const games = join(dirname(fileURLToPath(import.meta.url)), "..");
const icons = join(games, "src-tauri", "icons");
const svg = readFileSync(join(games, "branding", "app-icon.svg"), "utf8");
const iconset = join(games, "..", "out", "games", "branding", "PrismShadeGames.iconset");

function render(size) {
   return new Resvg(svg, { fitTo: { mode: "width", value: size } }).render().asPng();
}

rmSync(iconset, { recursive: true, force: true });
mkdirSync(iconset, { recursive: true });

writeFileSync(join(icons, "icon.png"), render(1024));
writeFileSync(join(icons, "128x128.png"), render(128));
writeFileSync(join(icons, "128x128@2x.png"), render(256));
writeFileSync(join(icons, "32x32.png"), render(32));

for (const base of [16, 32, 128, 256, 512]) {
   writeFileSync(join(iconset, `icon_${base}x${base}.png`), render(base));
   writeFileSync(join(iconset, `icon_${base}x${base}@2x.png`), render(base * 2));
}

execFileSync("/usr/bin/iconutil", ["-c", "icns", iconset, "-o", join(icons, "icon.icns")]);
console.log(`Wrote ${icons}`);
