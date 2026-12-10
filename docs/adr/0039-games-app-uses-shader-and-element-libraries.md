# ADR 0039: The games app is built from shader and element libraries

Status: accepted

Date: 2026-10-09

## Context

The first PrismShade Games interface was hand-built from plain CSS, one icon set and a few
transitions. The devs said it felt generic and unfinished, asked for the logo to match the
Roblox launcher's with a square in place of the prism, for many more animations, for no Lucide
icons, and for free shader and element libraries.

## Decision

- The look is a set of glass squares on a blue ink background. Surfaces are dark with hairline
  borders, the interface uses Geist, labels and metadata use Geist Mono in tracked capitals,
  and the logo's tilted rounded square is the shape of every marker: the running indicator,
  accent swatches, step marks, checkboxes and the status dot. Nothing glows.
- Libraries, all free and open source:
  - `motion` for layout animation, shared highlights (the sidebar mark, the tab underline,
    the segmented control, the accent ring), enter and exit transitions, springs and the
    reduced-motion switch.
  - `@paper-design/shaders-react` (Apache-2.0) for WebGL shaders: a slow mesh gradient behind
    the whole app, a grain gradient in each game's own colour for the library banner and the
    game page header, and a bold panel for the installer and onboarding.
  - `@radix-ui/react-*` for the accessible parts: switch, toggle groups, tabs, dialog and
    tooltip. They carry the focus handling, keyboard behaviour and ARIA, and PrismShade
    supplies the styling.
  - `@fontsource-variable/geist` and `@fontsource-variable/geist-mono`, bundled so the app
    needs no network.
  - `@phosphor-icons/react` is the only icon set. Lucide is not used, and the shadcn CLI
    defaults are not used.
- `Settings.json` gains `animatedBackground` (default on) and `animations` (`full` or
  `reduced`). Reduced turns off the sliding and fading, and holds every shader on a still
  frame. Shaders also stop while the window is hidden, and a Mac without WebGL gets plain
  gradients. The page never holds more than three WebGL contexts, and the backdrop is not
  drawn while onboarding is up.
- The app icon follows the Roblox launcher's icon: the same glass tile with a square in the
  middle, upright instead of tilted, in a cooler blue. `games/branding/app-icon.svg` is the
  source and `games/branding/render-icon.mjs` renders the icon set with `@resvg/resvg-js` and
  `iconutil`. The tray template image is unchanged.

## Consequences

- The bundle is larger, mostly from the shader library. The shaders are the only part that
  uses the GPU, and they can be turned off in Settings.
- The interface was checked in the browser preview with mocked commands, at 1280 and 760 pixel
  widths. It has not been run inside the Tauri window, so the WebKit shader performance and the
  window-hidden pause are unverified there.
- Sources are listed in `docs/REFERENCES.md`.
