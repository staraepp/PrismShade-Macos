# ADR 0038: The games app installs itself from its disk image

Status: accepted

Date: 2026-10-09

## Context

ADR 0037 gave PrismShade Games its own app. The devs want it to be easy to set up the way the
ReShade installer is: open the disk image, press one button, and have the app and the runtime
in place. Opening the same installer again later should update the app when a newer one is
available, and it should offer to add games. The devs also want a blue look without decorative
glows, a settings page, PrismShade branding, and a first-run onboarding that a demo can restart.

## Decision

- There is one app, not a separate installer. When the running bundle sits on a mounted disk
  image or in a translocated path, the interface shows the installer. Anywhere else it shows
  the library. `installer.rs` decides this from the bundle path alone: `/Volumes` or
  `AppTranslocation` is a disk image, `/Applications` or `~/Applications` is installed, and
  every other place (a build folder, Downloads) has nothing to install.
- The installer is `Welcome`, `Install`, `Games` and `Finish`. The first button reads Install,
  Update or Reinstall from the installed copy's version. Install copies the bundle with
  `ditto` into a hidden sibling folder, removes the old copy and renames the new one into
  place, so an interrupted install never leaves half an app. It targets `/Applications` and
  falls back to `~/Applications` when that is not writable. It refuses while the installed
  copy is running. The runtime is staged into `Application Support/PrismShade/Runtime`, the
  folder the Roblox launcher also uses, and a bundle without a runtime fails with a message
  instead of installing an app that cannot load effects.
- The Games step is optional. It uses the same candidate list as the library's Add games
  dialog, and skipping it changes nothing. The installer never changes a game's signature.
- Re-running the installer from a newer disk image is the update path. The library, settings
  and per-game choices live outside the bundle and are kept.
- Preferences live in `Settings.json` next to `Library.json`: accent colour, tile size, the
  start page, whether the Jump back in banner and the running indicators show, extra folders
  to search for games, and whether onboarding is done. A missing or broken file means the
  defaults, and fields added later fall back to their defaults. The interface applies them as
  attributes on the root element, so a change shows at once.
- The default look is blue. Accent choices are blue, violet, teal, rose and amber. Nothing
  glows: running indicators, play buttons and hover states change colour or background and
  carry no `box-shadow` halo. Only dialogs keep a depth shadow.
- First run shows an onboarding in six steps: welcome, how it works, appearance, the runtime
  check, adding games and a finish. Settings has a Restart onboarding button, and the browser
  preview has a demo bar with the same control plus links to each installer scene.

## Consequences

- The app icon is now a PrismShade prism icon, rendered once from a script and checked into
  `games/src-tauri/icons`. It is no longer a copy of the launcher's.
- "Installs the launcher" was read as installing this app. The Roblox launcher is not
  installed by this disk image. If the devs want it bundled too, that is a new decision.
- The installer was checked in the browser preview with mocked commands for every scene
  (`?preview=installer`, `installer-update`, `installer-reinstall`). The real `install_app`
  copy, quarantine behaviour from a downloaded disk image, and the notarized games disk image
  have not been run. `tools/psdev launcher release` still builds only the launcher's disk
  image.
- A copy that is running cannot be replaced, so updating needs the installed app closed first.
