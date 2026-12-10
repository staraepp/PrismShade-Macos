# TODO

What is open, grouped by how soon it matters. The audit, verification and structure items come
from the project's own documents. Check the linked source before you start, because some may
have been fixed since it was written. The release items are suggestions.

Pick something, say so on [Discord](https://discord.gg/prismshade) or in an issue, and read
[CONTRIBUTING.md](CONTRIBUTING.md).

## Before a public release

- [ ] Add real screenshots and a short clip of the overlay and the launcher to the README.
- [ ] Confirm every bundled shader pack, font, cursor set and image may be redistributed, and
      record its licence in [docs/REFERENCES.md](docs/REFERENCES.md).
- [ ] Publish a notarized build and a short install guide, or document building from source as
      the supported route.
- [ ] Turn on issue templates for bug reports and effect requests.

## Known defects from the codebase audit

These are the open findings in [CODEBASE_AUDIT.md](CODEBASE_AUDIT.md). The two High findings
come first. Re-run the reproduction in the audit before trusting that one still applies.

- [ ] B01 (High): reverting a font after a corrupt `Session/applied.json` reports success,
      deletes the backup and leaves the replacement installed.
- [ ] B02 (High): the launcher declares macOS 14.0 but the built runtime requires a newer
      minimum. Set one deployment floor for every bundled component and verify it.
- [ ] B03: concurrent cursor and game-flag changes lose an update.
- [ ] B04: an imported pack can write outside the content root through a symlinked directory.
- [ ] B05: a hook line from another process can be accepted as success for the launched one.
- [ ] B06: a valid 1280x720 drawable fails the fixed one-million-pixel composite threshold.
- [ ] B07: rounding to 64 pixels changes the aspect used by geometry and blur.
- [ ] B08: persisted JSON `null` leaves the launcher window blank.
- [ ] B09: changing the accent with Waves on loses the WebGL context.
- [ ] B10: a failed crash-guard write is still recorded as protection installed.
- [ ] B12: an unreadable settings file is treated as restored and its record is deleted.
- [ ] B13: concurrent ReShade INI saves can fail or leave a file that matches neither write.
- [ ] B14: an arithmetic far-plane definition breaks real-distance depth.
- [ ] B11 (Low): malformed color text in the overlay preferences is read before it is checked.
- [ ] P02 to P06: depth-resolve texture published before it is ready, SSR history without
      reprojection, DDS size checked too late, a three second shutdown wait on compiler jobs,
      and diagnostics written to predictable `/tmp` paths.

## Verification that is still pending

Host tests pass, but these have not been confirmed in a live game. The playbook says where.

- [ ] Run the live checklist for the optional neural lighting effect
      ([docs/OPERATIONS.md](docs/OPERATIONS.md#experimental-neural-lighting)).
- [ ] Check ReShade effects measured on the host in a real Roblox session
      ([docs/PLAYBOOK.md](docs/PLAYBOOK.md)).
- [ ] Scenes without depth or without MSAA, DX12 and Vulkan paths, and exclusive fullscreen.

## Structure

From the revamp plan in [docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md](docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md).

- [ ] Move SSR, flare, god rays, sharpening, clarity and deband state out of `PSRenderPass.mm`.
- [ ] Split scheduler patch application, presentation hooks and telemetry out of `PSHooking.mm`.
- [ ] Add offscreen Metal output tests once a suitable host exists.
- [ ] Set numerical performance budgets from controlled in-game measurements.
- [ ] Add concurrent LUT and input-capture stress to the host tests.
- [ ] Decide whether a parameter schema generator is worth having.
